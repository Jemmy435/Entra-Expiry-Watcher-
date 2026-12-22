BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    Import-Module (Join-Path -Path $PSScriptRoot -ChildPath '../src/Modules/ExpiryWatcher/ExpiryWatcher.psd1') -Force
    $script:Now = [System.DateTimeOffset]::Parse('2027-03-01T00:00:00Z')
}

AfterAll {
    Remove-Module -Name ExpiryWatcher -Force -ErrorAction SilentlyContinue
}

Describe 'Get-ExpiryTier' {
    It 'puts <Days> days left into <Expected>' -TestCases @(
        @{ Days = -3; Expected = 'Expired' }
        @{ Days = 0; Expected = 'Expired' }
        @{ Days = 1; Expected = 'Days7' }
        @{ Days = 7; Expected = 'Days7' }
        @{ Days = 8; Expected = 'Days14' }
        @{ Days = 14; Expected = 'Days14' }
        @{ Days = 15; Expected = 'Days30' }
        @{ Days = 30; Expected = 'Days30' }
        @{ Days = 31; Expected = 'Ok' }
    ) {
        param($Days, $Expected)
        $now = [System.DateTimeOffset]::Parse('2027-03-01T00:00:00Z')
        Get-ExpiryTier -End $now.AddDays($Days) -Now $now | Should -Be $Expected
    }

    It 'warns early for long-lead items' {
        $now = [System.DateTimeOffset]::Parse('2027-03-01T00:00:00Z')
        Get-ExpiryTier -End $now.AddDays(45) -Now $now -FirstWarningDays 60 | Should -Be 'Early'
        Get-ExpiryTier -End $now.AddDays(61) -Now $now -FirstWarningDays 60 | Should -Be 'Ok'
    }
}

Describe 'Dates and thumbprints' {
    It 'reads Graph dates as UTC whatever shape they arrive in' {
        $expected = '2027-03-05T00:00:00.0000000+00:00'
        (ConvertTo-UtcDate -Value '2027-03-05T00:00:00Z').ToString('o') | Should -Be $expected
        (ConvertTo-UtcDate -Value ([datetime]::SpecifyKind([datetime]'2027-03-05', 'Unspecified'))).ToString('o') | Should -Be $expected
        (ConvertTo-UtcDate -Value ('{"d":"2027-03-05T00:00:00Z"}' | ConvertFrom-Json).d).ToString('o') | Should -Be $expected
        ConvertTo-UtcDate -Value '' | Should -BeNullOrEmpty
    }

    It 'turns base64 key identifiers into hex thumbprints' {
        ConvertTo-Thumbprint -CustomKeyIdentifier ([System.Convert]::ToBase64String([byte[]](0xAB, 0xCD, 0x01))) | Should -Be 'ABCD01'
        ConvertTo-Thumbprint -CustomKeyIdentifier '' | Should -BeNullOrEmpty
    }

    It 'recognises a thumbprint that was stored as text' {
        ConvertTo-Thumbprint -CustomKeyIdentifier ('5a' * 20) | Should -Be ('5A' * 20)
    }
}

Describe 'ConvertFrom-GraphApplication' {
    BeforeAll {
        $apps = @((Get-TestFixture -Name 'applications-page1.json').value) + @((Get-TestFixture -Name 'applications-page2.json').value)
        $script:AppFindings = @($apps | ConvertFrom-GraphApplication)
    }

    It 'finds every secret and certificate' {
        $script:AppFindings | Should -HaveCount 5
        @($script:AppFindings | Where-Object Kind -EQ 'ClientSecret') | Should -HaveCount 4
        @($script:AppFindings | Where-Object Kind -EQ 'Certificate') | Should -HaveCount 1
    }

    It 'skips signing-only key entries so a certificate is never counted twice' {
        @($script:AppFindings | Where-Object DisplayName -EQ 'Sign only') | Should -HaveCount 0
    }

    It 'keeps the thumbprint in hex' {
        ($script:AppFindings | Where-Object Kind -EQ 'Certificate').Thumbprint | Should -Be ('A1' * 20)
    }
}

