function Get-TableHeader {
    <#
    .SYNOPSIS
    Headers for Azure Table Storage with an Entra token (shared keys are off on the account).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [string]$Token
    )

    @{
        Authorization  = "Bearer $Token"
        'x-ms-version' = '2020-12-06'
        'x-ms-date'    = [datetime]::UtcNow.ToString('R', [System.Globalization.CultureInfo]::InvariantCulture)
        Accept         = 'application/json;odata=nometadata'
    }
}

function Get-EntityUri {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$TableUri,

        [Parameter(Mandatory)]
        [string]$PartitionKey,

        [Parameter(Mandatory)]
        [string]$RowKey
    )

    $pk = [uri]::EscapeDataString($PartitionKey.Replace("'", "''"))
    $rk = [uri]::EscapeDataString($RowKey.Replace("'", "''"))
    "{0}(PartitionKey='{1}',RowKey='{2}')" -f $TableUri, $pk, $rk
}

function Get-WatcherState {
    <#
    .SYNOPSIS
    Reads the state table: what the watcher saw last time and which tier it last alerted on.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TableUri,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $credentials = @{}
    $meta = @{}
    $continuation = ''
    do {
        $response = Invoke-WatcherRequest -Method Get -Uri ($TableUri + '()' + $continuation) -Headers (Get-TableHeader -Token $Token) -Label 'State table read'
        foreach ($entity in @($response.Body.value)) {
            if ($null -eq $entity) { continue }
            # JSON parsing may have turned stored dates into DateTime values; keep them as ISO text so comparisons are exact.
            foreach ($field in @('EndDateTime', 'FirstSeen')) {
                $property = $entity.PSObject.Properties[$field]
                if ($property -and $null -ne $property.Value -and $property.Value -isnot [string]) {
                    $property.Value = (ConvertTo-UtcDate -Value $property.Value).ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
                }
            }
            if ($entity.PartitionKey -eq 'meta') {
                $meta[[string]$entity.RowKey] = $entity
            }
            else {
                $credentials['{0}|{1}' -f $entity.PartitionKey, $entity.RowKey] = $entity
            }
        }
        $nextPartition = Get-HeaderValue -Headers $response.Headers -Name 'x-ms-continuation-NextPartitionKey'
        $nextRow = Get-HeaderValue -Headers $response.Headers -Name 'x-ms-continuation-NextRowKey'
        $continuation = if ($nextPartition) {
            '?NextPartitionKey={0}&NextRowKey={1}' -f [uri]::EscapeDataString($nextPartition), [uri]::EscapeDataString([string]$nextRow)
        }
        else {
            $null
        }
    } while ($continuation)

    [pscustomobject]@{ Credentials = $credentials; Meta = $meta }
}

function ConvertTo-StateEntity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Finding,

        [Parameter(Mandatory)]
        [string]$LastNotifiedTier,

        [Parameter(Mandatory)]
        [string]$FirstSeen
    )

    $name = [string]$Finding.DisplayName
    if ($name.Length -gt 200) {
        $name = $name.Substring(0, 200)
    }
    [pscustomobject]@{
        PartitionKey     = [string]$Finding.SourceId
        RowKey           = [string]$Finding.KeyId
        SourceType       = [string]$Finding.SourceType
        Kind             = [string]$Finding.Kind
        AppId            = [string]$Finding.AppId
        DisplayName      = $name
        CredentialName   = [string]$Finding.CredentialName
        Thumbprint       = [string]$Finding.Thumbprint
        EndDateTime      = $Finding.EndDateTime.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
        Tier             = [string]$Finding.Tier
        LastNotifiedTier = $LastNotifiedTier
        HasReplacement   = [bool]$Finding.HasReplacement
        IsActive         = [bool]$Finding.IsActive
        FirstSeen        = $FirstSeen
    }
}

