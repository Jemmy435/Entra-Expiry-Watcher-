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
    Graph returns a certificate's thumbprint as base64 (customKeyIdentifier). This gives the usual hex form.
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
                -CredentialName $secret.displayName -Start $secret.startDateTime -End $secret.endDateTime
        }
        foreach ($certificate in @($Application.keyCredentials)) {
            # Each certificate appears once with usage Verify; Sign entries would double-count it.
            if ($null -eq $certificate -or $certificate.usage -ne 'Verify' -or -not $certificate.endDateTime) { continue }
            ConvertTo-CredentialFinding -SourceType Application -SourceId $Application.id -AppId $Application.appId `
                -DisplayName $Application.displayName -Kind Certificate -KeyId $certificate.keyId `
                -CredentialName $certificate.displayName -Thumbprint (ConvertTo-Thumbprint -CustomKeyIdentifier $certificate.customKeyIdentifier) `
                -Start $certificate.startDateTime -End $certificate.endDateTime
        }
    }
}

function ConvertFrom-GraphServicePrincipal {
    <#
    .SYNOPSIS
    Turns one enterprise app (service principal) into findings.

    .DESCRIPTION
    - SAML apps: one finding per signing certificate, marked active or not.
    - Managed identities are skipped: Azure rotates their keys.
    - Apps owned by another tenant (Microsoft's or a vendor's) are skipped: you can't rotate those.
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
        if ($sp.servicePrincipalType -eq 'ManagedIdentity') {
            return
        }

        if ($sp.preferredSingleSignOnMode -eq 'saml') {
            $activeThumbprint = [string]$sp.preferredTokenSigningKeyThumbprint
            $seen = @{}
            foreach ($certificate in @($sp.keyCredentials)) {
                if ($null -eq $certificate -or $certificate.usage -ne 'Verify' -or -not $certificate.endDateTime) { continue }
                $thumbprint = ConvertTo-Thumbprint -CustomKeyIdentifier $certificate.customKeyIdentifier
                $dedupeKey = if ($thumbprint) { $thumbprint } else { [string]$certificate.keyId }
                if ($seen.ContainsKey($dedupeKey)) { continue }
                $seen[$dedupeKey] = $true
                $isActive = (-not $activeThumbprint) -or ($thumbprint -eq $activeThumbprint)
                ConvertTo-CredentialFinding -SourceType ServicePrincipal -SourceId $sp.id -AppId $sp.appId `
                    -DisplayName $sp.displayName -Kind SamlSigningCertificate -KeyId $certificate.keyId `
                    -CredentialName $certificate.displayName -Thumbprint $thumbprint `
                    -Start $certificate.startDateTime -End $certificate.endDateTime -IsActive $isActive
            }
            return
        }

        if ($sp.appOwnerOrganizationId -ne $TenantId) {
            return
        }
        foreach ($secret in @($sp.passwordCredentials)) {
            if ($null -eq $secret -or -not $secret.endDateTime) { continue }
            ConvertTo-CredentialFinding -SourceType ServicePrincipal -SourceId $sp.id -AppId $sp.appId `
                -DisplayName $sp.displayName -Kind ServicePrincipalSecret -KeyId $secret.keyId `
                -CredentialName $secret.displayName -Start $secret.startDateTime -End $secret.endDateTime
        }
        foreach ($certificate in @($sp.keyCredentials)) {
            if ($null -eq $certificate -or $certificate.usage -ne 'Verify' -or -not $certificate.endDateTime) { continue }
            ConvertTo-CredentialFinding -SourceType ServicePrincipal -SourceId $sp.id -AppId $sp.appId `
                -DisplayName $sp.displayName -Kind ServicePrincipalCertificate -KeyId $certificate.keyId `
                -CredentialName $certificate.displayName -Thumbprint (ConvertTo-Thumbprint -CustomKeyIdentifier $certificate.customKeyIdentifier) `
                -Start $certificate.startDateTime -End $certificate.endDateTime
        }
    }
}

function Get-AppleTokenFinding {
    <#
    .SYNOPSIS
    Optional: the three Apple tokens Intune depends on. Needs DeviceManagementServiceConfig.Read.All.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Token
    )

    $headers = @{ Authorization = "Bearer $Token" }

    # The push certificate is a single object; 404 means Apple devices were never set up in this tenant.
    $push = Invoke-WatcherRequest -Method Get -Uri 'https://graph.microsoft.com/v1.0/deviceManagement/applePushNotificationCertificate' `
        -Headers $headers -AllowStatus 404 -Label 'Graph Apple push certificate'
    if ($push.StatusCode -ne 404 -and $push.Body -and $push.Body.expirationDateTime) {
        ConvertTo-CredentialFinding -SourceType Intune -SourceId 'intune' -DisplayName 'Intune' -Kind ApplePushCertificate `
            -KeyId 'apple-push' -CredentialName 'Apple MDM push certificate' -End $push.Body.expirationDateTime
    }

    foreach ($ade in Get-GraphCollection -Uri 'https://graph.microsoft.com/beta/deviceManagement/depOnboardingSettings' -Token $Token -Label 'Graph Apple ADE tokens') {
        if (-not $ade.tokenExpirationDateTime) { continue }
        ConvertTo-CredentialFinding -SourceType Intune -SourceId 'intune' -DisplayName 'Intune' -Kind AppleAdeToken `
            -KeyId ('ade-{0}' -f $ade.id) -CredentialName $ade.tokenName -End $ade.tokenExpirationDateTime
    }

    foreach ($vpp in Get-GraphCollection -Uri 'https://graph.microsoft.com/v1.0/deviceAppManagement/vppTokens' -Token $Token -Label 'Graph Apple VPP tokens') {
        if (-not $vpp.expirationDateTime) { continue }
        ConvertTo-CredentialFinding -SourceType Intune -SourceId 'intune' -DisplayName 'Intune' -Kind AppleVppToken `
            -KeyId ('vpp-{0}' -f $vpp.id) -CredentialName $vpp.organizationName -End $vpp.expirationDateTime
    }
}