Describe 'ConvertFrom-GraphServicePrincipal' {
    BeforeAll {
        $sps = @((Get-TestFixture -Name 'servicePrincipals.json').value)
        $script:SpFindings = @($sps | ConvertFrom-GraphServicePrincipal -TenantId (Get-TestTenantId))
    }

    It 'returns one finding per SAML certificate, not one per Sign/Verify pair' {
        @($script:SpFindings | Where-Object Kind -EQ 'SamlSigningCertificate') | Should -HaveCount 2
    }

    It 'marks which SAML certificate is active' {
        $active = @($script:SpFindings | Where-Object { $_.Kind -eq 'SamlSigningCertificate' -and $_.IsActive })
        $active | Should -HaveCount 1
        $active[0].Thumbprint | Should -Be ('5A' * 20)
    }

    It 'skips managed identities and apps owned by other tenants' {
        @($script:SpFindings | Where-Object DisplayName -In @('id-something', 'Vendor multi-tenant app')) | Should -HaveCount 0
    }

    It 'keeps secrets on enterprise apps this tenant owns' {
        @($script:SpFindings | Where-Object Kind -EQ 'ServicePrincipalSecret').DisplayName | Should -Be 'Legacy connector'
    }
}

Describe 'Add-ExpiryAssessment' {
    BeforeAll {
        $apps = @((Get-TestFixture -Name 'applications-page1.json').value) + @((Get-TestFixture -Name 'applications-page2.json').value)
        $sps = @((Get-TestFixture -Name 'servicePrincipals.json').value)
        $findings = @($apps | ConvertFrom-GraphApplication) + @($sps | ConvertFrom-GraphServicePrincipal -TenantId (Get-TestTenantId))
        $script:Assessed = @(Add-ExpiryAssessment -Finding $findings -Now $script:Now -LongLeadDays 60)
    }

    It 'gives each credential its tier' {
        ($script:Assessed | Where-Object KeyId -EQ 'a1000000-0000-4000-8000-000000000001').Tier | Should -Be 'Days7'
        ($script:Assessed | Where-Object KeyId -EQ 'b2000000-0000-4000-8000-000000000001').Tier | Should -Be 'Days30'
        ($script:Assessed | Where-Object KeyId -EQ 'c3000000-0000-4000-8000-000000000001').Tier | Should -Be 'Expired'
        ($script:Assessed | Where-Object KeyId -EQ 'e7000000-0000-4000-8000-000000000001').Tier | Should -Be 'Days14'
        ($script:Assessed | Where-Object KeyId -EQ '51000000-0000-4000-8000-000000000002').Tier | Should -Be 'Early'
    }

    It 'notices when a newer secret already exists, but still alerts' {
        $old = $script:Assessed | Where-Object KeyId -EQ 'b2000000-0000-4000-8000-000000000001'
        $old.HasReplacement | Should -BeTrue
        $old.Notify | Should -BeTrue
        $old.Note | Should -Match 'newer credential exists'
    }

    It 'flags a waiting SAML certificate on the active one' {
        $active = $script:Assessed | Where-Object KeyId -EQ '51000000-0000-4000-8000-000000000002'
        $active.HasReplacement | Should -BeTrue
        $active.Note | Should -Match 'Make it active'
    }

    It 'never alerts on a SAML certificate that is not active' {
        ($script:Assessed | Where-Object KeyId -EQ '52000000-0000-4000-8000-000000000002').Notify | Should -BeFalse
    }
}