function Compare-WatcherState {
    <#
    .SYNOPSIS
    Works out what to write and what to alert on. Pure: no I/O, so it is fully unit-tested.

    .DESCRIPTION
    - First run (-Baseline): record everything and alert on nothing one by one. The summary card covers it.
    - Later runs: alert when a credential's tier is worse than the tier it last alerted on, so each credential
      alerts at most once per tier.
    - A later expiry date means it was renewed in place, which is how Apple tokens work: same ID, new date. Its
      warnings then start over. Without this, a token renewed at the last minute would stay silent next time.
    - Credentials that are gone from the tenant are removed, unless their source couldn't be read this time.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Finding,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [hashtable]$State,

        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now,

        [switch]$Baseline,

        [AllowEmptyCollection()]
        [string[]]$FailedSource = @()
    )

    $nowText = $Now.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
    $compared = @('Kind', 'DisplayName', 'CredentialName', 'Thumbprint', 'EndDateTime', 'Tier', 'LastNotifiedTier', 'HasReplacement', 'IsActive')
    $writes = [System.Collections.Generic.List[object]]::new()
    $alerts = [System.Collections.Generic.List[object]]::new()
    $seen = @{}

    foreach ($item in $Finding) {
        $key = '{0}|{1}' -f $item.SourceId, $item.KeyId
        $seen[$key] = $true
        $previous = $State[$key]

        $previousNotified = if ($previous -and $previous.LastNotifiedTier) { [string]$previous.LastNotifiedTier } else { 'Ok' }
        if ($previous -and $previous.EndDateTime -and $item.EndDateTime -gt (ConvertTo-UtcDate -Value $previous.EndDateTime).AddDays(1)) {
            $previousNotified = 'Ok'
        }

        $alert = (-not $Baseline) -and $item.Notify -and ((Get-TierRank -Tier $item.Tier) -gt (Get-TierRank -Tier $previousNotified))
        $notified = if ($alert -or ($Baseline -and $item.Notify)) { [string]$item.Tier } else { $previousNotified }
        $firstSeen = if ($previous -and $previous.FirstSeen) { [string]$previous.FirstSeen } else { $nowText }

        $entity = ConvertTo-StateEntity -Finding $item -LastNotifiedTier $notified -FirstSeen $firstSeen
        $changed = $true
        if ($previous) {
            $changed = $false
            foreach ($field in $compared) {
                if ([string]$previous.$field -cne [string]$entity.$field) {
                    $changed = $true
                    break
                }
            }
        }

        $writes.Add([pscustomobject]@{ Key = $key; Entity = $entity; PreviousNotifiedTier = $previousNotified; Alert = $alert; Changed = $changed })
        if ($alert) {
            $alerts.Add([pscustomobject]@{ Key = $key; Finding = $item; From = $previousNotified })
        }
    }

    $removed = foreach ($key in $State.Keys) {
        if (-not $seen.ContainsKey($key) -and $FailedSource -notcontains $State[$key].SourceType) { $State[$key] }
    }

    [pscustomobject]@{
        Writes  = $writes.ToArray()
        Alerts  = $alerts.ToArray()
        Removed = @($removed)
    }
}

function Save-WatcherState {
    <#
    .SYNOPSIS
    Writes the plan from Compare-WatcherState to the table.

    .PARAMETER DeliveredKey
    The alerts that Teams accepted. Any other alert keeps its old tier in the table, so it goes out on the next run
    instead of being lost.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [object]$Plan,

        [Parameter(Mandatory)]
        [string]$TableUri,

        [Parameter(Mandatory)]
        [string]$Token,

        [AllowEmptyCollection()]
        [string[]]$DeliveredKey = @()
    )

    $written = 0
    foreach ($write in $Plan.Writes) {
        $entity = $write.Entity
        if ($write.Alert -and $DeliveredKey -notcontains $write.Key) {
            $entity = $entity.PSObject.Copy()
            $entity.LastNotifiedTier = $write.PreviousNotifiedTier
        }
        elseif (-not $write.Changed) {
            continue
        }
        $uri = Get-EntityUri -TableUri $TableUri -PartitionKey $entity.PartitionKey -RowKey $entity.RowKey
        $null = Invoke-WatcherRequest -Method Put -Uri $uri -Headers (Get-TableHeader -Token $Token) `
            -Body ($entity | ConvertTo-Json -Compress) -Label 'State table write'
        $written++
    }

    foreach ($old in $Plan.Removed) {
        $uri = Get-EntityUri -TableUri $TableUri -PartitionKey ([string]$old.PartitionKey) -RowKey ([string]$old.RowKey)
        $headers = Get-TableHeader -Token $Token
        $headers['If-Match'] = '*'
        $null = Invoke-WatcherRequest -Method Delete -Uri $uri -Headers $headers -AllowStatus 404 -Label 'State table delete'
        $written++
    }
    $written
}

function Save-DigestDate {
    <#
    .SYNOPSIS
    Records that the whole list went out today, as the first summary or as a weekly digest.

    .DESCRIPTION
    Written last. Until it exists the watcher is still on its first run, so a first run that was cut off halfway
    starts over instead of alerting on everything it hadn't recorded yet.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TableUri,

        [Parameter(Mandatory)]
        [string]$Token,

        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now
    )

    # The "d" in front keeps JSON parsing from turning the text into a date.
    $date = 'd' + $Now.UtcDateTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    $body = @{ PartitionKey = 'meta'; RowKey = 'digest'; LastDigestDate = $date } | ConvertTo-Json -Compress
    $uri = Get-EntityUri -TableUri $TableUri -PartitionKey 'meta' -RowKey 'digest'
    $null = Invoke-WatcherRequest -Method Put -Uri $uri -Headers (Get-TableHeader -Token $Token) -Body $body -Label 'State table write'
}

function Test-DigestDue {
    <#
    .SYNOPSIS
    True from the digest day until that week's digest has gone out, so a failed Monday is made up on Tuesday.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [System.DateTimeOffset]$Now,

        [Parameter(Mandatory)]
        [System.DayOfWeek]$Day,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$LastDigestDate
    )

    if ([string]::IsNullOrWhiteSpace($LastDigestDate)) {
        return $true
    }
    $today = $Now.UtcDateTime.Date
    $daysSince = ([int]$today.DayOfWeek - [int]$Day + 7) % 7
    $last = [datetime]::ParseExact($LastDigestDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    $last -lt $today.AddDays(-$daysSince)
}
