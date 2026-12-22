@{
    RootModule        = 'ExpiryWatcher.psm1'
    ModuleVersion     = '1.1.0'
    GUID              = 'b6f1c0de-5a7e-4c2b-9e1f-3d8a6c4e2f17'
    Author            = 'Jemmy'
    Copyright         = '(c) 2026 Jemmy. MIT licence.'
    Description       = 'Finds Entra ID app secrets and certificates, SAML signing certificates and (optionally) Apple tokens in Intune that are close to expiry, and alerts once per tier change.'
    PowerShellVersion = '7.4'
    FunctionsToExport = @(
        'Get-WatcherConfig'
        'Invoke-ExpiryWatch'
        'Register-WatcherTransport'
        'Initialize-WatcherTransport'
        'Invoke-WatcherRequest'
        'Get-GraphCollection'
        'ConvertFrom-GraphApplication'
        'ConvertFrom-GraphServicePrincipal'
        'Get-AppleTokenFinding'
        'Get-TenantFinding'
        'ConvertTo-UtcDate'
        'ConvertTo-Thumbprint'
        'Get-ExpiryTier'
        'Add-ExpiryAssessment'
        'Get-WatcherState'
        'Compare-WatcherState'
        'Save-WatcherState'
        'Test-DigestDue'
        'Split-Alert'
        'ConvertTo-CardText'
        'ConvertTo-TeamsMessage'
        'ConvertTo-DigestMessage'
        'Send-TeamsMessage'
        'Send-Heartbeat'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    PrivateData       = @{
        PSData = @{
            Tags       = @('Entra', 'MicrosoftGraph', 'AzureFunctions', 'Secrets', 'Certificates', 'ISO27001')
            LicenseUri = 'https://opensource.org/licenses/MIT'
        }
    }
}
