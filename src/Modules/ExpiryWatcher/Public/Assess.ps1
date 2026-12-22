function Get-ExpiryTier {
    <#
    .SYNOPSIS
    Puts an expiry date into a tier: Expired, Days7, Days14, Days30, Early (long-lead items only) or Ok.

    .PARAMETER FirstWarningDays
    How early the first warning comes. 30 for app secrets and certificates; longer for SAML certificates and
    Apple tokens, where someone outside IT (a vendor, Apple Business Manager) has to act too.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [System.DateTimeOffset]$End,

        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now,

        [ValidateRange(30, 365)]
        [int]$FirstWarningDays = 30
    )

    if ($End -le $Now) {
        return 'Expired'
    }
    $daysLeft = ($End - $Now).TotalDays
    if ($daysLeft -le 7) { return 'Days7' }
    if ($daysLeft -le 14) { return 'Days14' }
    if ($daysLeft -le 30) { return 'Days30' }
    if ($daysLeft -le $FirstWarningDays) { return 'Early' }
    'Ok'
}

function Add-ExpiryAssessment {
    <#
    .SYNOPSIS
    Adds Tier, DaysLeft, HasReplacement, Notify, Urgent, LongExpired and Note to each finding.

    .DESCRIPTION
    HasReplacement: another credential of the same kind on the same app lasts longer and is already valid,
    so the owner has probably started rotating. The alert still goes out, because a new secret existing
    doesn't prove the app uses it; only the advice changes.
    Notify is false for SAML certificates that aren't the active signing certificate.
    Urgent: seven days or less to go, or expired in the last seven days. Drives the second alert route.
    LongExpired: expired more than 30 days ago. If that broke something, someone has noticed; it's clean-up now, so
    these are counted in the summary and the digest instead of pushing newer problems off the card.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Finding,

        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now,

        [ValidateRange(30, 365)]
        [int]$LongLeadDays = 60
    )

    $longLeadKinds = @('SamlSigningCertificate', 'ApplePushCertificate', 'AppleAdeToken', 'AppleVppToken')

    foreach ($item in $Finding) {
        $firstWarning = if ($longLeadKinds -contains $item.Kind) { $LongLeadDays } else { 30 }
        $item | Add-Member -NotePropertyName Tier -NotePropertyValue (Get-ExpiryTier -End $item.EndDateTime -Now $Now -FirstWarningDays $firstWarning) -Force
        $item | Add-Member -NotePropertyName DaysLeft -NotePropertyValue ([int][math]::Floor(($item.EndDateTime - $Now).TotalDays)) -Force
    }

    foreach ($item in $Finding) {
        $hasReplacement = $false
        if ($item.Tier -ne 'Ok') {
            $hasReplacement = [bool](@($Finding | Where-Object {
                        $_.SourceId -eq $item.SourceId -and
                        $_.Kind -eq $item.Kind -and
                        $_.KeyId -ne $item.KeyId -and
                        $_.EndDateTime -gt $item.EndDateTime -and
                        $_.Tier -eq 'Ok' -and
                        ($null -eq $_.StartDateTime -or $_.StartDateTime -le $Now)
                    }).Count)
        }
        $notify = -not ($item.Kind -eq 'SamlSigningCertificate' -and -not $item.IsActive)
        $item | Add-Member -NotePropertyName HasReplacement -NotePropertyValue $hasReplacement -Force
        $item | Add-Member -NotePropertyName Notify -NotePropertyValue $notify -Force
        $item | Add-Member -NotePropertyName Urgent -NotePropertyValue ($notify -and $item.EndDateTime -le $Now.AddDays(7) -and $item.EndDateTime -gt $Now.AddDays(-7)) -Force
        $item | Add-Member -NotePropertyName LongExpired -NotePropertyValue ($item.EndDateTime -lt $Now.AddDays(-30)) -Force
        $item | Add-Member -NotePropertyName Note -NotePropertyValue (Get-NextStep -Finding $item -HasReplacement $hasReplacement) -Force
    }

    $Finding
}
