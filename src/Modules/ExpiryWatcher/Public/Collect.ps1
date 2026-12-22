function ConvertTo-UtcDate {
    <#
    .SYNOPSIS
    Turns a Graph date (string, DateTime or DateTimeOffset) into a UTC DateTimeOffset. Blank gives $null.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Value
    )

    if ($null -eq $Value -or ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value))) {
        return $null
    }
    if ($Value -is [System.DateTimeOffset]) {
        return $Value.ToUniversalTime()
    }
    if ($Value -is [datetime]) {
        $date = $Value
        if ($date.Kind -eq [System.DateTimeKind]::Unspecified) {
            $date = [datetime]::SpecifyKind($date, [System.DateTimeKind]::Utc)
        }
        return [System.DateTimeOffset]::new($date.ToUniversalTime())
    }
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    [System.DateTimeOffset]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
}

function ConvertTo-Thumbprint {
    <#
    .SYNOPSIS
    Gives a certificate's thumbprint in the usual hex form, from Graph's customKeyIdentifier.

    .DESCRIPTION
    Graph normally returns the thumbprint as base64. A certificate uploaded through Graph can hold the hex text
    itself, which is also valid base64, so that form is recognised first.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$CustomKeyIdentifier
    )

    if ([string]::IsNullOrWhiteSpace($CustomKeyIdentifier)) {
        return $null
    }
    if ($CustomKeyIdentifier -match '^[0-9A-Fa-f]{40}$') {
        return $CustomKeyIdentifier.ToUpperInvariant()
    }
    try {
        $bytes = [System.Convert]::FromBase64String($CustomKeyIdentifier)
        return [System.BitConverter]::ToString($bytes).Replace('-', '')
    }
    catch [System.FormatException] {
        return $CustomKeyIdentifier.ToUpperInvariant()
    }
}

function Get-GraphCollection {
    <#
    .SYNOPSIS
    Reads every page of a Graph list. Any failed page throws, so a run never works from half a tenant.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Uri,

        [Parameter(Mandatory)]
        [string]$Token,

        [Parameter(Mandatory)]
        [string]$Label
    )

    $next = $Uri
    $page = 0
    while ($next) {
        $page++
        $response = Invoke-WatcherRequest -Method Get -Uri $next -Headers @{ Authorization = "Bearer $Token" } -Label "$Label (page $page)"
        foreach ($item in @($response.Body.value)) {
            if ($null -ne $item) {
                $item
            }
        }
        $nextLink = $response.Body.PSObject.Properties['@odata.nextLink']
        $next = if ($nextLink) { [string]$nextLink.Value } else { $null }
    }
}

