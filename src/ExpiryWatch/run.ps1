param($Timer)

$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

if ($Timer.IsPastDue) {
    Write-Warning 'This run started late (the app was scaled to zero or restarted).'
}

$config = Get-WatcherConfig
$result = Invoke-ExpiryWatch -Config $config
Write-Information ('Run result: {0}' -f ($result | ConvertTo-Json -Compress))