Describe 'Compare-WatcherState' {
    BeforeAll {
        function New-TestFinding {
            param([string]$KeyId, [string]$Tier, [bool]$Notify = $true)
            [pscustomobject]@{
                SourceType = 'Application'; SourceId = '11111111-1111-4111-8111-111111111111'; AppId = 'a'; DisplayName = 'App'
                Kind = 'ClientSecret'; KeyId = $KeyId; CredentialName = 'n'; Thumbprint = $null
                StartDateTime = $null; EndDateTime = [System.DateTimeOffset]::Parse('2027-03-05T00:00:00Z')
                IsActive = $true; Tier = $Tier; DaysLeft = 4; HasReplacement = $false; Notify = $Notify; Note = 'x'
            }
        }
        function New-TestRow {
            param([string]$KeyId, [string]$Tier, [string]$Notified)
            [pscustomobject]@{
                PartitionKey = '11111111-1111-4111-8111-111111111111'; RowKey = $KeyId; Kind = 'ClientSecret'; DisplayName = 'App'
                CredentialName = 'n'; Thumbprint = ''; EndDateTime = '2027-03-05T00:00:00.0000000+00:00'; Tier = $Tier
                LastNotifiedTier = $Notified; HasReplacement = $false; IsActive = $true; FirstSeen = '2027-01-01T00:00:00.0000000+00:00'
            }
        }
    }

    It 'takes a silent baseline on the first run' {
        $plan = Compare-WatcherState -Finding @(New-TestFinding -KeyId 'k1' -Tier 'Expired') -State @{} -Now $script:Now -Baseline
        $plan.Alerts | Should -HaveCount 0
        $plan.Writes[0].Entity.LastNotifiedTier | Should -Be 'Expired'
    }

    It 'starts the warnings over when the expiry date moves later' {
        $row = New-TestRow -KeyId 'k1' -Tier 'Days7' -Notified 'Days7'
        $row.EndDateTime = '2026-03-05T00:00:00.0000000+00:00'
        $plan = Compare-WatcherState -Finding @(New-TestFinding -KeyId 'k1' -Tier 'Days7') -State @{ '11111111-1111-4111-8111-111111111111|k1' = $row } -Now $script:Now
        $plan.Alerts | Should -HaveCount 1
        $plan.Alerts[0].From | Should -Be 'Ok'
    }

    It 'does not start over for a date that only shifts by hours' {
        $row = New-TestRow -KeyId 'k1' -Tier 'Days7' -Notified 'Days7'
        $row.EndDateTime = '2027-03-04T20:00:00.0000000+00:00'
        $plan = Compare-WatcherState -Finding @(New-TestFinding -KeyId 'k1' -Tier 'Days7') -State @{ '11111111-1111-4111-8111-111111111111|k1' = $row } -Now $script:Now
        $plan.Alerts | Should -HaveCount 0
    }

    It 'alerts once when the tier gets worse' {
        $state = @{ '11111111-1111-4111-8111-111111111111|k1' = (New-TestRow -KeyId 'k1' -Tier 'Days14' -Notified 'Days14') }
        $plan = Compare-WatcherState -Finding @(New-TestFinding -KeyId 'k1' -Tier 'Days7') -State $state -Now $script:Now
        $plan.Alerts | Should -HaveCount 1
        $plan.Alerts[0].From | Should -Be 'Days14'
    }

    It 'stays quiet when the tier has not changed' {
        $state = @{ '11111111-1111-4111-8111-111111111111|k1' = (New-TestRow -KeyId 'k1' -Tier 'Days7' -Notified 'Days7') }
        $plan = Compare-WatcherState -Finding @(New-TestFinding -KeyId 'k1' -Tier 'Days7') -State $state -Now $script:Now
        $plan.Alerts | Should -HaveCount 0
        $plan.Writes[0].Changed | Should -BeFalse
    }

    It 'alerts on a new credential that is already close to expiry' {
        $state = @{ '11111111-1111-4111-8111-111111111111|k1' = (New-TestRow -KeyId 'k1' -Tier 'Ok' -Notified 'Ok') }
        $findings = @((New-TestFinding -KeyId 'k1' -Tier 'Ok'), (New-TestFinding -KeyId 'k2' -Tier 'Days7'))
        $plan = Compare-WatcherState -Finding $findings -State $state -Now $script:Now
        @($plan.Alerts.Finding.KeyId) | Should -Be @('k2')
    }

    It 'drops credentials that were deleted from the tenant' {
        $state = @{
            '11111111-1111-4111-8111-111111111111|k1' = (New-TestRow -KeyId 'k1' -Tier 'Ok' -Notified 'Ok')
            '11111111-1111-4111-8111-111111111111|gone' = (New-TestRow -KeyId 'gone' -Tier 'Days7' -Notified 'Days7')
        }
        $plan = Compare-WatcherState -Finding @(New-TestFinding -KeyId 'k1' -Tier 'Ok') -State $state -Now $script:Now
        @($plan.Removed.RowKey) | Should -Be @('gone')
    }

    It 'keeps rows whose source could not be read' {
        $row = New-TestRow -KeyId 'gone' -Tier 'Days7' -Notified 'Days7'
        $row | Add-Member -NotePropertyName SourceType -NotePropertyValue 'AppleAde'
        $state = @{ '11111111-1111-4111-8111-111111111111|gone' = $row }
        (Compare-WatcherState -Finding @() -State $state -Now $script:Now -FailedSource @('AppleAde')).Removed | Should -HaveCount 0
        (Compare-WatcherState -Finding @() -State $state -Now $script:Now -FailedSource @('AppleVpp')).Removed | Should -HaveCount 1
    }

    It 'does not alert for findings marked Notify = false' {
        $state = @{ '11111111-1111-4111-8111-111111111111|k1' = (New-TestRow -KeyId 'k1' -Tier 'Ok' -Notified 'Ok') }
        $plan = Compare-WatcherState -Finding @(New-TestFinding -KeyId 'k1' -Tier 'Days7' -Notify $false) -State $state -Now $script:Now
        $plan.Alerts | Should -HaveCount 0
    }
}

