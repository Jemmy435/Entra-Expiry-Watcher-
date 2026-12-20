function Get-WatcherAccessToken {
    <#
    .SYNOPSIS
    Gets an access token for one Azure resource from the app's managed identity. No secret is involved.

    .DESCRIPTION
    In Azure Functions the platform publishes a local identity endpoint (IDENTITY_ENDPOINT and IDENTITY_HEADER).
    For a local dry run with no such endpoint, the signed-in Azure CLI user is used instead.
    Tokens are cached for the rest of the run.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Resource,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$ClientId
    )

    $cacheKey = '{0}|{1}' -f $Resource, $ClientId
    $cached = $script:WatcherTokenCache[$cacheKey]
    if ($cached -and $cached.ExpiresOn -gt [System.DateTimeOffset]::UtcNow.AddMinutes(5)) {
        return $cached.Token
    }

    if (-not $env:IDENTITY_ENDPOINT -or -not $env:IDENTITY_HEADER) {
        if (Get-Command -Name 'az' -ErrorAction SilentlyContinue) {
            $cliToken = & az account get-access-token --resource $Resource --query accessToken --output tsv 2>$null
            if ($LASTEXITCODE -eq 0 -and $cliToken) {
                $script:WatcherTokenCache[$cacheKey] = @{ Token = $cliToken; ExpiresOn = [System.DateTimeOffset]::UtcNow.AddMinutes(30) }
                return $cliToken
            }
        }
        throw 'No managed identity endpoint found. Run this in Azure, or sign in with the Azure CLI for a local dry run.'
    }

    $uri = '{0}?resource={1}&api-version=2019-08-01' -f $env:IDENTITY_ENDPOINT, [uri]::EscapeDataString($Resource)
    if ($ClientId) {
        $uri += '&client_id=' + [uri]::EscapeDataString($ClientId)
    }

    $response = Invoke-WatcherRequest -Method Get -Uri $uri -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER } -Label 'Managed identity token'
    $token = [string]$response.Body.access_token
    if (-not $token) {
        throw 'Managed identity token: the endpoint returned no access token.'
    }

    $expiresOn = [System.DateTimeOffset]::UtcNow.AddMinutes(30)
    $seconds = 0L
    if ([long]::TryParse([string]$response.Body.expires_on, [ref]$seconds)) {
        $expiresOn = [System.DateTimeOffset]::FromUnixTimeSeconds($seconds)
    }
    $script:WatcherTokenCache[$cacheKey] = @{ Token = $token; ExpiresOn = $expiresOn }
    $token
}
