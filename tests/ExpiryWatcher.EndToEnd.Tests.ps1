# Whole runs against a fake Azure (see TestHelpers.ps1): Graph pages, Key Vault, the state table,
# Teams and the heartbeat. Day 0 is Monday 2027-03-01.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '../src/Modules/ExpiryWatcher/ExpiryWatcher.psd1') -Force
    $script:SavedEndpoint = $env:IDENTITY_ENDPOINT
    $script:SavedHeader = $env:IDENTITY_HEADER
    $env:IDENTITY_ENDPOINT = 'http://localhost:8081/msi/token'
    $env:IDENTITY_HEADER = 'test-header'
    $script:Day0 = [System.DateTimeOffset]::Parse('2027-03-01T01:00:00Z')

    function Invoke-TestRun {
        param([Parameter(Mandatory)]$Fake, [Parameter(Mandatory)][System.DateTimeOffset]$Now, [switch]$DryRun)
        Register-WatcherTransport -Invoke $Fake.Invoke -Sleep $Fake.Sleep
        Invoke-ExpiryWatch -Config (New-TestConfig -DryRun:$DryRun) -Now $Now -WarningAction SilentlyContinue
    }
}

AfterAll {
    $env:IDENTITY_ENDPOINT = $script:SavedEndpoint
    $env:IDENTITY_HEADER = $script:SavedHeader
    Remove-Module -Name ExpiryWatcher -Force -ErrorAction SilentlyContinue
}

Describe 'First run' {
    BeforeAll {
        $script:Fake = New-FakeAzure
        $script:Result = Invoke-TestRun -Fake $script:Fake -Now $script:Day0
    }

    It 'records every credential as a baseline without alerting on each one' {
        $script:Result.Baseline | Should -BeTrue
        $script:Result.Checked | Should -Be 8
        $script:Result.NewAlerts | Should -Be 0
        @($script:Fake.Table.Values | Where-Object { $_.PartitionKey -ne 'meta' }) | Should -HaveCount 8
    }

    It 'remembers when the summary went out, which also marks the baseline as complete' {
        $script:Fake.Table['meta|digest'].LastDigestDate | Should -Be 'd2027-03-01'
    }

    It 'posts one card saying the tenant is now being tracked' {
        $script:Fake.TeamsPosts | Should -HaveCount 1
        (Get-TeamsCardBody -Post $script:Fake.TeamsPosts[0])[0].text | Should -Match 'now tracking'
    }

    It 'pings the heartbeat at the start and at the end' {
        @($script:Fake.Heartbeats.Signal) | Should -Be @('start', 'success')
        $script:Fake.Heartbeats[1].Message | Should -Match 'Checked 8 credentials'
    }
}

Describe 'Later runs' {
    BeforeAll {
        $script:Fake = New-FakeAzure
        $null = Invoke-TestRun -Fake $script:Fake -Now $script:Day0
        $script:Fake.TeamsPosts.Clear()
        $script:Day6 = $script:Day0.AddDays(6)
        $script:Result = Invoke-TestRun -Fake $script:Fake -Now $script:Day6
    }

    It 'alerts on the three credentials that moved into a more urgent tier' {
        $script:Result.NewAlerts | Should -Be 3
        $script:Fake.TeamsPosts | Should -HaveCount 1
        $body = Get-TeamsCardBody -Post $script:Fake.TeamsPosts[0]
        $body[0].text | Should -Be '3 credentials need attention'
        @($body | Where-Object { $_.type -eq 'Container' }) | Should -HaveCount 3
    }

    It 'records what it alerted on' {
        $script:Fake.Table['11111111-1111-4111-8111-111111111111|a1000000-0000-4000-8000-000000000001'].LastNotifiedTier | Should -Be 'Expired'
        $script:Fake.Table['77777777-7777-4777-8777-777777777777|e7000000-0000-4000-8000-000000000001'].LastNotifiedTier | Should -Be 'Days7'
    }

    It 'does not repeat itself on the next run' {
        $script:Fake.TeamsPosts.Clear()
        $again = Invoke-TestRun -Fake $script:Fake -Now $script:Day6.AddHours(1)
        $again.NewAlerts | Should -Be 0
        $script:Fake.TeamsPosts | Should -HaveCount 0
        $again.StateWrites | Should -Be 0
    }

    It 'sends the weekly digest once on Monday' {
        $script:Fake.TeamsPosts.Clear()
        $monday = $script:Day0.AddDays(7)
        (Invoke-TestRun -Fake $script:Fake -Now $monday).DigestSent | Should -BeTrue
        (Invoke-TestRun -Fake $script:Fake -Now $monday.AddHours(2)).DigestSent | Should -BeFalse
        @($script:Fake.TeamsPosts | Where-Object { (Get-TeamsCardBody -Post $_)[0].text -match 'Weekly credential digest' }) | Should -HaveCount 1
    }

    It 'forgets a credential once it is deleted from the tenant' {
        $script:Fake.DroppedAppIds.Add('33333333-3333-4333-8333-333333333333')
        $null = Invoke-TestRun -Fake $script:Fake -Now $script:Day0.AddDays(8)
        $script:Fake.Table.Contains('33333333-3333-4333-8333-333333333333|c3000000-0000-4000-8000-000000000001') | Should -BeFalse
    }
}

