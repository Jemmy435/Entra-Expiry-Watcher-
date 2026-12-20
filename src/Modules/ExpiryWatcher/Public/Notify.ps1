function ConvertTo-CardText {
    <#
    .SYNOPSIS
    Makes untrusted text (app names are chosen by whoever registered the app) safe to show in a Teams card.

    .DESCRIPTION
    Strips control and invisible characters, collapses whitespace, shortens long names, escapes Markdown,
    and breaks "scheme://" so a name can't become a clickable link.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text,

        [ValidateRange(10, 500)]
        [int]$MaxLength = 120
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return '(no name)'
    }
    $clean = [regex]::Replace($Text, '[\p{Cc}\p{Cf}]', '')
    $clean = [regex]::Replace($clean, '\s+', ' ').Trim()
    if (-not $clean) {
        return '(no name)'
    }
    if ($clean.Length -gt $MaxLength) {
        $clean = $clean.Substring(0, $MaxLength - 1) + [char]0x2026
    }
    # Escape only what Markdown acts on (emphasis, links, code, headings, quotes, tables), so ordinary names
    # such as "HR (EU)" stay readable even in a client that shows the escapes.
    $clean = [regex]::Replace($clean, '([\\`*_\[\]~#>|])', '\$1')
    if ($clean -match '^([-+]|\d+\.)') {
        $clean = '\' + $clean
    }
    $clean.Replace('://', ':' + [char]0x200B + '//')
}

function Get-DaysText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$Finding
    )

    $days = [int]$Finding.DaysLeft
    if ($Finding.Tier -eq 'Expired') {
        $ago = [math]::Max(-$days, 0)
        if ($ago -le 1) { return 'expired today' }
        return "expired $ago days ago"
    }
    if ($days -le 0) { return 'expires today' }
    if ($days -eq 1) { return 'in 1 day' }
    "in $days days"
}

function ConvertTo-FindingContainer {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [object]$Finding
    )

    $credential = Get-KindLabel -Kind $Finding.Kind
    if ($Finding.CredentialName) {
        $credential += ' "' + (ConvertTo-CardText -Text $Finding.CredentialName -MaxLength 60) + '"'
    }
    $color = switch ($Finding.Tier) {
        'Expired' { 'Attention' }
        'Days7' { 'Attention' }
        'Days14' { 'Warning' }
        'Days30' { 'Warning' }
        default { 'Default' }
    }
    @{
        type      = 'Container'
        separator = $true
        spacing   = 'Medium'
        items     = @(
            @{ type = 'TextBlock'; text = (Get-TierLabel -Tier $Finding.Tier); weight = 'Bolder'; color = $color; wrap = $true }
            @{
                type  = 'FactSet'
                facts = @(
                    @{ title = 'App'; value = (ConvertTo-CardText -Text $Finding.DisplayName) }
                    @{ title = 'Credential'; value = $credential }
                    @{ title = 'Expires'; value = ('{0} ({1})' -f $Finding.EndDateTime.UtcDateTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture), (Get-DaysText -Finding $Finding)) }
                    @{ title = 'Next step'; value = [string]$Finding.Note }
                )
            }
        )
    }
}

function ConvertTo-AdaptiveMessage {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [object[]]$Body
    )

    @{
        type        = 'message'
        attachments = @(
            @{
                contentType = 'application/vnd.microsoft.card.adaptive'
                contentUrl  = $null
                content     = @{
                    '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'
                    type      = 'AdaptiveCard'
                    version   = '1.4'
                    msteams   = @{ width = 'Full' }
                    body      = $Body
                }
            }
        )
    }
}

function ConvertTo-TeamsMessage {
    <#
    .SYNOPSIS
    Builds the Teams card for credentials whose tier just got worse, most urgent first.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [object[]]$Alert,

        [ValidateRange(1, 50)]
        [int]$MaxItems = 15
    )

    $findings = @($Alert | ForEach-Object { if ($_.PSObject.Properties['Finding']) { $_.Finding } else { $_ } } |
            Sort-Object -Property @{ Expression = { Get-TierRank -Tier $_.Tier }; Descending = $true }, @{ Expression = { $_.EndDateTime }; Descending = $false })
    $count = $findings.Count
    $title = if ($count -eq 1) { '1 credential needs attention' } else { "$count credentials need attention" }

    $body = [System.Collections.Generic.List[object]]::new()
    $body.Add(@{ type = 'TextBlock'; text = $title; weight = 'Bolder'; size = 'Medium'; wrap = $true })
    $body.Add(@{ type = 'TextBlock'; text = 'Each one moved into a more urgent tier since the last check.'; isSubtle = $true; wrap = $true; spacing = 'None' })
    foreach ($finding in ($findings | Select-Object -First $MaxItems)) {
        $body.Add((ConvertTo-FindingContainer -Finding $finding))
    }
    if ($count -gt $MaxItems) {
        $body.Add(@{ type = 'TextBlock'; text = "...and $($count - $MaxItems) more. The Monday digest lists them all."; isSubtle = $true; wrap = $true })
    }
    ConvertTo-AdaptiveMessage -Body $body.ToArray()
}

