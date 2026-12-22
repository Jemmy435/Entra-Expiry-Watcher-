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

function Get-DateText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Date
    )

    $Date.UtcDateTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-CredentialText {
    <#
    .SYNOPSIS
    The kind of credential and its name, for example: Client secret "prod".
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$Finding
    )

    $text = Get-KindLabel -Kind $Finding.Kind
    if ($Finding.CredentialName) {
        $text += ' "' + (ConvertTo-CardText -Text $Finding.CredentialName -MaxLength 60) + '"'
    }
    $text
}

function Get-LineText {
    <#
    .SYNOPSIS
    One credential on one line, for the summary and the digest.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$Finding
    )

    $credential = Get-CredentialText -Finding $Finding
    if ($credential -notmatch '^(Apple|SAML)') {
        $credential = $credential.Substring(0, 1).ToLowerInvariant() + $credential.Substring(1)
    }
    $app = ConvertTo-CardText -Text $Finding.DisplayName
    $text = '**{0}** ({1}): {2}, {3}' -f (Get-DaysText -Finding $Finding), (Get-DateText -Date $Finding.EndDateTime), $app, $credential
    if ($Finding.HasReplacement) {
        $text += '. A newer one exists.'
    }
    $text
}

function ConvertTo-FindingContainer {
    <#
    .SYNOPSIS
    One credential on an alert card, with everything needed to act on it.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [object]$Finding
    )

    $color = switch ($Finding.Tier) {
        'Expired' { 'Attention' }
        'Days7' { 'Attention' }
        'Days14' { 'Warning' }
        'Days30' { 'Warning' }
        default { 'Default' }
    }
    $facts = @(
        @{ title = 'App'; value = (ConvertTo-CardText -Text $Finding.DisplayName) }
        @{ title = 'Credential'; value = (Get-CredentialText -Finding $Finding) }
        @{ title = 'Expires'; value = ('{0} ({1})' -f (Get-DateText -Date $Finding.EndDateTime), (Get-DaysText -Finding $Finding)) }
        if ($Finding.AppleId) { @{ title = 'Apple ID'; value = (ConvertTo-CardText -Text $Finding.AppleId) } }
        @{ title = 'Next step'; value = [string]$Finding.Note }
    )
    @{
        type      = 'Container'
        separator = $true
        spacing   = 'Medium'
        items     = @(
            @{ type = 'TextBlock'; text = (Get-TierLabel -Tier $Finding.Tier); weight = 'Bolder'; color = $color; wrap = $true }
            @{ type = 'FactSet'; facts = $facts }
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

function Split-Alert {
    <#
    .SYNOPSIS
    Sorts alerts, most urgent first, and splits them over as many cards as it takes to name every one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Alert,

        [ValidateRange(1, 15)]
        [int]$PerCard = 10
    )

    $sorted = @($Alert | Sort-Object -Property @{ Expression = { Get-TierRank -Tier $_.Finding.Tier }; Descending = $true }, @{ Expression = { $_.Finding.EndDateTime }; Descending = $false })
    $parts = [int][math]::Ceiling($sorted.Count / $PerCard)
    for ($part = 1; $part -le $parts; $part++) {
        [pscustomobject]@{
            Alerts = @($sorted | Select-Object -Skip (($part - 1) * $PerCard) -First $PerCard)
            Part   = $part
            Parts  = $parts
            Total  = $sorted.Count
        }
    }
}

function ConvertTo-TeamsMessage {
    <#
    .SYNOPSIS
    Builds one Teams card from one batch of Split-Alert.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [object]$Batch
    )

    $title = if ($Batch.Total -eq 1) { '1 credential needs attention' } else { "$($Batch.Total) credentials need attention" }
    if ($Batch.Parts -gt 1) {
        $title += " ($($Batch.Part) of $($Batch.Parts))"
    }

    $body = [System.Collections.Generic.List[object]]::new()
    $body.Add(@{ type = 'TextBlock'; text = $title; weight = 'Bolder'; size = 'Medium'; wrap = $true })
    $subject = $Batch.Total -eq 1 ? 'It' : 'Each one'
    $body.Add(@{ type = 'TextBlock'; text = "$subject moved into a more urgent tier since the last check."; isSubtle = $true; wrap = $true; spacing = 'None' })
    foreach ($alert in $Batch.Alerts) {
        $body.Add((ConvertTo-FindingContainer -Finding $alert.Finding))
    }
    ConvertTo-AdaptiveMessage -Body $body.ToArray()
}

