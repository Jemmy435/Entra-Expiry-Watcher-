function Invoke-ExpiryWatch {
    <#
    .SYNOPSIS
    One scheduled run: up to three attempts at the check, five minutes apart, reported to the heartbeat as one.

    .DESCRIPTION
    The waiting happens inside the run on purpose. The Functions host has its own retry policy, but for a timer it is
    lost when the instance is recycled between attempts.
    The heartbeat hears "start" once, then "success" or, after the last attempt, "fail" with a short reason that holds
    no tenant data. A failed run is rethrown, so it also shows as failed in Azure.
    An InvalidOperationException ends the run at once: a setting is missing, so waiting won't help, or a card is out
    but couldn't be marked as sent, so another attempt would post it again.
    A dry run stays silent: it alerts nobody, so it must not look like a healthy run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [System.DateTimeOffset]$Now = [System.DateTimeOffset]::UtcNow,

        [ValidateRange(1, 5)]
        [int]$MaxAttempts = 3,

        [ValidateRange(1, 15)]
        [int]$RetryMinutes = 5
    )

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $heartbeatUrl = $null
    $started = $false
    for ($attempt = 1; ; $attempt++) {
        # No new attempt after 20 minutes, so even a very slow run ends inside the host's one-hour limit.
        $isLast = $attempt -ge $MaxAttempts -or $clock.Elapsed.TotalMinutes -ge 20
        try {
            $urls = Get-WatcherUrl -Config $Config
            $heartbeatUrl = $Config.DryRun ? $null : $urls.Heartbeat
            if (-not $started) {
                $null = Send-Heartbeat -Url $heartbeatUrl -Signal start
                $started = $true
            }

            $result = Invoke-ExpiryCheck -Config $Config -Now $Now -TeamsUrl $urls.Teams -UrgentUrl $urls.Urgent -LastAttempt:$isLast
            $summary = 'Checked {0} credentials; {1} need attention; {2} new alerts.' -f $result.Checked, $result.NeedsAttention, $result.NewAlerts
            Write-Information $summary
            $null = Send-Heartbeat -Url $heartbeatUrl -Signal success -Message $summary
            return $result
        }
        catch {
            $reason = [string]$_.Exception.Message
            if ($reason.Length -gt 500) {
                $reason = $reason.Substring(0, 500)
            }
            if ($isLast -or $_.Exception -is [System.InvalidOperationException]) {
                $null = Send-Heartbeat -Url $heartbeatUrl -Signal fail -Message $reason
                throw
            }
            Write-Warning "Attempt $attempt of $MaxAttempts failed: $reason Trying again in $RetryMinutes minutes."
            & $script:WatcherTransport.Sleep ($RetryMinutes * 60)
        }
    }
}

function Get-WatcherUrl {
    <#
    .SYNOPSIS
    Reads the three addresses the watcher reports to. They are secrets, so they live in Key Vault.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Config
    )

    $urls = [pscustomobject]@{ Teams = $null; Heartbeat = $null; Urgent = $null }
    if ($Config.KeyVaultName) {
        $token = Get-WatcherAccessToken -Resource 'https://vault.azure.net' -ClientId $Config.IdentityClientId
        $urls.Teams = Get-WatcherSecret -VaultName $Config.KeyVaultName -Name $Config.TeamsSecretName -Token $token
        $urls.Heartbeat = Get-WatcherSecret -VaultName $Config.KeyVaultName -Name $Config.HeartbeatSecretName -Token $token
        $urls.Urgent = Get-WatcherSecret -VaultName $Config.KeyVaultName -Name $Config.UrgentSecretName -Token $token
    }
    if (-not $urls.Heartbeat) {
        Write-Warning "Key Vault secret '$($Config.HeartbeatSecretName)' isn't set: nothing outside Azure will notice if this stops running."
    }
    if (-not $urls.Urgent) {
        Write-Information "Key Vault secret '$($Config.UrgentSecretName)' isn't set: urgent expiries are reported in Teams only."
    }
    $urls
}

