function Invoke-WatcherHttp {
    <#
    .SYNOPSIS
    Sends one HTTP request and returns the status, headers and parsed body without throwing on HTTP errors.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Request
    )

    $headers = if ($Request.Headers) { $Request.Headers } else { @{} }
    $params = @{
        Method                  = $Request.Method
        Uri                     = $Request.Uri
        Headers                 = $headers
        SkipHttpErrorCheck      = $true
        StatusCodeVariable      = 'statusCode'
        ResponseHeadersVariable = 'responseHeaders'
        TimeoutSec              = 60
    }
    if ($null -ne $Request.Body) {
        $params.Body = $Request.Body
        $params.ContentType = $Request.ContentType
    }

    try {
        $body = Invoke-RestMethod @params
    }
    catch {
        # DNS failures, time-outs and refused connections land here. Status 0 tells the caller it may retry.
        return [pscustomobject]@{ StatusCode = 0; Headers = @{}; Body = $null; Error = $_.Exception.Message }
    }

    [pscustomobject]@{ StatusCode = [int]$statusCode; Headers = $responseHeaders; Body = $body; Error = $null }
}

function Get-HeaderValue {
    <#
    .SYNOPSIS
    Reads one response header by name, case-insensitively, from any dictionary shape.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [object]$Headers,

        [Parameter(Mandatory)]
        [string]$Name
    )

    if ($null -eq $Headers) {
        return $null
    }
    foreach ($key in @($Headers.Keys)) {
        if ($key -eq $Name) {
            return [string](@($Headers[$key])[0])
        }
    }
    $null
}

function Get-RetryDelay {
    <#
    .SYNOPSIS
    Seconds to wait before the next attempt: Retry-After when the server sends it, otherwise exponential back-off.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [object]$Response,

        [Parameter(Mandatory)]
        [int]$Attempt
    )

    $retryAfter = Get-HeaderValue -Headers $Response.Headers -Name 'Retry-After'
    $seconds = 0
    if ($retryAfter -and [int]::TryParse($retryAfter, [ref]$seconds)) {
        return [int][math]::Min([math]::Max($seconds, 1), 60)
    }
    [int][math]::Min([math]::Pow(2, $Attempt), 30)
}

function Get-ErrorCode {
    <#
    .SYNOPSIS
    Pulls a short service error code (for example Authorization_RequestDenied) from an error body, if there is one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [object]$Body
    )

    if ($null -eq $Body -or $Body -is [string]) {
        return $null
    }
    $code = $null
    foreach ($name in @('error', 'odata.error')) {
        $property = $Body.PSObject.Properties[$name]
        if ($property -and $property.Value -and $property.Value.PSObject.Properties['code']) {
            $code = [string]$property.Value.code
        }
    }
    # Only keep something that looks like an error code, never free text that could carry tenant data.
    if ($code -and $code -match '^[A-Za-z0-9_.]{1,80}$') {
        return $code
    }
    $null
}
