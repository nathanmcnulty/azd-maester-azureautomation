# Offline contract tests. Compiled ARM checks verify emitted request shapes and
# conditions, not Azure provider behavior or a live deployed-state preservation.
BeforeAll {
  . (Join-Path $PSScriptRoot '../scripts/JobScheduleOwnership.ps1')
  $script:upgradeAccountId = '/subscriptions/sub-test/resourceGroups/rg-test/providers/Microsoft.Automation/automationAccounts/aa-test'
  $script:quotaUri = 'https://management.azure.com/subscriptions/sub-test/providers/Microsoft.Automation/automationAccounts?api-version=2024-10-23'
  $script:quotaNextLink = 'https://management.azure.com:443/subscriptions/sub-test/providers/Microsoft.Automation/automationAccounts?api-version=2024-10-23&$skip=100'
  $script:upgradePrincipalId = '11111111-1111-1111-1111-111111111111'
  $script:upgradeJobId = '22222222-2222-2222-2222-222222222222'

  function New-UpgradeFixture {
    $account = [pscustomobject]@{
      id = $script:upgradeAccountId; name = 'aa-test'; type = 'Microsoft.Automation/automationAccounts'
      identity = @{ type = 'SystemAssigned'; principalId = $script:upgradePrincipalId }
      tags = @{ workload = 'maester'; solution = 'automation-account'; environment = 'test'; managedBy = 'azd' }
    }
    $job = [pscustomobject]@{
      id = "$script:upgradeAccountId/jobSchedules/$script:upgradeJobId"; name = $script:upgradeJobId
      type = 'Microsoft.Automation/automationAccounts/jobSchedules'
      properties = @{
        jobScheduleId = $script:upgradeJobId; schedule = @{ name = 'maester-weekly-sunday' }
        runbook = @{ name = 'maester-runbook' }; parameters = @{ TenantId = 'tenant-test'; Custom = 'keep me' }; runOn = 'hybrid-production'
      }
    }
    $schedule = [pscustomobject]@{
      id = "$script:upgradeAccountId/schedules/maester-weekly-sunday"; name = 'maester-weekly-sunday'
      type = 'Microsoft.Automation/automationAccounts/schedules'
      properties = @{
        startTime = '2026-10-18T10:34:00Z'; expiryTime = '2099-12-31T23:59:00Z'; interval = 1
        frequency = 'Week'; timeZone = 'UTC'; advancedSchedule = @{ weekDays = @('Sunday') }; isEnabled = $true
      }
    }
    $runbook = [pscustomobject]@{
      id = "$script:upgradeAccountId/runbooks/maester-runbook"; name = 'maester-runbook'
      type = 'Microsoft.Automation/automationAccounts/runbooks'; location = 'West US'
      tags = @{ 'owner team' = 'Security'; purpose = 'keep runbook tags' }
      properties = @{ state = 'Published'; runbookType = 'PowerShell'; logProgress = $false; logVerbose = $true; description = 'User-maintained runbook' }
    }
    $otherJob = [pscustomobject]@{
      id = "$script:upgradeAccountId/jobSchedules/33333333-3333-3333-3333-333333333333"
      name = '33333333-3333-3333-3333-333333333333'; type = 'Microsoft.Automation/automationAccounts/jobSchedules'
      properties = @{ jobScheduleId = '33333333-3333-3333-3333-333333333333'; schedule = @{ name = 'unrelated-daily' }; runbook = @{ name = 'other' }; runOn = 'other-worker'; parameters = @{ Custom = 'unrelated' } }
    }
    $otherSchedule = [pscustomobject]@{
      id = "$script:upgradeAccountId/schedules/unrelated-daily"; name = 'unrelated-daily'
      type = 'Microsoft.Automation/automationAccounts/schedules'; properties = @{ frequency = 'Day'; interval = 3; isEnabled = $false }
    }
    @{
      Account = $account; JobSchedules = @($otherJob, $job); Schedules = @($otherSchedule, $schedule); Runbooks = @($runbook)
      Ownership = [pscustomobject]@{ JobScheduleId = $script:upgradeJobId; OwnedJobScheduleId = $script:upgradeJobId }
      Job = $job; Schedule = $schedule; Runbook = $runbook
    }
  }

  function Assert-UpgradeFixture {
    param([hashtable]$Fixture, [switch]$RequireExisting)
    Assert-MaesterExistingAutomationResources -ExpectedAccountId $script:upgradeAccountId -Account $Fixture.Account `
      -JobSchedules $Fixture.JobSchedules -Schedules $Fixture.Schedules -Runbooks $Fixture.Runbooks `
      -Ownership $Fixture.Ownership -RequireExisting:$RequireExisting
  }

  function New-UpgradePreProvisionScenario {
    $fixture = New-UpgradeFixture
    @{
      Values = @{
        AZURE_ENV_NAME = 'test'; AZURE_SUBSCRIPTION_ID = 'sub-test'; AZURE_TENANT_ID = 'tenant-test'
        AZURE_RESOURCE_GROUP = 'rg-test'; AZURE_LOCATION = 'westus'
        AUTOMATION_OWNED_ACCOUNT_ID = $script:upgradeAccountId; AUTOMATION_OWNED_PRINCIPAL_ID = $script:upgradePrincipalId
        AUTOMATION_OWNED_JOB_SCHEDULE_ID = $script:upgradeJobId
      }
      Account = $fixture.Account
      Responses = @{
        accounts = [pscustomobject]@{ value = @($fixture.Account) }; jobSchedules = [pscustomobject]@{ value = $fixture.JobSchedules }
        schedules = [pscustomobject]@{ value = $fixture.Schedules }; runbooks = [pscustomobject]@{ value = $fixture.Runbooks }
        variables = [pscustomobject]@{ value = @() }; runtimeEnvironments = [pscustomobject]@{ value = @() }
        packages = [pscustomobject]@{ value = @() }
      }
      PublishedContent = $null
      FailKind = ''; RawKind = ''; RawResponse = ''; GroupExists = 'true'; ExtraResources = @{}; ProcessLocation = 'westus'; WizardGroup = ''
      QuotaJson = '[]'; QuotaExit = 0; LegacyQuotaJson = $null
      QuotaPage = $null; QuotaNextPage = $null; QuotaNextExit = 0
    }
  }

  function Invoke-UpgradePreProvision {
    param([hashtable]$Scenario)
    $names = @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_LOCATION')
    $saved = @{}
    foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
      $env:AZURE_ENV_NAME = 'test'; $env:AZURE_SUBSCRIPTION_ID = 'sub-test'
      $env:AZURE_TENANT_ID = 'tenant-test'; $env:AZURE_LOCATION = $Scenario.ProcessLocation
      $global:maesterUpgradeScenario = $Scenario.Clone()
      $global:maesterUpgradeScenario.QuotaUri = $script:quotaUri
      $global:maesterUpgradeScenario.QuotaNextLink = $script:quotaNextLink
      $global:maesterUpgradeCalls = [Collections.Generic.List[string]]::new()
      function Import-Module { param([string]$Name, [switch]$Force) }
      # Guard behavior is covered using real helpers in TargetGuardEntrypoints.Tests.ps1.
      function Get-AzCliSubscriptionContext { param($SubscriptionId, $TenantId) [pscustomobject]@{ id = $SubscriptionId; tenantId = $TenantId; state = 'Enabled' } }
      function Invoke-MaesterPreProvision {
        param($SolutionName, $SubscriptionId, $TenantId, $Location)
        $global:maesterUpgradeCalls.Add('preprovision wizard')
        if ($global:maesterUpgradeScenario.WizardGroup) {
          $global:maesterUpgradeScenario.Values.AZURE_RESOURCE_GROUP = $global:maesterUpgradeScenario.WizardGroup
        }
      }
      function azd {
        $global:maesterUpgradeCalls.Add("azd $($args -join ' ')")
        $global:LASTEXITCODE = 0
        if ($args[0] -eq 'env' -and $args[1] -eq 'get-values') { return ($global:maesterUpgradeScenario.Values | ConvertTo-Json -Compress) }
        if ($args[0] -eq 'env' -and $args[1] -eq 'set') { return }
        throw "Unexpected azd call: $($args -join ' ')"
      }
      function az {
        $command = $args -join ' '
        $global:maesterUpgradeCalls.Add("az $command")
        $global:LASTEXITCODE = 0
        if ($command -like 'group exists *') { return $global:maesterUpgradeScenario.GroupExists }
        if ($command -like 'automation account list *') {
          $global:LASTEXITCODE = 2
          return
        }
        if ($command -like 'resource list *') {
          $global:LASTEXITCODE = $global:maesterUpgradeScenario.QuotaExit
          $scenario = $global:maesterUpgradeScenario
          return $(if ($null -ne $scenario.LegacyQuotaJson) { $scenario.LegacyQuotaJson } else { $scenario.QuotaJson })
        }
        if ($command -eq "rest --method GET --uri $($global:maesterUpgradeScenario.QuotaUri) --subscription sub-test -o json --only-show-errors") {
          $scenario = $global:maesterUpgradeScenario
          $global:LASTEXITCODE = $scenario.QuotaExit
          if ($null -ne $scenario.QuotaPage) { return $scenario.QuotaPage }
          if ($scenario.QuotaJson) { return '{"value":' + $scenario.QuotaJson + '}' }
          return
        }
        if ($command -eq "rest --method GET --uri $($global:maesterUpgradeScenario.QuotaNextLink) --subscription sub-test -o json --only-show-errors") {
          $global:LASTEXITCODE = $global:maesterUpgradeScenario.QuotaNextExit
          return $global:maesterUpgradeScenario.QuotaNextPage
        }
        if ($command -like 'rest --method GET *--only-show-errors') { throw 'Unexpected quota inventory request.' }
        if ($command -notlike 'rest --method GET *') { throw "Unexpected Azure call: $command" }
        foreach ($id in $global:maesterUpgradeScenario.ExtraResources.Keys) {
          if ($command.Contains("$id`?")) { return ($global:maesterUpgradeScenario.ExtraResources[$id] | ConvertTo-Json -Depth 20 -Compress) }
        }
        if ($command -like '*/runbooks/maester-runbook/content?*') {
          $outputPath = $args[([array]::IndexOf($args, '--output-file') + 1)]
          $contentToWrite = if ($null -ne $global:maesterUpgradeScenario.PublishedContent) {
            $global:maesterUpgradeScenario.PublishedContent
          } else {
            Get-Content (Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
          }
          [IO.File]::WriteAllText($outputPath, $contentToWrite)
          return
        }
        if ($command -like '*resourceGroups/rg-test?api-version=2021-04-01*') { return (@{ id = '/subscriptions/sub-test/resourceGroups/rg-test'; name = 'rg-test'; type = 'Microsoft.Resources/resourceGroups' } | ConvertTo-Json -Compress) }
        $kind = if ($command -match '/runtimeEnvironments/[^/]+/packages\?') { 'packages' }
          elseif ($command -match '/(jobSchedules|schedules|runbooks|variables|runtimeEnvironments)\?') { $Matches[1] }
          elseif ($command -match '/automationAccounts\?') { 'accounts' } else { 'account' }
        if ($global:maesterUpgradeScenario.FailKind -eq $kind) { $global:LASTEXITCODE = 1; return '' }
        if ($global:maesterUpgradeScenario.RawKind -eq $kind) { return $global:maesterUpgradeScenario.RawResponse }
        $response = if ($kind -eq 'account') { $global:maesterUpgradeScenario.Account } else { $global:maesterUpgradeScenario.Responses[$kind] }
        return ($response | ConvertTo-Json -Depth 20 -Compress)
      }
      & (Join-Path $PSScriptRoot '../scripts/Run-AzdPreProvision.ps1')
    }
    finally {
      foreach ($name in $names) { if ($null -eq $saved[$name]) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue } else { [Environment]::SetEnvironmentVariable($name, $saved[$name]) } }
      $global:LASTEXITCODE = 0
      Remove-Variable maesterUpgradeScenario -Scope Global -ErrorAction SilentlyContinue
    }
  }
}

