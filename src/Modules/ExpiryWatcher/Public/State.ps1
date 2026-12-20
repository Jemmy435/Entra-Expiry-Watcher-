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
    - First run (empty table): record everything as the baseline and alert on nothing, so a tenant with
      years of old secrets doesn't flood the channel.
    - Later runs: alert when a credential's tier is worse than the tier it last alerted on.
      Tiers only get worse over time, so each credential alerts at most once per tier.
    - Credentials no longer in the tenant are removed from the table.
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
        [System.DateTimeOffset]$Now
    )

    $isBaseline = $State.Count -eq 0
    $nowText = $Now.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
    $compared = @('Kind', 'DisplayName', 'CredentialName', 'Thumbprint', 'EndDateTime', 'Tier', 'LastNotifiedTier', 'HasReplacement', 'IsActive')
    $writes = [System.Collections.Generic.List[object]]::new()
    $alerts = [System.Collections.Generic.List[object]]::new()
    $seen = @{}

    foreach ($item in $Finding) {
        $key = '{0}|{1}' -f $item.SourceId, $item.KeyId
        $seen[$key] = $true
        $previous = $State[$key]

        $previousNotified = if ($previous) { [string]$previous.LastNotifiedTier } else { 'Ok' }
        if (-not $previousNotified) { $previousNotified = 'Ok' }

        $alert = (-not $isBaseline) -and $item.Notify -and ((Get-TierRank -Tier $item.Tier) -gt (Get-TierRank -Tier $previousNotified))
        $notified = if ($isBaseline -or $alert) { [string]$item.Tier } else { $previousNotified }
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

        $writes.Add([pscustomobject]@{ Entity = $entity; PreviousNotifiedTier = $previousNotified; Alert = $alert; Changed = $changed })
        if ($alert) {
            $alerts.Add([pscustomobject]@{ Finding = $item; From = $previousNotified })
        }
    }

    $removed = foreach ($key in $State.Keys) {
        if (-not $seen.ContainsKey($key)) { $State[$key] }
    }

    [pscustomobject]@{
        IsBaseline = $isBaseline
        Writes     = $writes.ToArray()
        Alerts     = $alerts.ToArray()
        Removed    = @($removed)
    }
}

function Save-WatcherState {
    <#
    .SYNOPSIS
    Writes the plan from Compare-WatcherState to the table.

    .PARAMETER AlertsDelivered
    Leave this off when the Teams post did not happen (no webhook yet, or a dry run). The alerted tier is
    then not recorded, so the alert goes out on the next run instead of being lost.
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

        [switch]$AlertsDelivered
    )

    $written = 0
    foreach ($write in $Plan.Writes) {
        $entity = $write.Entity
        if ($write.Alert -and -not $AlertsDelivered) {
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

function Test-DigestDue {
    <#
    .SYNOPSIS
    True on the digest day, once per day.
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

    $Now.UtcDateTime.DayOfWeek -eq $Day -and $LastDigestDate -ne $Now.UtcDateTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
}
