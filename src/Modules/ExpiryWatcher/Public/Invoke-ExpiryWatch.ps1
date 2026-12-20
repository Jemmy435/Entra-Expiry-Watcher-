function Invoke-ExpiryWatch {
    <#
    .SYNOPSIS
    One full run: read every credential, work out tiers, alert on changes, save state, ping the heartbeat.

    .DESCRIPTION
    Order matters, so nothing is lost or half-done:
    1. Read the Teams and heartbeat URLs from Key Vault, then ping "start".
    2. Read the whole tenant. Any failed read throws before anything is written (fail closed).
    3. Compare with the state table and post the Teams card.
    4. Save state. If Teams failed, the run throws before this step, so the same alerts go out next run.
    5. Send the weekly digest on the digest day, then ping "success".
    Any error pings "fail" with a short reason (no tenant data) and is rethrown, so the run shows as failed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [System.DateTimeOffset]$Now = [System.DateTimeOffset]::UtcNow
    )

    $teamsUrl = $null
    $heartbeatUrl = $null
    if ($Config.KeyVaultName) {
        $vaultToken = Get-WatcherAccessToken -Resource 'https://vault.azure.net' -ClientId $Config.IdentityClientId
        $teamsUrl = Get-WatcherSecret -VaultName $Config.KeyVaultName -Name $Config.TeamsSecretName -Token $vaultToken
        $heartbeatUrl = Get-WatcherSecret -VaultName $Config.KeyVaultName -Name $Config.HeartbeatSecretName -Token $vaultToken
    }
    if (-not $teamsUrl) {
        Write-Warning "Key Vault secret '$($Config.TeamsSecretName)' isn't set: alerts are kept and sent once it is."
    }
    if (-not $heartbeatUrl) {
        Write-Warning "Key Vault secret '$($Config.HeartbeatSecretName)' isn't set: nothing outside Azure will notice if this stops running."
    }

    $null = Send-Heartbeat -Url $heartbeatUrl -Signal start
    try {
        $graphToken = Get-WatcherAccessToken -Resource 'https://graph.microsoft.com' -ClientId $Config.IdentityClientId
        $graph = 'https://graph.microsoft.com/v1.0'

        $findings = [System.Collections.Generic.List[object]]::new()
        $applications = Get-GraphCollection -Token $graphToken -Label 'Graph applications' `
            -Uri "$graph/applications?`$select=id,appId,displayName,passwordCredentials,keyCredentials&`$top=999"
        foreach ($application in $applications) {
            foreach ($finding in @(ConvertFrom-GraphApplication -Application $application)) { $findings.Add($finding) }
        }
        $servicePrincipals = Get-GraphCollection -Token $graphToken -Label 'Graph service principals' `
            -Uri "$graph/servicePrincipals?`$select=id,appId,displayName,appOwnerOrganizationId,servicePrincipalType,preferredSingleSignOnMode,preferredTokenSigningKeyThumbprint,passwordCredentials,keyCredentials&`$top=999"
        foreach ($servicePrincipal in $servicePrincipals) {
            foreach ($finding in @(ConvertFrom-GraphServicePrincipal -ServicePrincipal $servicePrincipal -TenantId $Config.TenantId)) { $findings.Add($finding) }
        }
        if ($Config.EnableAppleTokens) {
            foreach ($finding in @(Get-AppleTokenFinding -Token $graphToken)) { $findings.Add($finding) }
        }

        $assessed = @(Add-ExpiryAssessment -Finding $findings.ToArray() -Now $Now -LongLeadDays $Config.LongLeadDays)

        $storageToken = Get-WatcherAccessToken -Resource 'https://storage.azure.com/' -ClientId $Config.IdentityClientId
        $state = Get-WatcherState -TableUri $Config.StateTableUri -Token $storageToken
        $plan = Compare-WatcherState -Finding $assessed -State $state.Credentials -Now $Now

        $message = $null
        if ($plan.IsBaseline -and $assessed.Count -gt 0) {
            $message = ConvertTo-DigestMessage -Finding $assessed -Now $Now -Baseline
        }
        elseif ($plan.Alerts.Count -gt 0) {
            $message = ConvertTo-TeamsMessage -Alert $plan.Alerts
        }

        $delivered = $false
        if ($message -and $Config.DryRun) {
            Write-Information "Dry run: would post a Teams card about $($plan.Alerts.Count) credential(s)."
        }
        elseif ($message -and $teamsUrl) {
            Send-TeamsMessage -Url $teamsUrl -Message $message
            $delivered = $true
        }

        $written = 0
        if (-not $Config.DryRun) {
            $written = Save-WatcherState -Plan $plan -TableUri $Config.StateTableUri -Token $storageToken -AlertsDelivered:$delivered
        }

        $digestSent = $false
        $lastDigest = $null
        if ($state.Meta.ContainsKey('digest')) {
            # Stored as "d2027-03-01" so JSON parsing leaves it as text.
            $lastDigest = ([string]$state.Meta['digest'].LastDigestDate).TrimStart('d')
        }
        if (-not $plan.IsBaseline -and $teamsUrl -and -not $Config.DryRun -and (Test-DigestDue -Now $Now -Day $Config.DigestDay -LastDigestDate $lastDigest)) {
            Send-TeamsMessage -Url $teamsUrl -Message (ConvertTo-DigestMessage -Finding $assessed -Now $Now)
            $metaUri = Get-EntityUri -TableUri $Config.StateTableUri -PartitionKey 'meta' -RowKey 'digest'
            $metaBody = @{ PartitionKey = 'meta'; RowKey = 'digest'; LastDigestDate = 'd' + $Now.UtcDateTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture) }
            $null = Invoke-WatcherRequest -Method Put -Uri $metaUri -Headers (Get-TableHeader -Token $storageToken) -Body ($metaBody | ConvertTo-Json -Compress) -Label 'State table write'
            $digestSent = $true
        }

        $attention = @($assessed | Where-Object { $_.Tier -ne 'Ok' -and $_.Notify }).Count
        $result = [pscustomobject]@{
            Checked        = $assessed.Count
            NeedsAttention = $attention
            NewAlerts      = $plan.Alerts.Count
            AlertsSent     = $delivered
            Baseline       = $plan.IsBaseline
            DigestSent     = $digestSent
            StateWrites    = $written
            DryRun         = [bool]$Config.DryRun
        }
        $summary = 'Checked {0} credentials; {1} need attention; {2} new alerts.' -f $result.Checked, $result.NeedsAttention, $result.NewAlerts
        Write-Information $summary
        $null = Send-Heartbeat -Url $heartbeatUrl -Signal success -Message $summary
        $result
    }
    catch {
        $reason = [string]$_.Exception.Message
        if ($reason.Length -gt 300) {
            $reason = $reason.Substring(0, 300)
        }
        $null = Send-Heartbeat -Url $heartbeatUrl -Signal fail -Message $reason
        throw
    }
}
