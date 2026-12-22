# Longer stories against the fake Azure (see TestHelpers.ps1): renewals, crowded cards, unusual SAML apps,
# sources that fail, retries and the second route. Most of these reproduce a way the watcher once missed an expiry.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '../src/Modules/ExpiryWatcher/ExpiryWatcher.psd1') -Force
    $script:SavedEndpoint = $env:IDENTITY_ENDPOINT
    $script:SavedHeader = $env:IDENTITY_HEADER
    $env:IDENTITY_ENDPOINT = 'http://localhost:8081/msi/token'
    $env:IDENTITY_HEADER = 'test-header'

    function Invoke-TestDay {
        param([Parameter(Mandatory)]$Fake, [Parameter(Mandatory)][string]$Date, [switch]$Apple)
        Register-WatcherTransport -Invoke $Fake.Invoke -Sleep $Fake.Sleep
        Invoke-ExpiryWatch -Config (New-TestConfig -EnableAppleTokens $Apple.IsPresent) -Now ([System.DateTimeOffset]::Parse("${Date}T01:00:00Z")) -WarningAction SilentlyContinue
    }

    # A run that is expected to be reported as failed. Returns the reason.
    function Invoke-FailingDay {
        param([Parameter(Mandatory)]$Fake, [Parameter(Mandatory)][string]$Date, [switch]$Apple)
        try {
            $null = Invoke-TestDay -Fake $Fake -Date $Date -Apple:$Apple
            ''
        }
        catch {
            $_.Exception.Message
        }
    }

    function Get-AlertPost {
        param([Parameter(Mandatory)]$Fake)
        @($Fake.TeamsPosts | Where-Object { (Get-TeamsCardBody -Post $_)[0].text -match 'need(s)? attention' })
    }
}

AfterAll {
    $env:IDENTITY_ENDPOINT = $script:SavedEndpoint
    $env:IDENTITY_HEADER = $script:SavedHeader
    Remove-Module -Name ExpiryWatcher -Force -ErrorAction SilentlyContinue
}

Describe 'Apple tokens, which keep their ID when they are renewed' {
    It 'warns about a renewed <Kind> again the next year, at every step' -TestCases @(
        @{ Kind = 'push certificate' }
        @{ Kind = 'ADE token' }
        @{ Kind = 'VPP token' }
    ) {
        param($Kind)
        $setExpiry = {
            param($Fake, $Date)
            switch ($Kind) {
                'push certificate' { $Fake.ApplePush = [pscustomobject]@{ expirationDateTime = "${Date}T00:00:00Z"; appleIdentifier = 'mdm@example.test' } }
                'ADE token' { $Fake.AppleAde = @([pscustomobject]@{ id = 'ade1'; tokenName = 'ABM'; tokenExpirationDateTime = "${Date}T00:00:00Z"; appleIdentifier = 'abm@example.test' }) }
                'VPP token' { $Fake.AppleVpp = @([pscustomobject]@{ id = 'vpp1'; organizationName = 'Example'; expirationDateTime = "${Date}T00:00:00Z"; appleId = 'abm@example.test' }) }
            }
        }
        $fake = New-FakeAzure -Empty
        & $setExpiry $fake '2028-01-10'
        $null = Invoke-TestDay -Fake $fake -Date '2027-10-01' -Apple

        $first = foreach ($date in '2027-11-15', '2027-12-15', '2027-12-29', '2028-01-04') { (Invoke-TestDay -Fake $fake -Date $date -Apple).NewAlerts }
        @($first) | Should -Be @(1, 1, 1, 1)

        # Renewed with five days left: same ID, a year longer.
        & $setExpiry $fake '2029-01-10'
        (Invoke-TestDay -Fake $fake -Date '2028-01-06' -Apple).NewAlerts | Should -Be 0

        $second = foreach ($date in '2028-11-15', '2028-12-15', '2028-12-29', '2029-01-04') { (Invoke-TestDay -Fake $fake -Date $date -Apple).NewAlerts }
        @($second) | Should -Be @(1, 1, 1, 1)
    }

    It 'names the Apple ID to renew with, because a push certificate must keep the same one' {
        $fake = New-FakeAzure -Empty
        $fake.ApplePush = [pscustomobject]@{ expirationDateTime = '2028-01-10T00:00:00Z'; appleIdentifier = 'mdm@example.test' }
        $null = Invoke-TestDay -Fake $fake -Date '2027-10-01' -Apple
        $fake.TeamsPosts.Clear()
        $null = Invoke-TestDay -Fake $fake -Date '2027-12-29' -Apple
        Get-TeamsCardText -Post $fake.TeamsPosts | Should -Match 'Apple ID mdm@example\.test'
    }

    It 'forgets the Apple tokens when the option is turned off' {
        $fake = New-FakeAzure -Empty
        $fake.ApplePush = [pscustomobject]@{ expirationDateTime = '2028-01-10T00:00:00Z' }
        $null = Invoke-TestDay -Fake $fake -Date '2027-10-01' -Apple
        $fake.Table.Contains('intune|apple-push') | Should -BeTrue
        $null = Invoke-TestDay -Fake $fake -Date '2027-10-02'
        $fake.Table.Contains('intune|apple-push') | Should -BeFalse
    }
}