function ConvertTo-DigestMessage {
    <#
    .SYNOPSIS
    Builds the weekly digest: counts per tier, then the soonest to expire. Sent even when nothing is due,
    so a quiet channel always means "checked and fine", never "the watcher stopped".
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Finding,

        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now,

        [ValidateRange(1, 50)]
        [int]$MaxItems = 15,

        [switch]$Baseline
    )

    $due = @($Finding | Where-Object { $_.Tier -ne 'Ok' -and $_.Notify } |
            Sort-Object -Property @{ Expression = { $_.EndDateTime }; Descending = $false })
    $apps = @($Finding | Select-Object -ExpandProperty SourceId -Unique).Count
    $date = $Now.UtcDateTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)

    $title = if ($Baseline) { 'Expiry watcher is now tracking this tenant' } else { "Weekly credential digest, $date" }
    $summary = '{0} credentials checked across {1} apps. {2} need attention.' -f $Finding.Count, $apps, $due.Count
    if ($Baseline) {
        $summary += ' From now on you get a card only when one of them moves into a more urgent tier.'
    }

    $tiers = foreach ($tier in @('Expired', 'Days7', 'Days14', 'Days30', 'Early')) {
        $n = @($due | Where-Object { $_.Tier -eq $tier }).Count
        if ($n) { @{ title = (Get-TierLabel -Tier $tier); value = [string]$n } }
    }

    $body = [System.Collections.Generic.List[object]]::new()
    $body.Add(@{ type = 'TextBlock'; text = $title; weight = 'Bolder'; size = 'Medium'; wrap = $true })
    $body.Add(@{ type = 'TextBlock'; text = $summary; wrap = $true; spacing = 'None' })
    if ($tiers) {
        $body.Add(@{ type = 'FactSet'; facts = @($tiers) })
    }
    else {
        $body.Add(@{ type = 'TextBlock'; text = 'Nothing expires in the next 30 days.'; isSubtle = $true; wrap = $true })
    }
    foreach ($finding in ($due | Select-Object -First $MaxItems)) {
        $body.Add((ConvertTo-FindingContainer -Finding $finding))
    }
    if ($due.Count -gt $MaxItems) {
        $body.Add(@{ type = 'TextBlock'; text = "...and $($due.Count - $MaxItems) more in the state table."; isSubtle = $true; wrap = $true })
    }
    ConvertTo-AdaptiveMessage -Body $body.ToArray()
}

function Send-TeamsMessage {
    <#
    .SYNOPSIS
    Posts a card to a Teams channel through a Workflows webhook. Throws if Teams doesn't accept it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Url,

        [Parameter(Mandatory)]
        [hashtable]$Message
    )

    $json = $Message | ConvertTo-Json -Depth 20 -Compress
    $null = Invoke-WatcherRequest -Method Post -Uri $Url -Body $json -ContentType 'application/json' -MaxAttempts 3 -Label 'Teams webhook'
}

function Send-Heartbeat {
    <#
    .SYNOPSIS
    Pings the outside heartbeat check (start, success or fail). Never throws: a missed ping raises the alarm by itself.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Url,

        [ValidateSet('start', 'success', 'fail')]
        [string]$Signal = 'success',

        [AllowEmptyString()]
        [string]$Message = ''
    )

    if ([string]::IsNullOrWhiteSpace($Url)) {
        return $false
    }
    $base = $Url.Trim().TrimEnd('/')
    $target = if ($Signal -eq 'success') { $base } else { '{0}/{1}' -f $base, $Signal }
    if ($Message.Length -gt 1000) {
        $Message = $Message.Substring(0, 1000)
    }
    try {
        $null = Invoke-WatcherRequest -Method Post -Uri $target -Body $Message -ContentType 'text/plain' -MaxAttempts 3 -Label 'Heartbeat'
        return $true
    }
    catch {
        Write-Warning "Heartbeat ping ($Signal) failed: $($_.Exception.Message)"
        return $false
    }
}

function Get-WatcherSecret {
    <#
    .SYNOPSIS
    Reads one secret from Key Vault with the managed identity. A secret that isn't set yet gives $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$VaultName,

        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $uri = 'https://{0}.vault.azure.net/secrets/{1}?api-version=7.4' -f $VaultName, [uri]::EscapeDataString($Name)
    $response = Invoke-WatcherRequest -Method Get -Uri $uri -Headers @{ Authorization = "Bearer $Token" } -AllowStatus 404 -Label "Key Vault secret $Name"
    if ($response.StatusCode -eq 404 -or -not $response.Body) {
        return $null
    }
    $value = [string]$response.Body.value
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $null
    }
    $value.Trim()
}