Describe 'When something fails' {
    It 'changes nothing for a list it could not read to the end, and the heartbeat hears "fail"' {
        $fake = New-FakeAzure
        $null = Invoke-TestRun -Fake $fake -Now $script:Day0
        $fake.Failing['applications2'] = 503
        $fake.Heartbeats.Clear()
        $before = @($fake.Table.Values | Where-Object { $_.SourceType -eq 'Application' } | ConvertTo-Json -Depth 5)

        { Invoke-TestRun -Fake $fake -Now $script:Day0.AddDays(6) } | Should -Throw -ExpectedMessage '*Graph applications (page 2) failed: HTTP 503*'

        $after = @($fake.Table.Values | Where-Object { $_.SourceType -eq 'Application' } | ConvertTo-Json -Depth 5)
        "$after" | Should -Be "$before"
        @($fake.Heartbeats.Signal) | Should -Be @('start', 'fail')
        $fake.Heartbeats[1].Message | Should -Not -Match 'https://'
    }

    It 'keeps alerts pending when Teams rejects the post, and sends them on the next run' {
        $fake = New-FakeAzure
        $null = Invoke-TestRun -Fake $fake -Now $script:Day0
        $fake.Failing['teams'] = 500
        { Invoke-TestRun -Fake $fake -Now $script:Day0.AddDays(6) } | Should -Throw -ExpectedMessage 'Teams webhook failed*'
        $fake.Table['11111111-1111-4111-8111-111111111111|a1000000-0000-4000-8000-000000000001'].LastNotifiedTier | Should -Be 'Days7'

        $fake.Failing.Clear()
        (Invoke-TestRun -Fake $fake -Now $script:Day0.AddDays(6)).NewAlerts | Should -Be 3
        $fake.Table['11111111-1111-4111-8111-111111111111|a1000000-0000-4000-8000-000000000001'].LastNotifiedTier | Should -Be 'Expired'
    }

    It 'holds alerts while the Teams URL is missing from Key Vault, and says so at once' {
        $fake = New-FakeAzure
        $null = Invoke-TestRun -Fake $fake -Now $script:Day0
        $fake.Secrets['teams-webhook-url'] = $null
        { Invoke-TestRun -Fake $fake -Now $script:Day0.AddDays(6) } | Should -Throw -ExpectedMessage "*no secret named 'teams-webhook-url'*"
        $fake.Heartbeats[-1].Signal | Should -Be 'fail'
        $fake.Sleeps | Should -HaveCount 0
        $fake.Table['77777777-7777-4777-8777-777777777777|e7000000-0000-4000-8000-000000000001'].LastNotifiedTier | Should -Be 'Days14'

        $fake.Secrets['teams-webhook-url'] = Get-TestTeamsUrl
        (Invoke-TestRun -Fake $fake -Now $script:Day0.AddDays(6)).AlertsSent | Should -Be 3
    }
}

Describe 'Dry run' {
    It 'reads everything but writes nothing, posts nothing and stays silent' {
        $fake = New-FakeAzure
        $result = Invoke-TestRun -Fake $fake -Now $script:Day0 -DryRun
        $result.Checked | Should -Be 8
        $fake.Table.Count | Should -Be 0
        $fake.TeamsPosts | Should -HaveCount 0
        # A dry run left on by mistake must not look healthy, so the dead man's switch hears nothing.
        $fake.Heartbeats | Should -HaveCount 0
    }
}