Describe 'Cards never hide a credential that needs attention' {
    BeforeEach {
        $script:Crowd = @(1..25 | ForEach-Object { New-TestApp -Name ('App {0:00}' -f $_) -Secret (New-TestSecret -End '2027-07-31' -KeyId ('crowd-{0:00}' -f $_)) })
    }

    It 'names every credential when many come due on one day' {
        $fake = New-FakeAzure -Empty
        $fake.Applications1.value += $script:Crowd
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-24'
        $fake.TeamsPosts.Clear()

        (Invoke-TestDay -Fake $fake -Date '2027-07-01').NewAlerts | Should -Be 25

        $text = Get-TeamsCardText -Post $fake.TeamsPosts
        $missing = @(1..25 | Where-Object { $text -notmatch ('App {0:00}' -f $_) })
        $missing | Should -HaveCount 0
        $text | Should -Match '25 credentials need attention \(1 of 3\)'
    }

    It 'sends only what is still missing when Teams stops working halfway' {
        $fake = New-FakeAzure -Empty
        $fake.Applications1.value += $script:Crowd
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-24'
        $fake.TeamsPosts.Clear()

        $fake.Failing['teams'] = 500
        $fake.FailAfter['teams'] = 1
        Invoke-FailingDay -Fake $fake -Date '2027-07-01' | Should -Match 'Teams webhook failed'
        $fake.TeamsPosts | Should -HaveCount 1
        @($fake.Table.Values | Where-Object { $_.LastNotifiedTier -eq 'Days30' }) | Should -HaveCount 10

        $fake.Failing.Clear()
        (Invoke-TestDay -Fake $fake -Date '2027-07-02').NewAlerts | Should -Be 15
        $text = Get-TeamsCardText -Post (Get-AlertPost -Fake $fake)
        $wrong = @(1..25 | Where-Object { ([regex]::Matches($text, ('App {0:00}' -f $_))).Count -ne 1 })
        $wrong | Should -HaveCount 0
    }

    It 'puts an urgent secret in the first summary, however many old ones there are' {
        $fake = New-FakeAzure -Empty
        $fake.Applications1.value += @(1..20 | ForEach-Object { New-TestApp -Name "Old app $_" -Secret (New-TestSecret -End '2023-01-01') })
        $fake.Applications1.value += New-TestApp -Name 'Payments API' -Secret (New-TestSecret -End '2027-06-27')

        $null = Invoke-TestDay -Fake $fake -Date '2027-06-22'

        $text = Get-TeamsCardText -Post $fake.TeamsPosts
        $text | Should -Match 'Payments API'
        $text | Should -Match '1 needs attention'
        $text | Should -Match '20 expired more than 30 days ago'
        $text | Should -Not -Match 'Old app'
    }

    It 'lists everything due in the weekly digest, on more than one card when it has to' {
        $fake = New-FakeAzure -Empty
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-24'
        $fake.Applications1.value += @(1..40 | ForEach-Object { New-TestApp -Name ('Due {0:00}' -f $_) -Secret (New-TestSecret -End '2027-07-20') })
        $fake.Applications1.value += New-TestApp -Name 'Just expired' -Secret (New-TestSecret -End '2027-06-20')
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-25'
        $fake.TeamsPosts.Clear()

        (Invoke-TestDay -Fake $fake -Date '2027-06-28').DigestSent | Should -BeTrue

        $text = Get-TeamsCardText -Post $fake.TeamsPosts
        $missing = @(1..40 | Where-Object { $text -notmatch ('Due {0:00}' -f $_) })
        $missing | Should -HaveCount 0
        $text | Should -Match 'Just expired'
        $text | Should -Match 'Weekly credential digest, 2027-06-28 \(2 of 2\)'
    }

    It 'stays under the 28 KB a Teams webhook accepts, even with the longest names' {
        $fake = New-FakeAzure -Empty
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-24'
        $long = [string]::new([char]0x4E2D, 300)
        $fake.Applications1.value += @(1..60 | ForEach-Object { New-TestApp -Name $long -Secret (New-TestSecret -End '2027-07-20' -Name $long) })
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-28'

        $sizes = @($fake.Requests | Where-Object { $_.Uri -like 'https://teams.example.test/*' } | ForEach-Object { [System.Text.Encoding]::UTF8.GetByteCount($_.Body) })
        @($sizes | Where-Object { $_ -gt 28000 }) | Should -HaveCount 0
    }
}