Describe 'Upgrade option and complete-inventory validation' {
  It 'parses only explicit booleans and uses the requested empty default' {
    Get-MaesterUpgradeBoolean -Value 'true' -Name 'TEST_OPTION' | Should -BeTrue
    Get-MaesterUpgradeBoolean -Value 'FALSE' -Name 'TEST_OPTION' | Should -BeFalse
    Get-MaesterUpgradeBoolean -Value '' -Name 'TEST_OPTION' | Should -BeFalse
    Get-MaesterUpgradeBoolean -Value ' ' -Name 'TEST_OPTION' -Default $true | Should -BeTrue
  }

  It 'rejects a non-boolean option <Value>' -ForEach @(
    @{ Value = '1' }, @{ Value = 'yes' }, @{ Value = ' true ' }, @{ Value = 'on' }
  ) {
    { Get-MaesterUpgradeBoolean -Value $Value -Name 'TEST_OPTION' } | Should -Throw '*TEST_OPTION must be true or false*'
  }

  It 'accepts a complete empty or populated array envelope' {
    { Assert-MaesterCompleteInventory -Response ([pscustomobject]@{ value = @() }) -Name 'schedules' } | Should -Not -Throw
    { Assert-MaesterCompleteInventory -Response ([pscustomobject]@{ value = @([pscustomobject]@{ name = 'one' }); nextLink = '' }) -Name 'runbooks' } | Should -Not -Throw
  }

  It 'rejects <Label> inventory envelopes' -ForEach @(
    @{ Label = 'null'; Response = $null }, @{ Label = 'missing-value'; Response = [pscustomobject]@{ count = 0 } }
    @{ Label = 'null-value'; Response = [pscustomobject]@{ value = $null } }
    @{ Label = 'scalar-value'; Response = [pscustomobject]@{ value = 'not-an-array' } }
    @{ Label = 'object-value'; Response = [pscustomobject]@{ value = [pscustomobject]@{ name = 'one' } } }
    @{ Label = 'paged'; Response = [pscustomobject]@{ value = @(); nextLink = 'https://management.azure.com/next' } }
    @{ Label = 'null-record'; Response = [pscustomobject]@{ value = @($null) } }
  ) {
    { Assert-MaesterCompleteInventory -Response $Response -Name 'schedules' } | Should -Throw '*inventory was incomplete*'
  }
}