function Invoke-ExpiryCheck {
    <#
    .SYNOPSIS
    One attempt: read the tenant, compare with last time, alert, save.

    .DESCRIPTION
    The order matters, so nothing is lost:
    1. Read every source, each on its own. One that fails keeps its rows in the state table untouched.
    2. Signal the second route if something has seven days left. It doesn't depend on Teams.
    3. Post the Teams cards, then save, and mark as sent only what Teams accepted. If saving fails after a card went
       out, the run ends there: a second attempt would only post the same card again.
    4. Send the weekly digest when it's due.
    5. If anything went wrong on the way, throw now, after the rest is done, so the run counts as failed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Config,

        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$TeamsUrl,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$UrgentUrl,

        [switch]$LastAttempt
    )

    $graphToken = Get-WatcherAccessToken -Resource 'https://graph.microsoft.com' -ClientId $Config.IdentityClientId
    $read = Get-TenantFinding -Token $graphToken -TenantId $Config.TenantId -EnableAppleTokens $Config.EnableAppleTokens
    $failedSources = @($read.Failures.Keys)
    $assessed = @(Add-ExpiryAssessment -Finding $read.Findings -Now $Now -LongLeadDays $Config.LongLeadDays)

    $storageToken = Get-WatcherAccessToken -Resource 'https://storage.azure.com/' -ClientId $Config.IdentityClientId
    $table = @{ TableUri = $Config.StateTableUri; Token = $storageToken }
    $state = Get-WatcherState @table
    $isBaseline = -not $state.Meta.ContainsKey('digest')
    $plan = Compare-WatcherState -Finding $assessed -State $state.Credentials -Now $Now -Baseline:$isBaseline -FailedSource $failedSources

    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($source in $failedSources) {
        $problems.Add("Couldn't read $(Get-SourceLabel -Source $source): $($read.Failures[$source])")
    }

    $result = [pscustomobject]@{
        Checked        = $assessed.Count
        NeedsAttention = @($assessed | Where-Object { $_.Notify -and $_.Tier -ne 'Ok' -and -not $_.LongExpired }).Count
        NewAlerts      = $plan.Alerts.Count
        AlertsSent     = 0
        Baseline       = $isBaseline
        DigestSent     = $false
        StateWrites    = 0
        DryRun         = [bool]$Config.DryRun
    }

    if ($Config.DryRun) {
        Write-Information "Dry run: would alert on $($plan.Alerts.Count) credential(s). Nothing was posted or saved."
        if ($problems.Count) { throw ($problems -join ' ') }
        return $result
    }

    Send-UrgentSignal -Url $UrgentUrl -Finding $assessed -Complete:(-not $failedSources.Count)

    if ($isBaseline) {
        # The starting point has to be complete and seen by someone, or later alerts would be measured against nothing.
        if ($TeamsUrl -and -not $problems.Count) {
            foreach ($message in @(ConvertTo-DigestMessage -Finding $assessed -Now $Now -Baseline)) {
                Send-TeamsMessage -Url $TeamsUrl -Message $message
            }
            try {
                $result.StateWrites = Save-WatcherState @table -Plan $plan
                Save-DigestDate @table -Now $Now
            }
            catch {
                throw [System.InvalidOperationException]::new("The summary was posted, but it couldn't be saved, so it will come again: $($_.Exception.Message)")
            }
        }
    }
    else {
        $delivered = [System.Collections.Generic.List[string]]::new()
        $teamsWorks = [bool]$TeamsUrl
        if ($teamsWorks) {
            try {
                foreach ($batch in @(Split-Alert -Alert $plan.Alerts)) {
                    Send-TeamsMessage -Url $TeamsUrl -Message (ConvertTo-TeamsMessage -Batch $batch)
                    foreach ($alert in $batch.Alerts) { $delivered.Add($alert.Key) }
                }
            }
            catch {
                $teamsWorks = $false
                $problems.Add([string]$_.Exception.Message)
            }
        }
        $result.AlertsSent = $delivered.Count
        try {
            $result.StateWrites = Save-WatcherState @table -Plan $plan -DeliveredKey $delivered.ToArray()
        }
        catch {
            if (-not $delivered.Count) { throw }
            throw [System.InvalidOperationException]::new("Alerts were posted, but that couldn't be saved, so they will come again: $($_.Exception.Message)")
        }

        # When a source is missing, give it a day to come back, then send the digest with a note about the gap.
        $digest = @{ Day = $Config.DigestDay; LastDigestDate = ([string]$state.Meta['digest'].LastDigestDate).TrimStart('d') }
        $isComplete = $failedSources.Count -eq 0
        $isOverdue = Test-DigestDue @digest -Now $Now.AddDays(-1)
        if ($teamsWorks -and (Test-DigestDue @digest -Now $Now) -and ($isComplete -or ($LastAttempt -and $isOverdue))) {
            foreach ($message in @(ConvertTo-DigestMessage -Finding $assessed -Now $Now -FailedSource $failedSources)) {
                Send-TeamsMessage -Url $TeamsUrl -Message $message
            }
            Save-DigestDate @table -Now $Now
            $result.DigestSent = $true
        }
    }

    if ($problems.Count) {
        throw ($problems -join ' ')
    }
    if (-not $TeamsUrl) {
        throw [System.InvalidOperationException]::new("Key Vault has no secret named '$($Config.TeamsSecretName)', so no alert can be sent. Alerts are kept until it's there.")
    }
    $result
}

function Send-UrgentSignal {
    <#
    .SYNOPSIS
    The second route: turns a separate Healthchecks.io check red while something has seven days or less to go.

    .DESCRIPTION
    Teams answers "accepted" before the workflow has posted anything, so a broken workflow looks like success from
    here. This route shares nothing with Teams. It sends a count, never a name.
    All clear is only sent when the whole tenant was read.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Url,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Finding,

        [switch]$Complete
    )

    if (-not $Url) {
        return
    }
    $count = @($Finding | Where-Object { $_.Urgent }).Count
    if ($count) {
        $noun = $count -eq 1 ? 'credential has' : 'credentials have'
        $null = Send-Heartbeat -Url $Url -Signal fail -Message "$count $noun seven days or less to go, or expired in the last seven days. The names are in the Teams channel and the state table."
    }
    elseif ($Complete) {
        $null = Send-Heartbeat -Url $Url -Signal success -Message 'Nothing expires in the next seven days.'
    }
}