Describe 'SAML certificates, however they were stored' {
    BeforeAll {
        $script:Thumbprint = 'A1B2C3D4E5F60718293A4B5C6D7E8F9001122334'
        $bytes = [byte[]] -split ($script:Thumbprint -replace '..', '0x$& ')
        $script:Base64Thumbprint = [System.Convert]::ToBase64String($bytes)
        $script:Sha256 = [System.Convert]::ToBase64String([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::ASCII.GetBytes($script:Thumbprint)))
    }

    It 'gives 60 days of warning for a certificate <Case>' -TestCases @(
        @{ Case = 'made in the admin center'; Id = 'base64'; Mode = 'saml' }
        @{ Case = 'uploaded through Graph with the thumbprint as text'; Id = 'hex'; Mode = 'saml' }
        @{ Case = 'uploaded through Graph with a SHA-256 identifier'; Id = 'sha256'; Mode = 'saml' }
        @{ Case = 'on an older app with no sign-on mode'; Id = 'base64'; Mode = '' }
    ) {
        param($Case, $Id, $Mode)
        $null = $Case
        $identifier = switch ($Id) { 'base64' { $script:Base64Thumbprint } 'hex' { $script:Thumbprint } 'sha256' { $script:Sha256 } }
        $fake = New-FakeAzure -Empty
        $fake.ServicePrincipals.value = @(New-TestSamlApp -Name 'Expense portal' -End '2027-08-01' -Identifier $identifier -ActiveThumbprint $script:Thumbprint -Mode $Mode)
        $null = Invoke-TestDay -Fake $fake -Date '2027-05-01'
        $fake.TeamsPosts.Clear()

        # Exactly one alert: not one for the certificate and another for the password that protects it.
        (Invoke-TestDay -Fake $fake -Date '2027-06-03').NewAlerts | Should -Be 1
        $text = Get-TeamsCardText -Post (Get-AlertPost -Fake $fake)
        $text | Should -Match 'SAML signing certificate'
        $text | Should -Match 'Early warning'
    }

    It 'still reports a client secret that sits on a SAML app' {
        $fake = New-FakeAzure -Empty
        $extra = New-TestSecret -End '2027-06-20' -Name 'api access'
        $fake.ServicePrincipals.value = @(New-TestSamlApp -Name 'Expense portal' -End '2030-01-01' -Identifier $script:Base64Thumbprint -ActiveThumbprint $script:Thumbprint -ExtraSecret $extra)
        $null = Invoke-TestDay -Fake $fake -Date '2027-05-01'
        $fake.TeamsPosts.Clear()
        (Invoke-TestDay -Fake $fake -Date '2027-06-01').NewAlerts | Should -Be 1
        Get-TeamsCardText -Post (Get-AlertPost -Fake $fake) | Should -Match 'Enterprise app secret "api access"'
    }

    It 'warns about a waiting certificate once it becomes the active one' {
        $fake = New-FakeAzure -Empty
        $app = New-TestSamlApp -Name 'Expense portal' -End '2027-06-20' -Identifier $script:Base64Thumbprint -ActiveThumbprint ('0F' * 20)
        $current = New-TestSamlApp -Name 'x' -End '2030-01-01' -Identifier ([System.Convert]::ToBase64String([byte[]](@(0x0F) * 20)))
        $app.keyCredentials += $current.keyCredentials
        $fake.ServicePrincipals.value = @($app)
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-01'
        (Invoke-TestDay -Fake $fake -Date '2027-06-02').NewAlerts | Should -Be 0

        $app.preferredTokenSigningKeyThumbprint = $script:Thumbprint
        (Invoke-TestDay -Fake $fake -Date '2027-06-03').NewAlerts | Should -Be 1
    }

    It 'skips the P2P Server app, whose certificates Microsoft renews' {
        $fake = New-FakeAzure -Empty
        $fake.ServicePrincipals.value = @(New-TestSamlApp -Name 'P2P Server' -End '2027-06-20' -Identifier $script:Base64Thumbprint -Mode '' -ServicePrincipalName @('urn:p2p_cert'))
        (Invoke-TestDay -Fake $fake -Date '2027-06-01').Checked | Should -Be 1
    }
}