Describe 'Teams cards' {
    It 'escapes Markdown and breaks links in app names' {
        $text = ConvertTo-CardText -Text "**Urgent** [renew here](https://evil.example)"
        $text | Should -Not -Match '(?<!\\)\*\*'
        $text | Should -Not -Match 'https://'
        $text | Should -Match '\\\[renew here\\\]'
    }

    It 'removes control and invisible characters, and keeps ordinary names readable' {
        ConvertTo-CardText -Text ("Payroll" + [char]0x200B + "`r`n sync") | Should -Be 'Payroll sync'
        ConvertTo-CardText -Text 'HR (EU)' | Should -Be 'HR (EU)'
        ConvertTo-CardText -Text '' | Should -Be '(no name)'
    }

    It 'shortens very long names' {
        (ConvertTo-CardText -Text ('x' * 300) -MaxLength 50).Length | Should -Be 50
    }

    It 'builds a Teams Workflows message with one block per credential' {
        $alerts = 1..20 | ForEach-Object {
            [pscustomobject]@{ Key = "k$_"; From = 'Days14'; Finding = [pscustomobject]@{
                    DisplayName = "App $_"; Kind = 'ClientSecret'; CredentialName = 's'; AppleId = ''; Tier = $(if ($_ -eq 20) { 'Expired' } else { 'Days7' }); DaysLeft = 3
                    EndDateTime = [System.DateTimeOffset]::Parse('2027-03-04T00:00:00Z'); Note = 'Rotate it.'
                }
            }
        }
        $batches = @(Split-Alert -Alert $alerts -PerCard 8)
        @($batches | ForEach-Object { $_.Alerts.Count }) | Should -Be @(8, 8, 4)
        $batches[0].Alerts[0].Key | Should -Be 'k20'

        $message = ConvertTo-TeamsMessage -Batch $batches[2]
        $message.attachments[0].contentType | Should -Be 'application/vnd.microsoft.card.adaptive'
        $body = $message.attachments[0].content.body
        @($body | Where-Object { $_.type -eq 'Container' }) | Should -HaveCount 4
        $body[0].text | Should -Be '20 credentials need attention (3 of 3)'
    }

    It 'makes no card out of no alerts' {
        @(Split-Alert -Alert @()) | Should -HaveCount 0
    }
}

Describe 'Invoke-WatcherRequest' {
    AfterEach {
        Initialize-WatcherTransport
    }

    It 'retries throttling and waits as long as the server asks' {
        $calls = [System.Collections.Generic.List[int]]::new()
        $sleeps = [System.Collections.Generic.List[int]]::new()
        Register-WatcherTransport -Invoke {
            param($Request)
            $null = $Request
            $calls.Add(1)
            if ($calls.Count -lt 3) {
                return [pscustomobject]@{ StatusCode = 429; Headers = @{ 'Retry-After' = @('7') }; Body = $null }
            }
            [pscustomobject]@{ StatusCode = 200; Headers = @{}; Body = [pscustomobject]@{ ok = $true } }
        }.GetNewClosure() -Sleep { param($Seconds) $sleeps.Add($Seconds) }.GetNewClosure()

        (Invoke-WatcherRequest -Method Get -Uri 'https://graph.microsoft.com/v1.0/x' -Label 'Test').Body.ok | Should -BeTrue
        $calls.Count | Should -Be 3
        @($sleeps) | Should -Be @(7, 7)
    }

    It 'gives up after the last attempt and names the request without its URL' {
        Register-WatcherTransport -Invoke { param($Request) $null = $Request; [pscustomobject]@{ StatusCode = 503; Headers = @{}; Body = $null } }
        { Invoke-WatcherRequest -Method Post -Uri 'https://teams.example.test/x?sig=SECRET' -Label 'Teams webhook' -MaxAttempts 2 } |
            Should -Throw -ExpectedMessage 'Teams webhook failed: HTTP 503 after 2 attempt(s).'
    }

    It 'does not retry a permission error, and reports the service error code' {
        $calls = [System.Collections.Generic.List[int]]::new()
        Register-WatcherTransport -Invoke {
            param($Request)
            $null = $Request
            $calls.Add(1)
            [pscustomobject]@{ StatusCode = 403; Headers = @{}; Body = [pscustomobject]@{ error = [pscustomobject]@{ code = 'Authorization_RequestDenied'; message = 'tenant details here' } } }
        }.GetNewClosure()
        { Invoke-WatcherRequest -Method Get -Uri 'https://graph.microsoft.com/v1.0/x' -Label 'Graph' } |
            Should -Throw -ExpectedMessage 'Graph failed: HTTP 403 (Authorization_RequestDenied) after 1 attempt(s).'
        $calls.Count | Should -Be 1
    }
}

