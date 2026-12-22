function Get-WatcherConfig {
    <#
    .SYNOPSIS
    Reads the watcher's settings from app settings (environment variables) and checks the required ones.
    #>
    [CmdletBinding()]
    param()

    $longLead = 0
    if (-not [int]::TryParse((Get-EnvOrDefault -Name 'WATCHER_LONG_LEAD_DAYS' -Default '60'), [ref]$longLead) -or $longLead -lt 30 -or $longLead -gt 365) {
        throw 'WATCHER_LONG_LEAD_DAYS must be a whole number from 30 to 365.'
    }

    $digestDay = [System.DayOfWeek]::Monday
    if (-not [System.Enum]::TryParse([System.DayOfWeek], (Get-EnvOrDefault -Name 'WATCHER_DIGEST_DAY' -Default 'Monday'), $true, [ref]$digestDay)) {
        throw 'WATCHER_DIGEST_DAY must be a day of the week, for example Monday.'
    }

    $config = [pscustomobject]@{
        IdentityClientId    = Get-EnvOrDefault -Name 'WATCHER_IDENTITY_CLIENT_ID'
        TenantId            = Get-EnvOrDefault -Name 'WATCHER_TENANT_ID'
        StateTableUri       = (Get-EnvOrDefault -Name 'WATCHER_STATE_TABLE_URI').TrimEnd('/')
        KeyVaultName        = Get-EnvOrDefault -Name 'WATCHER_KEY_VAULT_NAME'
        TeamsSecretName     = Get-EnvOrDefault -Name 'WATCHER_TEAMS_SECRET_NAME' -Default 'teams-webhook-url'
        HeartbeatSecretName = Get-EnvOrDefault -Name 'WATCHER_HEARTBEAT_SECRET_NAME' -Default 'heartbeat-url'
        UrgentSecretName    = Get-EnvOrDefault -Name 'WATCHER_URGENT_SECRET_NAME' -Default 'urgent-url'
        LongLeadDays        = $longLead
        EnableAppleTokens   = (Get-EnvOrDefault -Name 'WATCHER_ENABLE_APPLE_TOKENS' -Default 'false') -eq 'true'
        DigestDay           = $digestDay
        DryRun              = (Get-EnvOrDefault -Name 'WATCHER_DRY_RUN' -Default 'false') -eq 'true'
    }

    $required = [ordered]@{ TenantId = 'WATCHER_TENANT_ID'; StateTableUri = 'WATCHER_STATE_TABLE_URI' }
    $missing = foreach ($entry in $required.GetEnumerator()) {
        if (-not $config.($entry.Key)) { $entry.Value }
    }
    if ($missing) {
        throw "Missing app settings: $($missing -join ', ')."
    }
    $config
}