Describe 'The first run' {
    It 'waits for the Teams URL instead of recording a summary nobody saw' {
        $fake = New-FakeAzure -Empty
        $fake.Applications1.value += New-TestApp -Name 'Payments API' -Secret (New-TestSecret -End '2027-06-27')
        $fake.Secrets['teams-webhook-url'] = $null

        Invoke-FailingDay -Fake $fake -Date '2027-06-22' | Should -Match 'teams-webhook-url'
        $fake.Table.Count | Should -Be 0
        $fake.Heartbeats[-1].Signal | Should -Be 'fail'

        $fake.Secrets['teams-webhook-url'] = Get-TestTeamsUrl
        (Invoke-TestDay -Fake $fake -Date '2027-06-23').Baseline | Should -BeTrue
        Get-TeamsCardText -Post $fake.TeamsPosts | Should -Match 'Payments API'
    }

    It 'starts over when it was cut off halfway through writing' {
        $fake = New-FakeAzure -Empty
        $fake.Applications1.value += @(1..6 | ForEach-Object { New-TestApp -Name "Old app $_" -Secret (New-TestSecret -End '2023-01-01') })
        $fake.Failing['tableWrite'] = 400
        $fake.FailAfter['tableWrite'] = 3
        Invoke-FailingDay -Fake $fake -Date '2027-06-22' | Should -Match 'State table write failed'
        $fake.TeamsPosts | Should -HaveCount 1

        $fake.Failing.Clear()
        $result = Invoke-TestDay -Fake $fake -Date '2027-06-23'
        $result.Baseline | Should -BeTrue
        $result.NewAlerts | Should -Be 0
    }

    It 'records nothing while part of the tenant cannot be read' {
        $fake = New-FakeAzure -Empty
        $fake.Failing['servicePrincipals'] = 403
        Invoke-FailingDay -Fake $fake -Date '2027-06-22' | Should -Match 'enterprise apps'
        $fake.Table.Count | Should -Be 0
        $fake.TeamsPosts | Should -HaveCount 0
    }
}

