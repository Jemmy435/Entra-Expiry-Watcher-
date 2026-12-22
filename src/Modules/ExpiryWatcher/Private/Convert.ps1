function ConvertTo-CredentialFinding {
    <#
    .SYNOPSIS
    Builds the one object shape every collector returns.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Application', 'ServicePrincipal', 'ApplePush', 'AppleAde', 'AppleVpp')]
        [string]$SourceType,

        [Parameter(Mandatory)]
        [string]$SourceId,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$AppId,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$DisplayName,

        [Parameter(Mandatory)]
        [string]$Kind,

        [Parameter(Mandatory)]
        [string]$KeyId,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$KeyDisplayName,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$Thumbprint,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$AppleId,

        [AllowNull()]
        [object]$Start,

        [Parameter(Mandatory)]
        [object]$End,

        [bool]$IsActive = $true
    )

    [pscustomobject]@{
        SourceType     = $SourceType
        SourceId       = $SourceId
        AppId          = $AppId
        DisplayName    = $DisplayName
        Kind           = $Kind
        KeyId          = $KeyId
        CredentialName = $KeyDisplayName
        Thumbprint     = $Thumbprint
        AppleId        = $AppleId
        StartDateTime  = ConvertTo-UtcDate -Value $Start
        EndDateTime    = ConvertTo-UtcDate -Value $End
        IsActive       = $IsActive
    }
}

function Get-EnvOrDefault {
    <#
    .SYNOPSIS
    Reads an app setting, falling back to a default when it is missing or blank.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [AllowEmptyString()]
        [string]$Default = ''
    )

    $value = [System.Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $Default
    }
    $value.Trim()
}

function Get-TierRank {
    <#
    .SYNOPSIS
    Orders tiers from harmless to urgent so the watcher can tell when one gets worse.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Tier
    )

    switch ($Tier) {
        'Early' { 1 }
        'Days30' { 2 }
        'Days14' { 3 }
        'Days7' { 4 }
        'Expired' { 5 }
        default { 0 }
    }
}

function Get-TierLabel {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Tier
    )

    switch ($Tier) {
        'Expired' { 'Expired' }
        'Days7' { 'Expires within 7 days' }
        'Days14' { 'Expires within 14 days' }
        'Days30' { 'Expires within 30 days' }
        'Early' { 'Early warning' }
        default { 'OK' }
    }
}

function Get-SourceLabel {
    <#
    .SYNOPSIS
    How a source is called in messages, for example when it couldn't be read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Source
    )

    switch ($Source) {
        'Application' { 'app registrations' }
        'ServicePrincipal' { 'enterprise apps' }
        'ApplePush' { 'the Apple push certificate' }
        'AppleAde' { 'Apple ADE tokens' }
        'AppleVpp' { 'Apple VPP tokens' }
        default { $Source }
    }
}

function Get-KindLabel {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Kind
    )

    switch ($Kind) {
        'ClientSecret' { 'Client secret' }
        'Certificate' { 'Certificate' }
        'ServicePrincipalSecret' { 'Enterprise app secret' }
        'ServicePrincipalCertificate' { 'Enterprise app certificate' }
        'SamlSigningCertificate' { 'SAML signing certificate' }
        'ApplePushCertificate' { 'Apple push certificate' }
        'AppleAdeToken' { 'Apple enrollment (ADE) token' }
        'AppleVppToken' { 'Apple apps (VPP) token' }
        default { 'Credential' }
    }
}

function Get-NextStep {
    <#
    .SYNOPSIS
    One plain sentence telling the owner what to do about a finding.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$Finding,

        [bool]$HasReplacement
    )

    switch ($Finding.Kind) {
        'SamlSigningCertificate' {
            if (-not $Finding.IsActive) { return 'Not the active signing certificate. Delete it when nothing needs it.' }
            if ($HasReplacement) { return 'A newer certificate exists. Make it active once the app has imported it.' }
            return 'Create a new certificate, send it to the app vendor, then make it active.'
        }
        'ApplePushCertificate' { return 'Renew in Intune with the same Apple ID. A new certificate means re-enrolling every Apple device.' }
        'AppleAdeToken' { return 'Download a new server token from Apple Business Manager and upload it to Intune.' }
        'AppleVppToken' { return 'Download a new content token from Apple Business Manager and upload it to Intune.' }
    }

    if ($Finding.Tier -eq 'Expired') {
        if ($HasReplacement) { return 'Expired. A newer credential exists: confirm nothing still uses this one, then delete it.' }
        return 'Expired. If the app still needs it, create a new one and update the app.'
    }
    if ($HasReplacement) {
        return 'A newer credential exists. Confirm the app uses it, then delete this one.'
    }
    'Create a new credential, update the app, then delete this one.'
}
