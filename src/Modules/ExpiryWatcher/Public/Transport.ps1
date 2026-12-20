function Initialize-WatcherTransport {
    <#
    .SYNOPSIS
    Restores the real HTTP client and sleep, and clears cached tokens.
    #>
    [CmdletBinding()]
    param()

    $script:WatcherTransport = @{
        Invoke = { param([hashtable]$Request) Invoke-WatcherHttp -Request $Request }
        Sleep  = { param([int]$Seconds) Start-Sleep -Seconds $Seconds }
    }
    $script:WatcherTokenCache = @{}
}

function Register-WatcherTransport {
    <#
    .SYNOPSIS
    Swaps the HTTP client (and the sleep between retries) for test doubles, so tests never touch a real tenant.

    .PARAMETER Invoke
    Receives a hashtable with Method, Uri, Headers, Body and ContentType, and returns an object with StatusCode, Headers and Body.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock]$Invoke,

        [scriptblock]$Sleep = { param([int]$Seconds) $null = $Seconds }
    )

    $script:WatcherTransport = @{ Invoke = $Invoke; Sleep = $Sleep }
    $script:WatcherTokenCache = @{}
}

function Invoke-WatcherRequest {
    <#
    .SYNOPSIS
    Sends a request through the current transport, retrying throttling (429), time-outs and 5xx errors.

    .DESCRIPTION
    Errors name the request by its Label only, never by URL, because some URLs (Teams webhook, heartbeat) are secrets.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Get', 'Post', 'Put', 'Delete', 'Patch')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Uri,

        [Parameter(Mandatory)]
        [string]$Label,

        [hashtable]$Headers = @{},

        [AllowNull()]
        [object]$Body,

        [string]$ContentType = 'application/json',

        [ValidateRange(1, 10)]
        [int]$MaxAttempts = 5,

        [int[]]$AllowStatus = @()
    )

    for ($attempt = 1; ; $attempt++) {
        $request = @{ Method = $Method; Uri = $Uri; Headers = $Headers; Body = $Body; ContentType = $ContentType }
        $response = & $script:WatcherTransport.Invoke $request
        $status = [int]$response.StatusCode

        if (($status -ge 200 -and $status -lt 300) -or $AllowStatus -contains $status) {
            return $response
        }

        $retryable = $status -eq 0 -or $status -eq 408 -or $status -eq 429 -or ($status -ge 500 -and $status -le 504)
        if (-not $retryable -or $attempt -ge $MaxAttempts) {
            $detail = if ($status -eq 0) { 'no response' } else { "HTTP $status" }
            $code = Get-ErrorCode -Body $response.Body
            if ($code) {
                $detail += " ($code)"
            }
            throw "$Label failed: $detail after $attempt attempt(s)."
        }

        & $script:WatcherTransport.Sleep (Get-RetryDelay -Response $response -Attempt $attempt)
    }
}