Describe 'When one source cannot be read' {
    BeforeEach {
        $script:Fake = New-FakeAzure -Empty
        $script:Fake.ApplePush = [pscustomobject]@{ expirationDateTime = '2028-01-10T00:00:00Z' }
        $script:Fake.AppleAde = @([pscustomobject]@{ id = 'ade1'; tokenName = 'ABM'; tokenExpirationDateTime = '2028-03-01T00:00:00Z' })
        $script:Fake.Applications1.value += New-TestApp -Name 'Payments API' -Secret (New-TestSecret -End '2027-07-10')
        $null = Invoke-TestDay -Fake $script:Fake -Date '2027-06-01' -Apple
        $script:Fake.TeamsPosts.Clear()
        $script:Fake.Heartbeats.Clear()
        $script:Fake.Failing['ade'] = 400
    }

    It 'still sends the alerts it can, once, and reports the run as failed' {
        Invoke-FailingDay -Fake $script:Fake -Date '2027-06-15' -Apple | Should -Match 'Apple ADE tokens.*HTTP 400'
        $alerts = Get-AlertPost -Fake $script:Fake
        $alerts | Should -HaveCount 1
        Get-TeamsCardText -Post $alerts | Should -Match 'Payments API'
        @($script:Fake.Heartbeats.Signal) | Should -Be @('start', 'fail')
        $script:Fake.Heartbeats[1].Message | Should -Not -Match 'https://|Payments'
    }

    It 'keeps what it knew about the source it could not read' {
        $null = Invoke-FailingDay -Fake $script:Fake -Date '2027-06-15' -Apple
        $script:Fake.Table.Contains('intune|ade-ade1') | Should -BeTrue
    }

    It 'gives the source a day to come back, then sends the digest and says what is missing' {
        $isDigest = { (Get-TeamsCardBody -Post $_)[0].text -match 'Weekly credential digest' }
        $null = Invoke-FailingDay -Fake $script:Fake -Date '2027-06-07' -Apple
        @($script:Fake.TeamsPosts | Where-Object $isDigest) | Should -HaveCount 0

        $null = Invoke-FailingDay -Fake $script:Fake -Date '2027-06-08' -Apple
        $null = Invoke-FailingDay -Fake $script:Fake -Date '2027-06-09' -Apple
        $digests = @($script:Fake.TeamsPosts | Where-Object $isDigest)
        $digests | Should -HaveCount 1
        Get-TeamsCardText -Post $digests | Should -Match 'Not checked this time: Apple ADE tokens'
    }
}