function ConvertTo-DigestMessage {
    <#
    .SYNOPSIS
    Builds the first summary (-Baseline) or the weekly digest: one line for everything that needs attention.

    .DESCRIPTION
    Returns as many cards as it takes to name them all. Credentials that expired more than 30 days ago are only
    counted, so they can't push newer problems off the card. A digest goes out even when nothing is due, so a quiet
    channel always means "checked and fine", never "the watcher stopped".
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Finding,

        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now,

        [ValidateRange(1, 30)]
        [int]$PerCard = 30,

        [AllowEmptyCollection()]
        [string[]]$FailedSource = @(),

        [switch]$Baseline
    )

    $listed = @($Finding | Where-Object { $_.Notify -and $_.Tier -ne 'Ok' -and -not $_.LongExpired })
    $old = @($Finding | Where-Object { $_.Notify -and $_.LongExpired }).Count
    $apps = @($Finding | Select-Object -ExpandProperty SourceId -Unique).Count

    # What just expired may be breaking something right now, so it comes first, then whatever expires soonest.
    $lines = @(
        $listed | Where-Object { $_.Tier -eq 'Expired' } | Sort-Object -Property EndDateTime -Descending | ForEach-Object { @{ Heading = 'Expired in the last 30 days'; Finding = $_ } }
        $listed | Where-Object { $_.Tier -ne 'Expired' } | Sort-Object -Property EndDateTime | ForEach-Object { @{ Heading = 'Coming up'; Finding = $_ } }
    )

    $title = if ($Baseline) { 'Expiry watcher is now tracking this tenant' } else { "Weekly credential digest, $(Get-DateText -Date $Now)" }
    $summary = '{0} credentials checked across {1} apps. {2} {3} attention.' -f $Finding.Count, $apps, $listed.Count, ($listed.Count -eq 1 ? 'needs' : 'need')
    if ($Baseline) {
        $summary += ' From now on you get a card when one of them moves into a more urgent tier.'
    }

    $parts = [int][math]::Max(1, [math]::Ceiling($lines.Count / $PerCard))
    for ($part = 1; $part -le $parts; $part++) {
        $body = [System.Collections.Generic.List[object]]::new()
        $partTitle = $parts -gt 1 ? "$title ($part of $parts)" : $title
        $body.Add(@{ type = 'TextBlock'; text = $partTitle; weight = 'Bolder'; size = 'Medium'; wrap = $true })

        if ($part -eq 1) {
            $body.Add(@{ type = 'TextBlock'; text = $summary; wrap = $true; spacing = 'None' })
            if ($FailedSource.Count) {
                $names = @($FailedSource | ForEach-Object { Get-SourceLabel -Source $_ }) -join ', '
                $body.Add(@{ type = 'TextBlock'; text = "Not checked this time: $names. The watcher couldn't read them."; color = 'Attention'; wrap = $true })
            }
            if (-not $lines.Count) {
                $body.Add(@{ type = 'TextBlock'; text = 'Nothing is close to expiry.'; isSubtle = $true; wrap = $true })
            }
        }

        $slice = @($lines | Select-Object -Skip (($part - 1) * $PerCard) -First $PerCard)
        foreach ($heading in @($slice | ForEach-Object { $_.Heading } | Select-Object -Unique)) {
            $body.Add(@{ type = 'TextBlock'; text = $heading; weight = 'Bolder'; wrap = $true; separator = $true })
            foreach ($line in @($slice | Where-Object { $_.Heading -eq $heading })) {
                $body.Add(@{ type = 'TextBlock'; text = (Get-LineText -Finding $line.Finding); wrap = $true; spacing = 'Small' })
            }
        }

        if ($part -eq $parts -and $old) {
            $body.Add(@{ type = 'TextBlock'; text = "Clean-up: $old expired more than 30 days ago. Delete them if nothing uses them."; isSubtle = $true; wrap = $true; separator = $true })
        }
        ConvertTo-AdaptiveMessage -Body $body.ToArray()
    }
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