Describe 'Exact existing Automation preservation binding' {
  It 'returns the same enabled Sunday 10:34 UTC schedule, runbook, association and unrelated resources unchanged' {
    $fixture = New-UpgradeFixture
    $before = $fixture | ConvertTo-Json -Depth 30 -Compress
    $result = Assert-UpgradeFixture -Fixture $fixture -RequireExisting
    $result.Existing | Should -BeTrue
    [object]::ReferenceEquals($result.Schedule, $fixture.Schedule) | Should -BeTrue
    [object]::ReferenceEquals($result.JobSchedule, $fixture.Job) | Should -BeTrue
    [object]::ReferenceEquals($result.Runbook, $fixture.Runbook) | Should -BeTrue
    $result.Schedule.properties.startTime | Should -Be '2026-10-18T10:34:00Z'
    $result.Schedule.properties.advancedSchedule.weekDays | Should -Be @('Sunday')
    $result.JobSchedule.properties.parameters.Custom | Should -Be 'keep me'
    $result.JobSchedule.properties.runOn | Should -Be 'hybrid-production'
    ($fixture | ConvertTo-Json -Depth 30 -Compress) | Should -BeExactly $before
  }

  It 'preserves a <Label> schedule without normalization' -ForEach @(
    @{ Label = 'disabled'; Changes = @{ isEnabled = $false } }
    @{ Label = 'non-UTC'; Changes = @{ timeZone = 'Pacific/Auckland'; startTime = '2026-10-19T10:34:00+13:00' } }
    @{ Label = 'custom-interval'; Changes = @{ interval = 4; advancedSchedule = @{ weekDays = @('Tuesday', 'Friday') } } }
    @{ Label = 'custom-expiry'; Changes = @{ expiryTime = '2026-11-01T23:59:00Z' } }
  ) {
    $fixture = New-UpgradeFixture
    foreach ($key in $Changes.Keys) { $fixture.Schedule.properties[$key] = $Changes[$key] }
    $before = $fixture | ConvertTo-Json -Depth 30 -Compress
    $result = Assert-UpgradeFixture -Fixture $fixture -RequireExisting
    $result.Existing | Should -BeTrue
    [object]::ReferenceEquals($result.Schedule, $fixture.Schedule) | Should -BeTrue
    ($fixture | ConvertTo-Json -Depth 30 -Compress) | Should -BeExactly $before
  }

  It 'distinguishes a fresh deployment from a required-existing upgrade' {
    $ownership = [pscustomobject]@{ JobScheduleId = $script:upgradeJobId; OwnedJobScheduleId = '' }
    $result = Assert-MaesterExistingAutomationResources -ExpectedAccountId 'fresh' -Account $null -Ownership $ownership
    $result.Existing | Should -BeFalse
    $result.JobSchedule | Should -BeNullOrEmpty
    $result.Schedule | Should -BeNullOrEmpty
    $result.Runbook | Should -BeNullOrEmpty
    { Assert-MaesterExistingAutomationResources -ExpectedAccountId 'fresh' -Account $null -Ownership $ownership -RequireExisting } |
      Should -Throw '*requires a verified existing*'
  }

  It 'rejects an absent or changed account' {
    $fixture = New-UpgradeFixture; $fixture.Account = $null
    { Assert-UpgradeFixture -Fixture $fixture } | Should -Throw '*account disappeared or changed*'
    $fixture = New-UpgradeFixture; $fixture.Account.id = "$script:upgradeAccountId-other"
    { Assert-UpgradeFixture -Fixture $fixture } | Should -Throw '*account disappeared or changed*'
  }

  It 'rejects <Kind> <Field> identity drift' -ForEach @(
    @{ Kind = 'Job'; Field = 'id' }, @{ Kind = 'Job'; Field = 'name' }, @{ Kind = 'Job'; Field = 'type' }
    @{ Kind = 'Schedule'; Field = 'id' }, @{ Kind = 'Schedule'; Field = 'name' }, @{ Kind = 'Schedule'; Field = 'type' }
    @{ Kind = 'Runbook'; Field = 'id' }, @{ Kind = 'Runbook'; Field = 'name' }, @{ Kind = 'Runbook'; Field = 'type' }
  ) {
    $fixture = New-UpgradeFixture
    $fixture[$Kind].$Field = 'another-resource'
    $message = if ($Kind -eq 'Job') { '*association readback does not match its exact ID*' } else { '*disappeared, changed identity, or is ambiguous*' }
    { Assert-UpgradeFixture -Fixture $fixture -RequireExisting } | Should -Throw $message
  }

  It 'rejects missing or duplicate <Inventory> targets' -ForEach @(
    @{ Inventory = 'JobSchedules' }, @{ Inventory = 'Schedules' }, @{ Inventory = 'Runbooks' }
  ) {
    $fixture = New-UpgradeFixture; $fixture[$Inventory] = @()
    { Assert-UpgradeFixture -Fixture $fixture } | Should -Throw '*disappeared, changed identity, or is ambiguous*'
    $fixture = New-UpgradeFixture; $fixture[$Inventory] += $fixture[$Inventory][-1]
    { Assert-UpgradeFixture -Fixture $fixture } | Should -Throw '*disappeared, changed identity, or is ambiguous*'
  }

  It 'rejects unpublished runbook state <State>' -ForEach @(
    @{ State = 'New' }, @{ State = 'Edit' }, @{ State = '' }
  ) {
    $fixture = New-UpgradeFixture; $fixture.Runbook.properties.state = $State
    { Assert-UpgradeFixture -Fixture $fixture } | Should -Throw '*runbook is not published*'
  }

  It 'rejects a non-PowerShell existing runbook' {
    $fixture = New-UpgradeFixture; $fixture.Runbook.properties.runbookType = 'Python3'
    { Assert-UpgradeFixture -Fixture $fixture } | Should -Throw '*runbook type is not PowerShell*'
  }

  It 'rejects an association with a changed runbook, schedule or jobSchedule GUID' {
    foreach ($part in @('runbook', 'schedule', 'jobScheduleId')) {
      $fixture = New-UpgradeFixture
      if ($part -eq 'jobScheduleId') { $fixture.Job.properties.jobScheduleId = '44444444-4444-4444-4444-444444444444' }
      else { $fixture.Job.properties[$part].name = 'unrelated' }
      $message = if ($part -eq 'jobScheduleId') { '*association readback does not match its exact ID*' } else { '*does not match the template ownership receipt*' }
      { Assert-UpgradeFixture -Fixture $fixture } | Should -Throw $message
    }
  }

  It 'rejects a receipt-bound association that disappeared before resolve or write' {
    $fixture = New-UpgradeFixture
    { Resolve-MaesterJobScheduleOwnership -ExpectedAccountId $script:upgradeAccountId -Account $fixture.Account -JobSchedules @() `
        -ReceiptAccountId $script:upgradeAccountId -ReceiptPrincipalId $script:upgradePrincipalId -ReceiptJobScheduleId $script:upgradeJobId } |
      Should -Throw '*jobSchedule disappeared*'
    { Assert-MaesterJobScheduleWriteTarget -ExpectedAccountId $script:upgradeAccountId -ExpectedPrincipalId $script:upgradePrincipalId `
        -JobScheduleId $script:upgradeJobId -Account $fixture.Account -JobSchedules @() -ReceiptAccountId $script:upgradeAccountId `
        -ReceiptPrincipalId $script:upgradePrincipalId -ReceiptJobScheduleId $script:upgradeJobId } | Should -Throw '*jobSchedule disappeared*'
  }

  It 'rejects partial adoption or adoption that conflicts with the receipt' {
    $fixture = New-UpgradeFixture
    { Resolve-MaesterJobScheduleOwnership -ExpectedAccountId $script:upgradeAccountId -Account $fixture.Account `
        -JobSchedules $fixture.JobSchedules -AdoptAccountId $script:upgradeAccountId } | Should -Throw '*adoption request is incomplete*'
    { Resolve-MaesterJobScheduleOwnership -ExpectedAccountId $script:upgradeAccountId -Account $fixture.Account `
        -JobSchedules $fixture.JobSchedules -ReceiptAccountId $script:upgradeAccountId -ReceiptPrincipalId $script:upgradePrincipalId `
        -ReceiptJobScheduleId $script:upgradeJobId -AdoptAccountId $script:upgradeAccountId -AdoptPrincipalId $script:upgradePrincipalId `
        -AdoptJobScheduleId '44444444-4444-4444-4444-444444444444' } | Should -Throw '*conflicts with the ownership receipt*'
    { Assert-MaesterJobScheduleWriteTarget -ExpectedAccountId $script:upgradeAccountId -ExpectedPrincipalId $script:upgradePrincipalId `
        -JobScheduleId $script:upgradeJobId -Account $fixture.Account -JobSchedules $fixture.JobSchedules `
        -AdoptAccountId $script:upgradeAccountId } | Should -Throw '*adoption target differs*'
  }
}

Describe 'Preprovision preservation decision uses readable complete live inventories' {
  It 'persists an explicit runtime target while preserving existing resource snapshots' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Values.AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester-230'
    $before = $scenario.Responses | ConvertTo-Json -Depth 30 -Compress
    Invoke-UpgradePreProvision -Scenario $scenario
    ($global:maesterUpgradeCalls -join '|') | Should -Match 'azd env set -e test AUTOMATION_RUNTIME_ENVIRONMENT_NAME PowerShell-76-Maester-230'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match '--method (PUT|POST|PATCH|DELETE)'
    ($scenario.Responses | ConvertTo-Json -Depth 30 -Compress) | Should -BeExactly $before
  }

  It 'rejects an invalid runtime target before environment or Azure writes' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Values.AUTOMATION_RUNTIME_ENVIRONMENT_NAME = '../old-runtime'
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*must start with a letter*'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|--method (PUT|POST|PATCH|DELETE)'
  }

  It 'refreshes a stale existing flag from live state and leaves all Azure resources unchanged' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Values.AUTOMATION_EXISTING_RESOURCES = 'false'
    $before = $scenario.Responses | ConvertTo-Json -Depth 30 -Compress
    Invoke-UpgradePreProvision -Scenario $scenario
    ($global:maesterUpgradeCalls -join '|') | Should -Match 'azd env set -e test AUTOMATION_EXISTING_RESOURCES true'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'DELETE|--method PUT|lock delete'
    ($scenario.Responses | ConvertTo-Json -Depth 30 -Compress) | Should -BeExactly $before
  }

  It 'keeps mutable runbook metadata out of preprovision environment writes' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Values.AUTOMATION_EXISTING_RUNBOOK_METADATA = 'stale "quoted" Δ metadata'
    $before = $scenario | ConvertTo-Json -Depth 30 -Compress
    Invoke-UpgradePreProvision -Scenario $scenario
    ($global:maesterUpgradeCalls -join '|') | Should -Match 'azd env set -e test AUTOMATION_EXISTING_RESOURCES true'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'AUTOMATION_EXISTING_RUNBOOK_METADATA|/runbooks/maester-runbook\?|--method (PUT|POST|PATCH|DELETE)|lock delete'
    ($scenario | ConvertTo-Json -Depth 30 -Compress) | Should -BeExactly $before
  }

  It 'ignores stale metadata for a verified fresh deployment without reading an existing runbook' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.GroupExists = 'false'
    $scenario.Values.AUTOMATION_EXISTING_RUNBOOK_METADATA = '{invalid stale metadata'
    foreach ($name in @('AUTOMATION_OWNED_ACCOUNT_ID', 'AUTOMATION_OWNED_PRINCIPAL_ID', 'AUTOMATION_OWNED_JOB_SCHEDULE_ID')) { $scenario.Values.Remove($name) }
    Invoke-UpgradePreProvision -Scenario $scenario
    ($global:maesterUpgradeCalls -join '|') | Should -Match 'azd env set -e test AUTOMATION_EXISTING_RESOURCES false'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'AUTOMATION_EXISTING_RUNBOOK_METADATA|/runbooks/maester-runbook\?'
    $scenario.Values.AUTOMATION_EXISTING_RUNBOOK_METADATA | Should -BeExactly '{invalid stale metadata'
  }

  It 'still rejects existing runbook inventory <Field> drift before any environment write' -ForEach @(
    @{ Field = 'id' }, @{ Field = 'name' }, @{ Field = 'type' }, @{ Field = 'state' }, @{ Field = 'runbookType' }
  ) {
    $scenario = New-UpgradePreProvisionScenario
    $runbook = $scenario.Responses.runbooks.value[0]
    if ($Field -in @('state', 'runbookType')) { $runbook.properties.$Field = 'changed-resource' }
    else { $runbook.$Field = 'changed-resource' }
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|--method (PUT|POST|PATCH|DELETE)'
  }

  It 'verifies exact storage and account outputs before enabling bounded runtime-only preservation' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Values.AUTOMATION_UPGRADE_PRESERVE_ACCESS = 'true'
    $scenario.Values.STORAGE_ACCOUNT_NAME = 'stmaestero7scshewul3pm'
    $scenario.Values.WEB_APP_ENABLED = 'false'; $scenario.Values.INCLUDE_WEB_APP = 'false'
    $scenario.Values.automationAccountName = 'aa-test'; $scenario.Values.automationPrincipalId = $script:upgradePrincipalId
    $storageId = '/subscriptions/sub-test/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/stmaestero7scshewul3pm'
    $scenario.ExtraResources[$storageId] = [pscustomobject]@{ id = $storageId; name = 'stmaestero7scshewul3pm'; type = 'Microsoft.Storage/storageAccounts'; tags = $scenario.Account.tags }
    $before = $scenario | ConvertTo-Json -Depth 30 -Compress
    Invoke-UpgradePreProvision -Scenario $scenario
    ($global:maesterUpgradeCalls -join '|') | Should -Match 'azd env set -e test AUTOMATION_UPGRADE_PRESERVE_ACCESS true'
    ($global:maesterUpgradeCalls -join '|') | Should -Match 'storageAccounts/stmaestero7scshewul3pm\?'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'DELETE|--method PUT|lock delete'
    ($scenario | ConvertTo-Json -Depth 30 -Compress) | Should -BeExactly $before
  }

  It 'rejects runtime-only preservation when deployment outputs are absent' {
    $scenario = New-UpgradePreProvisionScenario; $scenario.Values.AUTOMATION_UPGRADE_PRESERVE_ACCESS = 'true'
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*STORAGE_ACCOUNT_NAME*'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }

  It 'rejects runtime-only preservation without a live existing account' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.GroupExists = 'false'; $scenario.Values.AUTOMATION_UPGRADE_PRESERVE_ACCESS = 'true'
    foreach ($name in @('AUTOMATION_OWNED_ACCOUNT_ID', 'AUTOMATION_OWNED_PRINCIPAL_ID', 'AUTOMATION_OWNED_JOB_SCHEDULE_ID')) { $scenario.Values.Remove($name) }
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*requires a verified existing*'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }

  It 'rejects an unreadable <Kind> inventory before any environment write' -ForEach @(
    @{ Kind = 'accounts' }, @{ Kind = 'account' }, @{ Kind = 'jobSchedules' }, @{ Kind = 'schedules' }, @{ Kind = 'runbooks' }
  ) {
    $scenario = New-UpgradePreProvisionScenario; $scenario.FailKind = $Kind
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*Could not inspect*'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }

  It 'rejects malformed JSON for <Kind> before any environment write' -ForEach @(
    @{ Kind = 'schedules' }, @{ Kind = 'runbooks' }
  ) {
    $scenario = New-UpgradePreProvisionScenario; $scenario.RawKind = $Kind; $scenario.RawResponse = '{malformed'
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }

  It 'rejects paginated <Kind> before any environment write' -ForEach @(
    @{ Kind = 'schedules' }, @{ Kind = 'runbooks' }
  ) {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Responses[$Kind] | Add-Member -NotePropertyName nextLink -NotePropertyValue 'https://management.azure.com/next'
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*inventory was incomplete*'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }

  It 'does not treat a stale omission flag as evidence when the owned schedule disappeared' {
    $scenario = New-UpgradePreProvisionScenario; $scenario.Values.AUTOMATION_EXISTING_RESOURCES = 'true'
    $scenario.Responses.schedules.value = @()
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*disappeared*'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }

  It 'fails closed before ARM when MailRecipient is set in azd env, jobSchedule parameters, or Automation variables' -ForEach @(
    @{ Case = 'azd-env'; Pattern = '*compatibility.v3.mailUnsupported*' }
    @{ Case = 'mail-send'; Pattern = '*compatibility.v3.mailUnsupported*' }
    @{ Case = 'job-schedule'; Pattern = '*existingScheduleMailUnsupported*' }
    @{ Case = 'variable'; Pattern = '*existingVariableMailUnsupported*' }
  ) {
    $scenario = New-UpgradePreProvisionScenario
    switch ($Case) {
      'azd-env'      { $scenario.Values.MAIL_RECIPIENT = 'secops@contoso.com' }
      'mail-send'    { $scenario.Values.INCLUDE_MAIL_SEND = 'true' }
      'job-schedule' { $scenario.Responses.jobSchedules.value[1].properties.parameters.MailRecipient = '"secops@contoso.com"' }
      'variable'     { $scenario.Responses.variables.value = @([pscustomobject]@{ name = 'MailRecipient'; properties = [pscustomobject]@{ value = '"secops@contoso.com"' } }) }
    }
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw $Pattern
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }

  It 'blocks an in-place scheduled upgrade before wizard or ARM writes even with explicit migration opt-in' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.PublishedContent = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures/Invoke-MaesterAutomationRunbook-2.2.0.ps1') -Raw
    $scenario.Values.AUTOMATION_MIGRATE_MAESTER_300 = 'true'
    $scenario.Responses.runtimeEnvironments.value = @([pscustomobject]@{ name = 'PowerShell-76-Maester' })
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*scheduledRunbookPublicationBlocked*parallel unscheduled runbook*'
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'preprovision wizard|env set|--method (DELETE|PUT|POST|PATCH)'
    ($global:maesterUpgradeCalls -join '|') | Should -Match '/runbooks/maester-runbook/content\?'
  }

  It 'checks the wizard default group <DefaultGroup> before any writes when AZURE_RESOURCE_GROUP is missing' -ForEach @(
    @{ ProcessLocation = 'West US 2'; DefaultGroup = 'rg-test-westus2' },
    @{ ProcessLocation = $null; DefaultGroup = 'rg-test-eastus2' }
  ) {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Values.Remove('AZURE_RESOURCE_GROUP')
    $scenario = ($scenario | ConvertTo-Json -Depth 30).Replace('/resourceGroups/rg-test/', "/resourceGroups/$DefaultGroup/") |
      ConvertFrom-Json -AsHashtable
    $scenario.ProcessLocation = $ProcessLocation
    $scenario.Values.AUTOMATION_MIGRATE_MAESTER_300 = 'true'
    $scenario.PublishedContent = '# previously published source'

    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*scheduledRunbookPublicationBlocked*'
    $calls = $global:maesterUpgradeCalls -join '|'
    $calls | Should -Match "az group exists --name $DefaultGroup "
    $calls | Should -Match "/resourceGroups/$DefaultGroup/.*/runbooks/maester-runbook/content\?"
    $calls | Should -Not -Match 'preprovision wizard|env set|--method (DELETE|PUT|POST|PATCH)'
  }

  It 'continues fresh provisioning when the group resolved before the wizard does not exist' {
    $scenario = New-UpgradePreProvisionScenario
    foreach ($key in @('AZURE_RESOURCE_GROUP', 'AUTOMATION_OWNED_ACCOUNT_ID', 'AUTOMATION_OWNED_PRINCIPAL_ID', 'AUTOMATION_OWNED_JOB_SCHEDULE_ID')) {
      $scenario.Values.Remove($key)
    }
    $scenario.GroupExists = 'false'
    $scenario.WizardGroup = 'rg-test-westus'

    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Not -Throw
    $calls = $global:maesterUpgradeCalls -join '|'
    $calls | Should -Match 'az group exists --name rg-test-westus [^|]*\|preprovision wizard'
    $calls | Should -Match 'AUTOMATION_EXISTING_RESOURCES false'
  }

  It 'refuses to overwrite a retained 2.2.0/Pester runtime or a runtime consumed by another runbook' -ForEach @(
    @{ Case = 'pester'; Pattern = '*retainedRuntimeProtected*' }
    @{ Case = 'maester-220'; Pattern = '*retainedRuntimeProtected*' }
    @{ Case = 'other-consumer'; Pattern = '*runtimeConsumerConflict*' }
    @{ Case = 'unmigrated-bound'; Pattern = '*scheduledRunbookPublicationBlocked*' }
  ) {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.Values.AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester-300'
    $scenario.Values.AUTOMATION_MIGRATE_MAESTER_300 = 'true'
    $scenario.Responses.runtimeEnvironments.value = @([pscustomobject]@{ name = 'PowerShell-76-Maester-300' })
    switch ($Case) {
      'pester' {
        $scenario.Responses.packages.value = @([pscustomobject]@{ name = 'Pester'; properties = [pscustomobject]@{ version = '5.7.1' } })
      }
      'maester-220' {
        $scenario.Responses.packages.value = @([pscustomobject]@{ name = 'Maester'; properties = [pscustomobject]@{ version = '2.2.0' } })
      }
      'other-consumer' {
        $scenario.Responses.runbooks.value += [pscustomobject]@{
          id = "$script:upgradeAccountId/runbooks/other-runbook"; name = 'other-runbook'
          type = 'Microsoft.Automation/automationAccounts/runbooks'
          properties = [pscustomobject]@{ state = 'Published'; runbookType = 'PowerShell'; runtimeEnvironment = 'PowerShell-76-Maester-300' }
        }
      }
      'unmigrated-bound' {
        $scenario.PublishedContent = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures/Invoke-MaesterAutomationRunbook-2.2.0.ps1') -Raw
        $scenario.Responses.runbooks.value[0].properties['runtimeEnvironment'] = 'PowerShell-76-Maester-300'
      }
    }
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw $Pattern
    ($global:maesterUpgradeCalls -join '|') | Should -Not -Match 'env set|DELETE|--method PUT'
  }
}

Describe 'Default preprovision Automation account quota inventory' {
  It 'counts across groups and pages even with conflicting CLI default group and location' {
    $scenario = New-UpgradePreProvisionScenario
    # Model resource list with configured defaults for rg-default and eastus.
    $scenario.LegacyQuotaJson = @'
[{"id":"/subscriptions/sub-test/resourceGroups/rg-default/providers/Microsoft.Automation/automationAccounts/aa-east","type":"Microsoft.Automation/automationAccounts","location":"eastus"}]
'@
    $scenario.QuotaPage = ConvertTo-Json -Depth 5 -InputObject @{
      value = @(
        @{ id = $script:upgradeAccountId; type = 'Microsoft.Automation/AutomationAccounts'; location = 'westus' }
        @{ id = '/subscriptions/sub-test/resourceGroups/rg-default/providers/Microsoft.Automation/automationAccounts/aa-east'; type = 'Microsoft.Automation/automationAccounts'; location = 'eastus' }
      )
      nextLink = $script:quotaNextLink
    }
    $scenario.QuotaNextPage = @'
{"value":[{"id":"/subscriptions/sub-test/resourceGroups/rg-other/providers/Microsoft.Automation/automationAccounts/aa-other","type":"Microsoft.Automation/automationAccounts","location":"WestUS"}]}
'@
    $output = Invoke-UpgradePreProvision -Scenario $scenario 6>&1 | Out-String
    $output | Should -Match 'Found 2 existing Automation Account'
    $global:maesterUpgradeCalls | Should -Contain 'az group exists --name rg-test --subscription sub-test -o tsv'
    $global:maesterUpgradeCalls | Should -Contain "az rest --method GET --uri $script:quotaUri --subscription sub-test -o json --only-show-errors"
    $global:maesterUpgradeCalls | Should -Contain "az rest --method GET --uri $script:quotaNextLink --subscription sub-test -o json --only-show-errors"
    ($global:maesterUpgradeCalls -join "`n") | Should -Not -Match 'az (automation account|resource) list'
  }

  It 'accepts an empty array as a verified zero count' {
    $output = Invoke-UpgradePreProvision -Scenario (New-UpgradePreProvisionScenario) 6>&1 | Out-String
    $output | Should -Match 'Found 0 existing Automation Account'
  }

  It 'warns at the published enterprise default without assuming the actual subscription quota' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.QuotaJson = ConvertTo-Json -InputObject @(1..10 | ForEach-Object {
      @{ id = "/subscriptions/sub-test/resourceGroups/rg-other/providers/Microsoft.Automation/automationAccounts/aa-$_"; type = 'Microsoft.Automation/automationAccounts'; location = 'westus' }
    })
    $output = Invoke-UpgradePreProvision -Scenario $scenario 3>&1 6>&1 | Out-String
    $output | Should -Match 'published Enterprise/CSP default is 10'
    $output | Should -Match 'Found 10 existing Automation Account'
  }

  It 'rejects <Label> inventory instead of treating it as an account count' -ForEach @(
    @{ Label = 'failed CLI'; Json = '[]'; ExitCode = 2; ErrorPattern = '*Could not read*' }
    @{ Label = 'missing output'; Json = ''; ExitCode = 0; ErrorPattern = '*Could not read*' }
    @{ Label = 'malformed JSON'; Json = '['; ExitCode = 0; ErrorPattern = '*did not contain a value array*' }
    @{ Label = 'non-array value'; Json = '{}'; ExitCode = 0; ErrorPattern = '*did not contain a value array*' }
    @{ Label = 'null row'; Json = '[null]'; ExitCode = 0; ErrorPattern = '*unexpected resource*' }
    @{ Label = 'missing ID'; Json = '[{"type":"Microsoft.Automation/automationAccounts","location":"westus"}]'; ExitCode = 0; ErrorPattern = '*unexpected resource*' }
    @{ Label = 'another subscription'; Json = '[{"id":"/subscriptions/sub-other/resourceGroups/rg-test/providers/Microsoft.Automation/automationAccounts/aa-other","type":"Microsoft.Automation/automationAccounts","location":"westus"}]'; ExitCode = 0; ErrorPattern = '*unexpected resource*' }
    @{ Label = 'ID without a group'; Json = '[{"id":"/subscriptions/sub-test/providers/Microsoft.Automation/automationAccounts/aa-other","type":"Microsoft.Automation/automationAccounts","location":"westus"}]'; ExitCode = 0; ErrorPattern = '*unexpected resource*' }
    @{ Label = 'empty type array'; Json = '[{"id":"/subscriptions/sub-test/resourceGroups/rg-test/providers/Microsoft.Automation/automationAccounts/aa-test","type":[],"location":"westus"}]'; ExitCode = 0; ErrorPattern = '*unexpected resource*' }
    @{ Label = 'singleton type array'; Json = '[{"id":"/subscriptions/sub-test/resourceGroups/rg-test/providers/Microsoft.Automation/automationAccounts/aa-test","type":["Microsoft.Automation/automationAccounts"],"location":"westus"}]'; ExitCode = 0; ErrorPattern = '*unexpected resource*' }
    @{ Label = 'unrelated type'; Json = '[{"id":"/subscriptions/sub-test/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/st-other","type":"Microsoft.Storage/storageAccounts","location":"westus"}]'; ExitCode = 0; ErrorPattern = '*unexpected resource*' }
  ) {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.QuotaJson = $Json
    $scenario.QuotaExit = $ExitCode
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw $ErrorPattern
  }

  It 'rejects a <Label> continuation before any further quota request' -ForEach @(
    @{ Label = 'foreign host'; Replace = 'management.azure.com'; With = 'other.example.invalid' }
    @{ Label = 'foreign subscription'; Replace = '/sub-test/'; With = '/sub-other/' }
    @{ Label = 'group-scoped'; Replace = '/providers/'; With = '/resourceGroups/rg-default/providers/' }
    @{ Label = 'downgraded scheme'; Replace = 'https:'; With = 'http:' }
    @{ Label = 'nonstandard port'; Replace = ':443/'; With = ':444/' }
    @{ Label = 'embedded credentials'; Replace = 'management.azure.com'; With = 'user@management.azure.com' }
    @{ Label = 'extra query filter'; Replace = '$skip=100'; With = '$skip=100&location=eastus' }
    @{ Label = 'changed API version'; Replace = '2024-10-23'; With = '2020-01-01' }
  ) {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.QuotaPage = ConvertTo-Json -InputObject @{ value = @(); nextLink = $script:quotaNextLink.Replace($Replace, $With) }
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*invalid continuation*'
    @($global:maesterUpgradeCalls | Where-Object { $_ -like '*--only-show-errors' }).Count | Should -Be 1
  }

  It 'rejects a repeated continuation without requesting the same page twice' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.QuotaPage = ConvertTo-Json -InputObject @{ value = @(); nextLink = $script:quotaNextLink }
    $scenario.QuotaNextPage = $scenario.QuotaPage
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*repeated continuation*'
    @($global:maesterUpgradeCalls | Where-Object { $_ -like '*--only-show-errors' }).Count | Should -Be 2
  }

  It 'does not report a partial count when a continuation read fails' {
    $scenario = New-UpgradePreProvisionScenario
    $scenario.QuotaPage = '{"value":[{"id":"/subscriptions/sub-test/resourceGroups/rg-test/providers/Microsoft.Automation/automationAccounts/aa-test","type":"Microsoft.Automation/automationAccounts","location":"westus"}],"nextLink":"' + $script:quotaNextLink + '"}'
    $scenario.QuotaNextExit = 2
    { Invoke-UpgradePreProvision -Scenario $scenario } | Should -Throw '*Could not read*'
  }
}

