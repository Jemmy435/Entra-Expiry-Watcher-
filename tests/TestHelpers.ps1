# Shared test doubles: a fake Azure that answers the watcher's HTTP calls from fixtures and keeps
# the state table in memory, so whole runs can be tested over several "days" with no tenant.

function Get-TestFixture {
    param([Parameter(Mandatory)][string]$Name)
    Get-Content -Path (Join-Path -Path $PSScriptRoot -ChildPath "fixtures/$Name") -Raw | ConvertFrom-Json
}

function Get-TestTenantId { '99999999-9999-4999-8999-999999999999' }
function Get-TestTeamsUrl { 'https://teams.example.test/workflows/abc/triggers/manual/paths/invoke?sig=SECRET-SIG' }
function Get-TestHeartbeatUrl { 'https://hc.example.test/ping/0f0f0f0f-check' }
function Get-TestUrgentUrl { 'https://hc.example.test/ping/1a1a1a1a-urgent' }

function New-TestConfig {
    param([switch]$DryRun, [bool]$EnableAppleTokens = $false)
    [pscustomobject]@{
        IdentityClientId    = '00000000-0000-4000-8000-0000000000c1'
        TenantId            = Get-TestTenantId
        StateTableUri       = 'https://stfake.table.core.windows.net/credstate'
        KeyVaultName        = 'kv-fake'
        TeamsSecretName     = 'teams-webhook-url'
        HeartbeatSecretName = 'heartbeat-url'
        UrgentSecretName    = 'urgent-url'
        LongLeadDays        = 60
        EnableAppleTokens   = $EnableAppleTokens
        DigestDay           = [System.DayOfWeek]::Monday
        DryRun              = [bool]$DryRun
    }
}

function New-FakeAzure {
    <#
    .PARAMETER Empty
    Start with an empty tenant (one app whose secret lasts for years) instead of the fixtures.
    #>
    param([switch]$Empty)

    $fake = [pscustomobject]@{
        Applications1     = Get-TestFixture -Name 'applications-page1.json'
        Applications2     = Get-TestFixture -Name 'applications-page2.json'
        ServicePrincipals = Get-TestFixture -Name 'servicePrincipals.json'
        ApplePush         = $null
        AppleAde          = @()
        AppleVpp          = @()
        Secrets           = @{ 'teams-webhook-url' = (Get-TestTeamsUrl); 'heartbeat-url' = (Get-TestHeartbeatUrl) }
        Table             = [ordered]@{}
        Requests          = [System.Collections.Generic.List[object]]::new()
        TeamsPosts        = [System.Collections.Generic.List[object]]::new()
        Heartbeats        = [System.Collections.Generic.List[object]]::new()
        UrgentPings       = [System.Collections.Generic.List[object]]::new()
        Sleeps            = [System.Collections.Generic.List[int]]::new()
        # Name -> HTTP status to answer with: applications, applications2, servicePrincipals, push, ade, vpp, teams, tableWrite.
        Failing           = @{}
        # Name -> how many more calls succeed before that name starts failing.
        FailAfter         = @{}
        # Name -> how many calls fail before it works again. Without an entry it keeps failing.
        FailTimes         = @{}
        DroppedAppIds     = [System.Collections.Generic.List[string]]::new()
    }
    if ($Empty) {
        $fake.Applications1 = [pscustomobject]@{ value = @(New-TestApp -Name 'Long-lived app' -Secret (New-TestSecret -End '2040-01-01')) }
        $fake.ServicePrincipals = [pscustomobject]@{ value = @() }
    }

    $fake | Add-Member -MemberType ScriptMethod -Name Respond -Value {
        param([int]$Status, $Body = $null)
        [pscustomobject]@{ StatusCode = $Status; Headers = @{}; Body = $Body }
    }

    # Returns the failure to send for this name, or $null when the call should work.
    $fake | Add-Member -MemberType ScriptMethod -Name Fault -Value {
        param([string]$Name)
        if (-not $this.Failing.ContainsKey($Name)) { return $null }
        if ($this.FailAfter.ContainsKey($Name) -and $this.FailAfter[$Name] -gt 0) {
            $this.FailAfter[$Name]--
            return $null
        }
        if ($this.FailTimes.ContainsKey($Name)) {
            if ($this.FailTimes[$Name] -le 0) { return $null }
            $this.FailTimes[$Name]--
        }
        $this.Respond($this.Failing[$Name], [pscustomobject]@{ error = [pscustomobject]@{ code = 'TestFailure' } })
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
            $page2 = $uri -like '*skiptoken=page2*'
            $fault = $fake.Fault($(if ($page2) { 'applications2' } else { 'applications' }))
            if ($fault) { return $fault }
            if ($page2) {
                $page = $fake.Applications2 | ConvertTo-Json -Depth 10 | ConvertFrom-Json
                $page.value = @($page.value | Where-Object { $fake.DroppedAppIds -notcontains $_.id })
                return $fake.Respond(200, $page)
            }
            return $fake.Respond(200, $fake.Applications1)
        }

        if ($uri -like 'https://graph.microsoft.com/v1.0/servicePrincipals*') {
            $fault = $fake.Fault('servicePrincipals')
            if ($fault) { return $fault }
            return $fake.Respond(200, $fake.ServicePrincipals)
        }

        if ($uri -like 'https://graph.microsoft.com/v1.0/deviceManagement/applePushNotificationCertificate*') {
            $fault = $fake.Fault('push')
            if ($fault) { return $fault }
            if (-not $fake.ApplePush) { return $fake.Respond(404) }
            return $fake.Respond(200, $fake.ApplePush)
        }

        if ($uri -like 'https://graph.microsoft.com/beta/deviceManagement/depOnboardingSettings*') {
            $fault = $fake.Fault('ade')
            if ($fault) { return $fault }
            return $fake.Respond(200, [pscustomobject]@{ value = @($fake.AppleAde) })
        }

        if ($uri -like 'https://graph.microsoft.com/v1.0/deviceAppManagement/vppTokens*') {
            $fault = $fake.Fault('vpp')
            if ($fault) { return $fault }
            return $fake.Respond(200, [pscustomobject]@{ value = @($fake.AppleVpp) })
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
            $fault = $fake.Fault('tableWrite')
            if ($fault) { return $fault }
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
            $fault = $fake.Fault('teams')
            if ($fault) { return $fault }
            $fake.TeamsPosts.Add(($Request.Body | ConvertFrom-Json))
            return $fake.Respond(202)
        }

        if ($uri.StartsWith('https://hc.example.test/ping/')) {
            $signal = if ($uri.EndsWith('/start')) { 'start' } elseif ($uri.EndsWith('/fail')) { 'fail' } else { 'success' }
            $ping = [pscustomobject]@{ Signal = $signal; Message = [string]$Request.Body }
            if ($uri -like '*urgent*') { $fake.UrgentPings.Add($ping) } else { $fake.Heartbeats.Add($ping) }
            return $fake.Respond(200)
        }

        $fake.Respond(404, [pscustomobject]@{ error = [pscustomobject]@{ code = 'UnexpectedRequest' } })
    }.GetNewClosure()

    $sleep = { param([int]$Seconds) $fake.Sleeps.Add($Seconds) }.GetNewClosure()

    $fake | Add-Member -MemberType NoteProperty -Name Invoke -Value $invoke
    $fake | Add-Member -MemberType NoteProperty -Name Sleep -Value $sleep
    $fake
}