Describe 'Test-DigestDue' {
    It '<Case>' -TestCases @(
        @{ Case = 'is due on the digest day'; Now = '2027-03-08'; Last = '2027-03-01'; Expected = $true }
        @{ Case = 'is not due twice on that day'; Now = '2027-03-08'; Last = '2027-03-08'; Expected = $false }
        @{ Case = 'stays due until it has gone out'; Now = '2027-03-10'; Last = '2027-03-01'; Expected = $true }
        @{ Case = 'is done for the week once it went out late'; Now = '2027-03-11'; Last = '2027-03-10'; Expected = $false }
        @{ Case = 'is due when none was ever sent'; Now = '2027-03-10'; Last = ''; Expected = $true }
    ) {
        param($Case, $Now, $Last, $Expected)
        $null = $Case
        Test-DigestDue -Now ([System.DateTimeOffset]::Parse("${Now}T01:00:00Z")) -Day Monday -LastDigestDate $Last | Should -Be $Expected
    }
}

Describe 'Get-WatcherConfig' {
    BeforeAll {
        $script:SavedEnvironment = @{}
        foreach ($name in 'WATCHER_TENANT_ID', 'WATCHER_STATE_TABLE_URI', 'WATCHER_LONG_LEAD_DAYS', 'WATCHER_DRY_RUN', 'WATCHER_ENABLE_APPLE_TOKENS') {
            $script:SavedEnvironment[$name] = [System.Environment]::GetEnvironmentVariable($name)
        }
    }

    BeforeEach {
        $env:WATCHER_TENANT_ID = Get-TestTenantId
        $env:WATCHER_STATE_TABLE_URI = 'https://stfake.table.core.windows.net/credstate/'
        $env:WATCHER_LONG_LEAD_DAYS = ''
        $env:WATCHER_DRY_RUN = ''
        $env:WATCHER_ENABLE_APPLE_TOKENS = ''
    }

    AfterAll {
        foreach ($name in $script:SavedEnvironment.Keys) {
            [System.Environment]::SetEnvironmentVariable($name, $script:SavedEnvironment[$name])
        }
    }

    It 'fills in the defaults' {
        $config = Get-WatcherConfig
        $config.StateTableUri | Should -Be 'https://stfake.table.core.windows.net/credstate'
        $config.LongLeadDays | Should -Be 60
        $config.UrgentSecretName | Should -Be 'urgent-url'
        $config.DryRun | Should -BeFalse
        $config.EnableAppleTokens | Should -BeFalse
    }

    It 'understands the way Terraform writes true' {
        $env:WATCHER_DRY_RUN = 'true'
        $env:WATCHER_ENABLE_APPLE_TOKENS = 'true'
        $config = Get-WatcherConfig
        $config.DryRun | Should -BeTrue
        $config.EnableAppleTokens | Should -BeTrue
    }

    It 'names a setting that is missing or wrong' {
        $env:WATCHER_TENANT_ID = ''
        { Get-WatcherConfig } | Should -Throw -ExpectedMessage '*WATCHER_TENANT_ID*'
        $env:WATCHER_LONG_LEAD_DAYS = '7'
        { Get-WatcherConfig } | Should -Throw -ExpectedMessage '*WATCHER_LONG_LEAD_DAYS*'
    }
}