Describe 'Preservation contract CI coverage' {
  It 'requires a pinned Bicep executable before running repository tests' {
    $workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../.github/workflows/validate.yml') -Raw
    $workflow | Should -Match 'az bicep install --version v0\.42\.1'
    $workflow | Should -Match 'BICEP_EXE=\$bicepPath'
    $workflow.IndexOf('az bicep install') | Should -BeLessThan $workflow.IndexOf('Invoke-Pester')
    $workflow | Should -Match 'if \(\$LASTEXITCODE -ne 0\)'
  }
}

Describe 'Compiled ARM preservation branches' {
  BeforeAll {
    # CI may run only the portable PowerShell contracts. Set BICEP_EXE to make
    # compiled contracts mandatory, or put the Bicep CLI on PATH to enable them.
    $script:upgradeBicep = $env:BICEP_EXE
    if (-not $script:upgradeBicep) { $script:upgradeBicep = (Get-Command bicep -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    if (-not $script:upgradeBicep -and $env:GITHUB_ACTIONS -eq 'true') {
      throw 'Bicep CLI is required for compiled ARM preservation contracts in CI.'
    }
    if ($script:upgradeBicep) {
      $output = Join-Path $TestDrive 'upgrade-main.json'
      & $script:upgradeBicep build (Join-Path $PSScriptRoot '../infra/main.bicep') --outfile $output
      if ($LASTEXITCODE -ne 0) { throw 'Bicep compilation failed.' }
      $script:upgradeTemplate = Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
    }

    function Split-UpgradeArmArguments {
      param([string]$Text)
      if ([string]::IsNullOrWhiteSpace($Text)) { return }
      $depth = 0; $quoted = $false; $start = 0
      for ($i = 0; $i -lt $Text.Length; $i++) {
        $character = $Text[$i]
        if ($character -eq "'") {
          if ($quoted -and $i + 1 -lt $Text.Length -and $Text[$i + 1] -eq "'") { $i++; continue }
          $quoted = -not $quoted
        }
        elseif (-not $quoted) {
          if ($character -eq '(') { $depth++ }
          elseif ($character -eq ')') { $depth-- }
          elseif ($character -eq ',' -and $depth -eq 0) { $Text.Substring($start, $i - $start).Trim(); $start = $i + 1 }
        }
      }
      if ($quoted -or $depth -ne 0) { throw 'Unbalanced compiled ARM expression.' }
      $Text.Substring($start).Trim()
    }

    function Resolve-UpgradeArmExpression {
      param($Expression, [hashtable]$Parameters)
      # Deliberately restricted to the emitted conditions and scalar bindings.
      # Unknown functions fail closed; this does not emulate an ARM deployment.
      if ($Expression -isnot [string]) { return $Expression }
      $text = $Expression.Trim()
      if ($text.StartsWith('[') -and $text.EndsWith(']')) { $text = $text.Substring(1, $text.Length - 2) }
      if ($text -match "^'(?:[^']|'')*'$") { return $text.Substring(1, $text.Length - 2).Replace("''", "'") }
      if ($text -match "^variables\('(?<variableName>[^']+)'\)(?<propertyPath>(?:\.[a-zA-Z][a-zA-Z0-9]*)+)$") {
        $value = Resolve-UpgradeArmExpression -Expression "variables('$($Matches.variableName)')" -Parameters $Parameters
        $propertyPath = $Matches.propertyPath
        foreach ($name in $propertyPath.TrimStart('.').Split('.')) {
          if ($value -is [Collections.IDictionary]) {
            if (-not $value.Contains($name)) { throw "Missing compiled ARM property: $name" }
            $value = $value[$name]
          }
          else {
            if (-not $value.PSObject.Properties[$name]) { throw "Missing compiled ARM property: $name" }
            $value = $value.$name
          }
        }
        return $value
      }
      if ($text -notmatch '^(?<name>[a-zA-Z]+)\((?<arguments>.*)\)$') { throw "Unsupported compiled ARM expression: $text" }
      $functionName = $Matches.name
      $arguments = @(Split-UpgradeArmArguments -Text $Matches.arguments)
      if ($functionName -eq 'if') {
        $branch = if (Resolve-UpgradeArmExpression -Expression $arguments[0] -Parameters $Parameters) { 1 } else { 2 }
        return Resolve-UpgradeArmExpression -Expression $arguments[$branch] -Parameters $Parameters
      }
      $values = @($arguments | ForEach-Object { Resolve-UpgradeArmExpression -Expression $_ -Parameters $Parameters })
      switch ($functionName) {
        'true' { return $true }
        'false' { return $false }
        'null' { return $null }
        'json' { return ConvertFrom-Json -InputObject $values[0] -AsHashtable }
        'contains' { return $values[0].Contains([string]$values[1]) }
        'tryGet' {
          $value = $values[0]
          foreach ($key in $values[1..($values.Count - 1)]) {
            if ($null -eq $value -or -not $value.Contains([string]$key)) { return $null }
            $value = $value[[string]$key]
          }
          return $value
        }
        'parameters' {
          if (-not $Parameters.ContainsKey([string]$values[0])) { throw "Missing test parameter: $($values[0])" }
          return $Parameters[[string]$values[0]]
        }
        'variables' {
          $value = $script:upgradeTemplate.variables.([string]$values[0])
          if ($value -is [string] -and $value.StartsWith('[')) { return Resolve-UpgradeArmExpression -Expression $value -Parameters $Parameters }
          return $value
        }
        'equals' { return [object]::Equals($values[0], $values[1]) }
        'toLower' { return ([string]$values[0]).ToLowerInvariant() }
        'format' { return [string]::Format([Globalization.CultureInfo]::InvariantCulture, [string]$values[0], [object[]]@($values | Select-Object -Skip 1)) }
        'not' { return -not [bool]$values[0] }
        'and' { return @($values | Where-Object { -not [bool]$_ }).Count -eq 0 }
        'or' { return @($values | Where-Object { [bool]$_ }).Count -gt 0 }
        'createObject' {
          $result = @{}
          for ($i = 0; $i -lt $values.Count; $i += 2) { $result[[string]$values[$i]] = $values[$i + 1] }
          return $result
        }
        'union' {
          $result = @{}
          foreach ($value in $values) { foreach ($key in $value.Keys) { $result[$key] = $value[$key] } }
          return $result
        }
        default { throw "Unsupported compiled ARM function: $functionName" }
      }
    }

    function Get-UpgradeArmParameters {
      param([string]$Existing = 'true', [string]$Preserve = 'true', [string]$RuntimeName = 'PowerShell-76-Maester')
      @{
        existingAutomationResourcesOption = $Existing; preserveUpgradeAccessOption = $Preserve; location = 'eastus2'
        automationRuntimeEnvironmentName = $RuntimeName
        includeWebAppOption = 'true'; includeExchangeOption = 'true'; includeTeamsOption = 'true'; enableResourceLocks = $true
        environmentName = 'test'
      }
    }

    function Get-ActiveUpgradeResources {
      param([hashtable]$Parameters)
      @($script:upgradeTemplate.resources | Where-Object {
        -not $_.PSObject.Properties['condition'] -or (Resolve-UpgradeArmExpression -Expression $_.condition -Parameters $Parameters)
      })
    }
  }

  BeforeEach {
    if (-not $script:upgradeBicep) { Set-ItResult -Skipped -Because 'Bicep CLI not available. Set BICEP_EXE to require compiled ARM checks.' }
  }

  It 'constrains both omission flags to true or false with safe fresh defaults' {
    foreach ($name in @('existingAutomationResourcesOption', 'preserveUpgradeAccessOption')) {
      $parameter = $script:upgradeTemplate.parameters.$name
      $parameter.type | Should -Be 'string'
      $parameter.defaultValue | Should -Be 'false'
      $parameter.allowedValues | Should -Be @('true', 'false')
    }
  }

  It 'selects the intended resource branches with existing=<Existing>, preserve=<Preserve>' -ForEach @(
    @{ Existing = 'false'; Preserve = 'false'; ScheduleCount = 1; RunbookCount = 1 }
    @{ Existing = 'true'; Preserve = 'false'; ScheduleCount = 0; RunbookCount = 0 }
    @{ Existing = 'true'; Preserve = 'true'; ScheduleCount = 0; RunbookCount = 0 }
    @{ Existing = 'false'; Preserve = 'true'; ScheduleCount = 0; RunbookCount = 0 }
  ) {
    $active = @(Get-ActiveUpgradeResources -Parameters (Get-UpgradeArmParameters -Existing $Existing -Preserve $Preserve))
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/schedules').Count | Should -Be $ScheduleCount
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/jobSchedules').Count | Should -Be 0
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runtimeEnvironments').Count | Should -Be 1
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runtimeEnvironments/packages').Count | Should -Be 9
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runbooks').Count | Should -Be $RunbookCount
    if ($Preserve -eq 'true') {
      $active.Count | Should -Be 10
      @($active | Where-Object type -NotIn @(
        'Microsoft.Automation/automationAccounts/runtimeEnvironments', 'Microsoft.Automation/automationAccounts/runtimeEnvironments/packages'
      )).Count | Should -Be 0
    }
    else {
      foreach ($type in @('Microsoft.Automation/automationAccounts', 'Microsoft.Storage/storageAccounts', 'Microsoft.Storage/storageAccounts/blobServices',
          'Microsoft.Storage/storageAccounts/blobServices/containers', 'Microsoft.Storage/storageAccounts/managementPolicies',
          'Microsoft.Authorization/roleAssignments', 'Microsoft.Authorization/locks', 'Microsoft.Automation/automationAccounts/variables', 'Microsoft.Resources/deployments')) {
        @($active | Where-Object type -EQ $type).Count | Should -BeGreaterThan 0
      }
    }
  }

  It 'emits no existing runbook, schedule or association writes with existing=<Existing>, preserve=<Preserve>' -ForEach @(
    @{ Existing = 'true'; Preserve = 'false' }, @{ Existing = 'true'; Preserve = 'true' }, @{ Existing = 'false'; Preserve = 'true' }
  ) {
    $active = @(Get-ActiveUpgradeResources -Parameters (Get-UpgradeArmParameters -Existing $Existing -Preserve $Preserve))
    foreach ($type in @('Microsoft.Automation/automationAccounts/runbooks', 'Microsoft.Automation/automationAccounts/schedules', 'Microsoft.Automation/automationAccounts/jobSchedules')) {
      @($active | Where-Object type -EQ $type).Count | Should -Be 0
    }
  }

  It 'parses the actual substituted parameter document despite poisonous stale metadata with existing=<Existing>, preserve=<Preserve>' -ForEach @(
    @{ Existing = 'false'; Preserve = 'false'; RunbookCount = 1 }, @{ Existing = 'true'; Preserve = 'false'; RunbookCount = 0 },
    @{ Existing = 'true'; Preserve = 'true'; RunbookCount = 0 }, @{ Existing = 'false'; Preserve = 'true'; RunbookCount = 0 }
  ) {
    $metadata = [ordered]@{
      location = 'West US'; properties = @{ description = "Literal `"quotes`" 'quoted' Δ 😀`nC:\temp\runbook" }
      tags = @{ 'owner "quoted" Δ' = "line one`nline two\path" }
    }
    $values = @{
      AZURE_ENV_NAME = 'test'; INCLUDE_WEB_APP = 'true'; INCLUDE_EXCHANGE = 'true'; INCLUDE_TEAMS = 'true'; INCLUDE_AZURE = 'false'
      AZURE_RBAC_SCOPES = '[]'; MAIL_RECIPIENT = ''; WEB_APP_SKU = 'F1'; AUTOMATION_JOB_SCHEDULE_ID = $script:upgradeJobId
      AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester'
      AUTOMATION_EXISTING_RESOURCES = $Existing; AUTOMATION_UPGRADE_PRESERVE_ACCESS = $Preserve
      AUTOMATION_EXISTING_RUNBOOK_METADATA = ($metadata | ConvertTo-Json -Depth 5 -Compress)
    }
    $template = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../infra/main.parameters.json') -Raw
    $template | Should -Not -Match 'existingRunbookMetadata|AUTOMATION_EXISTING_RUNBOOK_METADATA'
    @($script:upgradeTemplate.parameters.PSObject.Properties.Name) | Should -Not -Contain 'existingRunbookMetadataJson'
    # azd substitutes values into the JSON text before parsing the parameter document.
    # Reintroducing the old metadata placeholder must break this real document parse.
    $substituted = [regex]::Replace($template, '\$\{(?<name>[^}]+)\}', {
      param($match)
      $name = $match.Groups['name'].Value
      if (-not $values.ContainsKey($name)) { throw "Missing substitution value: $name" }
      [string]$values[$name]
    })
    $document = $substituted | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $document.parameters.ContainsKey('existingRunbookMetadataJson') | Should -BeFalse
    $parameters = @{ location = 'eastus2'; enableResourceLocks = $true }
    foreach ($name in $document.parameters.Keys) { $parameters[$name] = $document.parameters[$name].value }
    $active = @(Get-ActiveUpgradeResources -Parameters $parameters)
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runbooks').Count | Should -Be $RunbookCount
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/schedules').Count | Should -Be $RunbookCount
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/jobSchedules').Count | Should -Be 0
  }

  It 'exposes scalar runtime binding outputs from the declared runtime resource while retaining ARM 1.0' {
    $nameOutput = $script:upgradeTemplate.outputs.automationRuntimeEnvironmentName
    $versionOutput = $script:upgradeTemplate.outputs.automationRuntimeEnvironmentVersion
    $nameOutput.type | Should -Be 'string'
    $versionOutput.type | Should -Be 'string'
    (Resolve-UpgradeArmExpression -Expression $nameOutput.value -Parameters (Get-UpgradeArmParameters)) |
      Should -BeExactly (Resolve-UpgradeArmExpression -Expression $script:upgradeTemplate.variables.runtimeEnvironmentName -Parameters (Get-UpgradeArmParameters))
    $versionOutput.value | Should -BeExactly "[reference(resourceId('Microsoft.Automation/automationAccounts/runtimeEnvironments', variables('automationAccountName'), variables('runtimeEnvironmentName')), '2024-10-23').runtime.version]"
    ($script:upgradeTemplate.resources -is [array]) | Should -BeTrue
    if ($script:upgradeTemplate.PSObject.Properties['languageVersion']) { $script:upgradeTemplate.languageVersion | Should -Be '1.0' }
  }

  It 'keeps optional packages disabled in bounded mode when their options are false' {
    $parameters = Get-UpgradeArmParameters
    $parameters.includeExchangeOption = 'false'; $parameters.includeTeamsOption = 'false'
    $active = @(Get-ActiveUpgradeResources -Parameters $parameters)
    $active.Count | Should -Be 8
    @($active | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runtimeEnvironments/packages').Count | Should -Be 7
    @($active | Where-Object { $_.name -match "'ExchangeOnlineManagement'|'MicrosoftTeams'" }).Count | Should -Be 0
  }

  It 'targets only the selected runtime and its packages in bounded mode, leaving the old name unaddressed' {
    $parameters = Get-UpgradeArmParameters
    $parameters.automationRuntimeEnvironmentName = 'PowerShell-76-Maester-230'
    $active = @(Get-ActiveUpgradeResources -Parameters $parameters)
    $active.Count | Should -Be 10
    foreach ($resource in $active) {
      $name = Resolve-UpgradeArmExpression -Expression $resource.name -Parameters $parameters
      $name | Should -Match '^aa-test/PowerShell-76-Maester-230(/[^/]+)?$'
      $name | Should -Not -Match '^aa-test/PowerShell-76-Maester(/|$)'
    }
    (Resolve-UpgradeArmExpression -Expression $script:upgradeTemplate.outputs.automationRuntimeEnvironmentName.value -Parameters $parameters) | Should -BeExactly 'PowerShell-76-Maester-230'
  }

  It 'binds a fresh runbook to the selected runtime rather than the default rollback name' {
    $parameters = Get-UpgradeArmParameters -Existing 'false' -Preserve 'false'
    $parameters.automationRuntimeEnvironmentName = 'PowerShell-76-Maester-230'
    $runbook = @($script:upgradeTemplate.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runbooks')[0]
    (Resolve-UpgradeArmExpression -Expression $runbook.properties.runtimeEnvironment -Parameters $parameters) | Should -BeExactly 'PowerShell-76-Maester-230'
  }

  It 'retains the pinned seed content and logging defaults only for fresh resources' {
    $runbook = @($script:upgradeTemplate.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runbooks')[0]
    $parameters = Get-UpgradeArmParameters -Existing 'false' -Preserve 'false'
    $properties = $runbook.properties
    $properties.runbookType | Should -BeExactly 'PowerShell'
    (Resolve-UpgradeArmExpression -Expression $properties.runtimeEnvironment -Parameters $parameters) |
      Should -BeExactly (Resolve-UpgradeArmExpression -Expression $script:upgradeTemplate.variables.runtimeEnvironmentName -Parameters $parameters)
    $properties.publishContentLink.uri | Should -Match '^https://raw\.githubusercontent\.com/maester365/maester/[a-f0-9]{40}/powershell/public/Invoke-Maester\.ps1$'
    $properties.publishContentLink.contentHash.algorithm | Should -Be 'sha256'
    $properties.publishContentLink.contentHash.value | Should -Match '^[A-F0-9]{64}$'
    $properties.logProgress | Should -BeTrue
    $properties.logVerbose | Should -BeFalse
    $properties.description | Should -BeExactly 'Runbook to execute Maester report workflow'
    @($properties.PSObject.Properties.Name) | Should -Not -Contain 'logActivityTrace'
    (Resolve-UpgradeArmExpression -Expression $runbook.location -Parameters $parameters) | Should -BeExactly 'eastus2'
    @($runbook.PSObject.Properties.Name) | Should -Not -Contain 'tags'
  }

  It 'keeps fresh schedule defaults and dependencies without emitting an association' {
    $schedule = @($script:upgradeTemplate.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/schedules')[0]
    $schedule.properties.frequency | Should -Be 'Week'
    $schedule.properties.interval | Should -Be 1
    $schedule.properties.timeZone | Should -Be 'UTC'
    $schedule.properties.advancedSchedule.weekDays | Should -Be @('Sunday')
    $schedule.properties.startTime | Should -Be "[dateTimeAdd(parameters('deploymentTimestamp'), 'P7D')]"
    ($schedule.dependsOn -join '|') | Should -Match "resourceId\('Microsoft.Automation/automationAccounts',"
    $runtime = @($script:upgradeTemplate.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runtimeEnvironments')[0]
    ($runtime.dependsOn -join '|') | Should -Match "resourceId\('Microsoft.Automation/automationAccounts',"
    foreach ($package in @($script:upgradeTemplate.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runtimeEnvironments/packages')) {
      ($package.dependsOn -join '|') | Should -Match "resourceId\('Microsoft.Automation/automationAccounts/runtimeEnvironments',"
    }
    $runbook = @($script:upgradeTemplate.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runbooks')[0]
    @($runbook.dependsOn | Where-Object { $_ -match "resourceId\('Microsoft.Automation/automationAccounts/runtimeEnvironments/packages'," }).Count | Should -Be 9
    @($script:upgradeTemplate.resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/jobSchedules').Count | Should -Be 0
  }
}