Describe 'Retries' {
    It 'tries again in the same run, and only then counts it as a success' {
        $fake = New-FakeAzure -Empty
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-01'
        $fake.Heartbeats.Clear()
        $fake.Failing['applications'] = 400
        $fake.FailTimes['applications'] = 1

        (Invoke-TestDay -Fake $fake -Date '2027-06-02').Checked | Should -Be 1
        @($fake.Heartbeats.Signal) | Should -Be @('start', 'success')
        @($fake.Sleeps) | Should -Be @(300)
    }

    It 'gives up after three attempts and says why' {
        $fake = New-FakeAzure -Empty
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-01'
        $fake.Heartbeats.Clear()
        $fake.Failing['applications'] = 403
        Invoke-FailingDay -Fake $fake -Date '2027-06-02' | Should -Match 'app registrations.*HTTP 403'
        @($fake.Heartbeats.Signal) | Should -Be @('start', 'fail')
        @($fake.Sleeps) | Should -Be @(300, 300)
    }

    It 'does not post the same card three times when it cannot be marked as sent' {
        $fake = New-FakeAzure -Empty
        $fake.Applications1.value += New-TestApp -Name 'Payments API' -Secret (New-TestSecret -End '2027-07-10')
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-08'
        $fake.TeamsPosts.Clear()
        $fake.Failing['tableWrite'] = 403
        Invoke-FailingDay -Fake $fake -Date '2027-06-11' | Should -Match "couldn't be saved.*HTTP 403"
        $fake.TeamsPosts | Should -HaveCount 1
        $fake.Heartbeats[-1].Signal | Should -Be 'fail'
    }

    It 'sends the weekly digest a day late when the Monday run failed' {
        $fake = New-FakeAzure -Empty
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-23'
        $fake.Failing['applications'] = 503
        $null = Invoke-FailingDay -Fake $fake -Date '2027-06-28'
        $fake.Failing.Clear()

        (Invoke-TestDay -Fake $fake -Date '2027-06-29').DigestSent | Should -BeTrue
        (Invoke-TestDay -Fake $fake -Date '2027-06-30').DigestSent | Should -BeFalse
        (Invoke-TestDay -Fake $fake -Date '2027-07-05').DigestSent | Should -BeTrue
    }

    It 'does not send a digest the day after a midweek first run' {
        $fake = New-FakeAzure -Empty
        $null = Invoke-TestDay -Fake $fake -Date '2027-06-23'
        (Invoke-TestDay -Fake $fake -Date '2027-06-24').DigestSent | Should -BeFalse
    }
}

Describe 'The second route for the last seven days' {
    BeforeEach {
        $script:Fake = New-FakeAzure -Empty
        $script:Fake.Secrets['urgent-url'] = Get-TestUrgentUrl
        $script:Fake.Applications1.value += New-TestApp -Name 'Payments API' -Secret (New-TestSecret -End '2027-06-27')
        $null = Invoke-TestDay -Fake $script:Fake -Date '2027-06-10'
    }

    It 'stays green until something has seven days left, then turns red without naming it' {
        @($script:Fake.UrgentPings.Signal) | Should -Be @('success')
        $null = Invoke-TestDay -Fake $script:Fake -Date '2027-06-21'
        $script:Fake.UrgentPings[-1].Signal | Should -Be 'fail'
        $script:Fake.UrgentPings[-1].Message | Should -Match '^1 credential '
        $script:Fake.UrgentPings[-1].Message | Should -Not -Match 'Payments'
    }

    It 'goes out even when Teams is down' {
        $script:Fake.Failing['teams'] = 500
        $null = Invoke-FailingDay -Fake $script:Fake -Date '2027-06-21'
        $script:Fake.UrgentPings[-1].Signal | Should -Be 'fail'
    }

    It 'clears a week after the expiry, so an abandoned secret does not keep it red' {
        $null = Invoke-TestDay -Fake $script:Fake -Date '2027-07-02'
        $script:Fake.UrgentPings[-1].Signal | Should -Be 'fail'
        $null = Invoke-TestDay -Fake $script:Fake -Date '2027-07-05'
        $script:Fake.UrgentPings[-1].Signal | Should -Be 'success'
    }

    It 'never reports all clear when part of the tenant was not read' {
        $before = $script:Fake.UrgentPings.Count
        $script:Fake.Failing['servicePrincipals'] = 403
        $null = Invoke-FailingDay -Fake $script:Fake -Date '2027-06-11'
        $script:Fake.UrgentPings.Count | Should -Be $before
    }

    It 'is optional' {
        $script:Fake.Secrets.Remove('urgent-url')
        $before = $script:Fake.UrgentPings.Count
        (Invoke-TestDay -Fake $script:Fake -Date '2027-06-21').NewAlerts | Should -Be 1
        $script:Fake.UrgentPings.Count | Should -Be $before
    }
}
