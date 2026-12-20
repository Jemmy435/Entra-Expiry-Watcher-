# Shared test doubles: a fake Azure that answers the watcher's HTTP calls from fixtures and keeps
# the state table in memory, so whole runs can be tested over several "days" with no tenant.

function Get-TestFixture {
    param([Parameter(Mandatory)][string]$Name)
    Get-Content -Path (Join-Path -Path $PSScriptRoot -ChildPath "fixtures/$Name") -Raw | ConvertFrom-Json
}

function Get-TestTenantId { '99999999-9999-4999-8999-999999999999' }
function Get-TestTeamsUrl { 'https://teams.example.test/workflows/abc/triggers/manual/paths/invoke?sig=SECRET-SIG' }
function Get-TestHeartbeatUrl { 'https://hc.example.test/ping/0f0f0f0f-check' }

function New-TestConfig {
    param([switch]$DryRun, [bool]$EnableAppleTokens = $false)
    [pscustomobject]@{
        IdentityClientId    = '00000000-0000-4000-8000-0000000000c1'
        TenantId            = Get-TestTenantId
        StateTableUri       = 'https://stfake.table.core.windows.net/credstate'
        KeyVaultName        = 'kv-fake'
        TeamsSecretName     = 'teams-webhook-url'
        HeartbeatSecretName = 'heartbeat-url'
        LongLeadDays        = 60
        EnableAppleTokens   = $EnableAppleTokens
        DigestDay           = [System.DayOfWeek]::Monday
        DryRun              = [bool]$DryRun
    }
}

function New-FakeAzure {
    $fake = [pscustomobject]@{
        Applications1     = Get-TestFixture -Name 'applications-page1.json'
        Applications2     = Get-TestFixture -Name 'applications-page2.json'
        ServicePrincipals = Get-TestFixture -Name 'servicePrincipals.json'
        Secrets           = @{ 'teams-webhook-url' = (Get-TestTeamsUrl); 'heartbeat-url' = (Get-TestHeartbeatUrl) }
        Table             = [ordered]@{}
        Requests          = [System.Collections.Generic.List[object]]::new()
        TeamsPosts        = [System.Collections.Generic.List[object]]::new()
        Heartbeats        = [System.Collections.Generic.List[object]]::new()
        FailTeams         = $false
        FailGraphPage2    = $false
        DroppedAppIds     = [System.Collections.Generic.List[string]]::new()
    }

    $fake | Add-Member -MemberType ScriptMethod -Name Respond -Value {
        param([int]$Status, $Body = $null)
        [pscustomobject]@{ StatusCode = $Status; Headers = @{}; Body = $Body }
    }

    $invoke = {
        param([hashtable]$Request)
        $fake.Requests.Add($Request)
        $uri = [string]$Request.Uri

        if ($uri.StartsWith($env:IDENTITY_ENDPOINT)) {
            $resource = [uri]::UnescapeDataString(($uri -split 'resource=')[1].Split('&')[0])
            return $fake.Respond(200, [pscustomobject]@{ access_token = "token-for-$resource"; expires_on = [string]([System.DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()) })
        }

        if ($uri -match '\.vault\.azure\.net/secrets/([^?]+)') {
            $name = [uri]::UnescapeDataString($Matches[1])
            if ($fake.Secrets.ContainsKey($name) -and $fake.Secrets[$name]) {
                return $fake.Respond(200, [pscustomobject]@{ value = $fake.Secrets[$name] })
            }
            return $fake.Respond(404, [pscustomobject]@{ error = [pscustomobject]@{ code = 'SecretNotFound' } })
        }

        if ($uri -like 'https://graph.microsoft.com/v1.0/applications*') {
            if ($uri -like '*skiptoken=page2*') {
                if ($fake.FailGraphPage2) {
                    return $fake.Respond(503, [pscustomobject]@{ error = [pscustomobject]@{ code = 'serviceNotAvailable' } })
                }
                $page = $fake.Applications2 | ConvertTo-Json -Depth 10 | ConvertFrom-Json
                $page.value = @($page.value | Where-Object { $fake.DroppedAppIds -notcontains $_.id })
                return $fake.Respond(200, $page)
            }
            return $fake.Respond(200, $fake.Applications1)
        }

        if ($uri -like 'https://graph.microsoft.com/v1.0/servicePrincipals*') {
            return $fake.Respond(200, $fake.ServicePrincipals)
        }

        if ($uri -like 'https://stfake.table.core.windows.net/credstate*') {
            if ($Request.Method -eq 'Get') {
                # Round-trip through JSON so stored dates come back the way the real service returns them.
                $rows = @($fake.Table.Values | ForEach-Object { $_ | ConvertTo-Json -Depth 5 | ConvertFrom-Json })
                return $fake.Respond(200, [pscustomobject]@{ value = $rows })
            }
            if ($uri -notmatch "PartitionKey='([^']*)',RowKey='([^']*)'") {
                return $fake.Respond(400)
            }
            $key = '{0}|{1}' -f [uri]::UnescapeDataString($Matches[1]), [uri]::UnescapeDataString($Matches[2])
            if ($Request.Method -eq 'Put') {
                $fake.Table[$key] = $Request.Body | ConvertFrom-Json
                return $fake.Respond(204)
            }
            if ($Request.Method -eq 'Delete') {
                if (-not $fake.Table.Contains($key)) { return $fake.Respond(404) }
                $fake.Table.Remove($key)
                return $fake.Respond(204)
            }
        }

        if ($uri.StartsWith('https://teams.example.test/')) {
            if ($fake.FailTeams) {
                return $fake.Respond(500)
            }
            $fake.TeamsPosts.Add(($Request.Body | ConvertFrom-Json))
            return $fake.Respond(202)
        }

        if ($uri.StartsWith('https://hc.example.test/ping/')) {
            $signal = if ($uri.EndsWith('/start')) { 'start' } elseif ($uri.EndsWith('/fail')) { 'fail' } else { 'success' }
            $fake.Heartbeats.Add([pscustomobject]@{ Signal = $signal; Message = [string]$Request.Body })
            return $fake.Respond(200)
        }

        $fake.Respond(404, [pscustomobject]@{ error = [pscustomobject]@{ code = 'UnexpectedRequest' } })
    }.GetNewClosure()

    $fake | Add-Member -MemberType NoteProperty -Name Invoke -Value $invoke
    $fake
}

function Get-TeamsCardBody {
    param([Parameter(Mandatory)]$Post)
    @($Post.attachments[0].content.body)
}