function ConvertFrom-GraphApplication {
    <#
    .SYNOPSIS
    Turns one app registration into findings: one per client secret, one per certificate.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [object]$Application
    )

    process {
        foreach ($secret in @($Application.passwordCredentials)) {
            if ($null -eq $secret -or -not $secret.endDateTime) { continue }
            ConvertTo-CredentialFinding -SourceType Application -SourceId $Application.id -AppId $Application.appId `
                -DisplayName $Application.displayName -Kind ClientSecret -KeyId $secret.keyId `
                -KeyDisplayName $secret.displayName -Start $secret.startDateTime -End $secret.endDateTime
        }
        foreach ($certificate in @($Application.keyCredentials)) {
            # Each certificate appears once with usage Verify; Sign entries would double-count it.
            if ($null -eq $certificate -or $certificate.usage -ne 'Verify' -or -not $certificate.endDateTime) { continue }
            ConvertTo-CredentialFinding -SourceType Application -SourceId $Application.id -AppId $Application.appId `
                -DisplayName $Application.displayName -Kind Certificate -KeyId $certificate.keyId `
                -KeyDisplayName $certificate.displayName -Thumbprint (ConvertTo-Thumbprint -CustomKeyIdentifier $certificate.customKeyIdentifier) `
                -Start $certificate.startDateTime -End $certificate.endDateTime
        }
    }
}

function ConvertFrom-GraphServicePrincipal {
    <#
    .SYNOPSIS
    Turns one enterprise app (service principal) into findings.

    .DESCRIPTION
    - SAML apps: one finding per signing certificate, marked active or not. Older SAML apps can have no sign-on
      mode, so an app that holds a signing key counts as SAML too.
    - If no certificate matches the active thumbprint (some uploads store another identifier), all of them count as
      active: one warning too many is better than none.
    - Secrets are kept for apps this tenant owns, except the passwords that only protect a signing key.
    - Skipped: managed identities (Azure rotates their keys), apps owned by another tenant (only their publisher can
      rotate those) and P2P Server (Entra renews it itself; Microsoft identifies it by the name urn:p2p_cert).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [object]$ServicePrincipal,

        [Parameter(Mandatory)]
        [string]$TenantId
    )

    process {
        $sp = $ServicePrincipal
        if ($sp.servicePrincipalType -eq 'ManagedIdentity' -or @($sp.servicePrincipalNames) -contains 'urn:p2p_cert') {
            return
        }

        $activeThumbprint = [string]$sp.preferredTokenSigningKeyThumbprint
        $signingKeyIds = @($sp.keyCredentials | Where-Object { $_.usage -eq 'Sign' } | ForEach-Object { [string]$_.keyId })
        $isSaml = $sp.preferredSingleSignOnMode -eq 'saml' -or $activeThumbprint -or $signingKeyIds.Count -gt 0
        $isOwned = $sp.appOwnerOrganizationId -eq $TenantId

        if ($isSaml -or $isOwned) {
            $certificates = [ordered]@{}
            foreach ($certificate in @($sp.keyCredentials)) {
                if ($null -eq $certificate -or $certificate.usage -ne 'Verify' -or -not $certificate.endDateTime) { continue }
                $thumbprint = ConvertTo-Thumbprint -CustomKeyIdentifier $certificate.customKeyIdentifier
                $dedupeKey = if ($isSaml -and $thumbprint) { $thumbprint } else { [string]$certificate.keyId }
                if (-not $certificates.Contains($dedupeKey)) {
                    $certificates[$dedupeKey] = @{ Certificate = $certificate; Thumbprint = $thumbprint }
                }
            }
            $activeIsKnown = @($certificates.Values | Where-Object { $activeThumbprint -and $_.Thumbprint -eq $activeThumbprint }).Count -gt 0
            foreach ($entry in $certificates.Values) {
                $certificate = $entry.Certificate
                ConvertTo-CredentialFinding -SourceType ServicePrincipal -SourceId $sp.id -AppId $sp.appId `
                    -DisplayName $sp.displayName -Kind ($isSaml ? 'SamlSigningCertificate' : 'ServicePrincipalCertificate') `
                    -KeyId $certificate.keyId -KeyDisplayName $certificate.displayName -Thumbprint $entry.Thumbprint `
                    -Start $certificate.startDateTime -End $certificate.endDateTime `
                    -IsActive ((-not $activeIsKnown) -or $entry.Thumbprint -eq $activeThumbprint)
            }
        }

        if ($isOwned) {
            foreach ($secret in @($sp.passwordCredentials)) {
                if ($null -eq $secret -or -not $secret.endDateTime -or $signingKeyIds -contains [string]$secret.keyId) { continue }
                ConvertTo-CredentialFinding -SourceType ServicePrincipal -SourceId $sp.id -AppId $sp.appId `
                    -DisplayName $sp.displayName -Kind ServicePrincipalSecret -KeyId $secret.keyId `
                    -KeyDisplayName $secret.displayName -Start $secret.startDateTime -End $secret.endDateTime
            }
        }
    }
}

function Get-AppleTokenFinding {
    <#
    .SYNOPSIS
    Optional: one of the three Apple tokens Intune depends on. Needs DeviceManagementServiceConfig.Read.All.

    .DESCRIPTION
    These keep their ID when they are renewed; only the expiry date moves. Compare-WatcherState allows for that.
    The Apple ID is read too, because a push certificate has to be renewed with the one that created it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('ApplePush', 'AppleAde', 'AppleVpp')]
        [string]$Source,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $common = @{ SourceType = $Source; SourceId = 'intune'; DisplayName = 'Intune' }
    switch ($Source) {
        'ApplePush' {
            # A single object; 404 means Apple devices were never set up in this tenant.
            $push = Invoke-WatcherRequest -Method Get -Uri 'https://graph.microsoft.com/v1.0/deviceManagement/applePushNotificationCertificate' `
                -Headers @{ Authorization = "Bearer $Token" } -AllowStatus 404 -Label 'Graph Apple push certificate'
            if ($push.StatusCode -ne 404 -and $push.Body -and $push.Body.expirationDateTime) {
                ConvertTo-CredentialFinding @common -Kind ApplePushCertificate -KeyId 'apple-push' `
                    -AppleId $push.Body.appleIdentifier -End $push.Body.expirationDateTime
            }
        }
        'AppleAde' {
            # Only the beta endpoint exists for these.
            foreach ($ade in Get-GraphCollection -Uri 'https://graph.microsoft.com/beta/deviceManagement/depOnboardingSettings' -Token $Token -Label 'Graph Apple ADE tokens') {
                if (-not $ade.tokenExpirationDateTime) { continue }
                ConvertTo-CredentialFinding @common -Kind AppleAdeToken -KeyId ('ade-{0}' -f $ade.id) -KeyDisplayName $ade.tokenName `
                    -AppleId $ade.appleIdentifier -End $ade.tokenExpirationDateTime
            }
        }
        'AppleVpp' {
            foreach ($vpp in Get-GraphCollection -Uri 'https://graph.microsoft.com/v1.0/deviceAppManagement/vppTokens' -Token $Token -Label 'Graph Apple VPP tokens') {
                if (-not $vpp.expirationDateTime) { continue }
                ConvertTo-CredentialFinding @common -Kind AppleVppToken -KeyId ('vpp-{0}' -f $vpp.id) -KeyDisplayName $vpp.organizationName `
                    -AppleId $vpp.appleId -End $vpp.expirationDateTime
            }
        }
    }
}

function Read-CredentialSource {
    <#
    .SYNOPSIS
    Reads one source completely, or throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Application', 'ServicePrincipal', 'ApplePush', 'AppleAde', 'AppleVpp')]
        [string]$Source,

        [Parameter(Mandatory)]
        [string]$Token,

        [Parameter(Mandatory)]
        [string]$TenantId
    )

    $graph = 'https://graph.microsoft.com/v1.0'
    switch ($Source) {
        'Application' {
            $fields = 'id,appId,displayName,passwordCredentials,keyCredentials'
            Get-GraphCollection -Token $Token -Label 'Graph applications' -Uri "$graph/applications?`$select=$fields&`$top=999" |
                ConvertFrom-GraphApplication
        }
        'ServicePrincipal' {
            $fields = 'id,appId,displayName,appOwnerOrganizationId,servicePrincipalType,servicePrincipalNames,preferredSingleSignOnMode,preferredTokenSigningKeyThumbprint,passwordCredentials,keyCredentials'
            Get-GraphCollection -Token $Token -Label 'Graph service principals' -Uri "$graph/servicePrincipals?`$select=$fields&`$top=999" |
                ConvertFrom-GraphServicePrincipal -TenantId $TenantId
        }
        default {
            Get-AppleTokenFinding -Source $Source -Token $Token
        }
    }
}

function Get-TenantFinding {
    <#
    .SYNOPSIS
    Reads every source, each on its own: one that fails doesn't stop the others.

    .DESCRIPTION
    A source that can't be read completely adds no findings and is listed in Failures with its error, so the caller
    can leave what it knew about that source alone and report the run as failed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Token,

        [Parameter(Mandatory)]
        [string]$TenantId,

        [bool]$EnableAppleTokens
    )

    $sources = @('Application', 'ServicePrincipal')
    if ($EnableAppleTokens) {
        $sources += @('ApplePush', 'AppleAde', 'AppleVpp')
    }

    $findings = [System.Collections.Generic.List[object]]::new()
    $failures = [ordered]@{}
    foreach ($source in $sources) {
        try {
            $found = @(Read-CredentialSource -Source $source -Token $Token -TenantId $TenantId)
            foreach ($finding in $found) { $findings.Add($finding) }
        }
        catch {
            $failures[$source] = [string]$_.Exception.Message
            Write-Warning "Couldn't read $(Get-SourceLabel -Source $source): $($failures[$source])"
        }
    }

    [pscustomobject]@{ Findings = $findings.ToArray(); Failures = $failures }
}