# ---- Building a small tenant by hand -----------------------------------------------------------

function New-TestSecret {
    param([Parameter(Mandatory)][string]$End, [string]$KeyId = [guid]::NewGuid().ToString(), [string]$Name = 'secret')
    [pscustomobject]@{ keyId = $KeyId; displayName = $Name; startDateTime = '2020-01-01T00:00:00Z'; endDateTime = "${End}T00:00:00Z" }
}

function New-TestApp {
    param([Parameter(Mandatory)][string]$Name, [object[]]$Secret = @(), [string]$Id = [guid]::NewGuid().ToString())
    [pscustomobject]@{ id = $Id; appId = $Id; displayName = $Name; passwordCredentials = @($Secret); keyCredentials = @() }
}

function New-TestSamlApp {
    <#
    .SYNOPSIS
    An enterprise app holding one SAML certificate the way Entra stores it: a private Sign key, the password that
    protects it (same key ID), and the public Verify key.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$End,
        [Parameter(Mandatory)][string]$Identifier,
        [string]$ActiveThumbprint,
        [string]$Mode = 'saml',
        [object[]]$ExtraSecret = @(),
        [string[]]$ServicePrincipalName = @()
    )
    $id = [guid]::NewGuid().ToString()
    $signId = [guid]::NewGuid().ToString()
    $shared = @{ displayName = 'CN=Single sign-on'; customKeyIdentifier = $Identifier; startDateTime = '2024-01-01T00:00:00Z'; endDateTime = "${End}T00:00:00Z" }
    [pscustomobject]@{
        id                                 = $id
        appId                              = $id
        displayName                        = $Name
        appOwnerOrganizationId             = Get-TestTenantId
        servicePrincipalType               = 'Application'
        servicePrincipalNames              = $ServicePrincipalName
        preferredSingleSignOnMode          = if ($Mode) { $Mode } else { $null }
        preferredTokenSigningKeyThumbprint = if ($ActiveThumbprint) { $ActiveThumbprint } else { $null }
        passwordCredentials                = @([pscustomobject]@{ keyId = $signId; displayName = 'CN=Single sign-on'; startDateTime = '2024-01-01T00:00:00Z'; endDateTime = "${End}T00:00:00Z" }) + $ExtraSecret
        keyCredentials                     = @(
            [pscustomobject](@{ keyId = $signId; type = 'X509CertAndPassword'; usage = 'Sign' } + $shared)
            [pscustomobject](@{ keyId = [guid]::NewGuid().ToString(); type = 'AsymmetricX509Cert'; usage = 'Verify' } + $shared)
        )
    }
}

# ---- Reading what was posted -------------------------------------------------------------------

function Get-TeamsCardBody {
    param([Parameter(Mandatory)]$Post)
    @($Post.attachments[0].content.body)
}

function Get-TeamsCardText {
    <#
    .SYNOPSIS
    Everything a reader sees on a set of cards, as one string.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Post)
    $lines = foreach ($card in $Post) {
        foreach ($block in (Get-TeamsCardBody -Post $card)) {
            $block.text
            $block.facts | ForEach-Object { '{0} {1}' -f $_.title, $_.value }
            foreach ($item in @($block.items)) {
                $item.text
                $item.facts | ForEach-Object { '{0} {1}' -f $_.title, $_.value }
            }
        }
    }
    @($lines) -join "`n"
}
