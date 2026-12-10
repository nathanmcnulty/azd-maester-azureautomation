BeforeAll {
  # Stubs keep the tests offline even on hosts with the real CLIs installed.
  function az { throw 'Unexpected Azure CLI invocation.' }
  function azd { throw 'Unexpected Azure Developer CLI invocation.' }
  $script:approve = Join-Path $PSScriptRoot '../scripts/Approve-JobScheduleReplacement.ps1'
  $script:review = Join-Path $PSScriptRoot '../scripts/Review-JobScheduleReplacement.ps1'
  function Copy-TestSnapshot {
    param($Value)
    $Value | ConvertTo-Json -Depth 20 | ConvertFrom-Json
  }
  function Invoke-ReplacementReview {
    $fixture.Evidence | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $fixture.Input
    & $script:review -EvidencePath $fixture.Input -RollbackSourcePath $fixture.Source -JournalPath $fixture.Journal
  }
}

Describe 'Offline job schedule replacement review' {
  BeforeEach {
    $subscription = 'aaaaaaaa-1111-4111-8111-111111111111'
    $tenant = 'bbbbbbbb-1111-4111-8111-111111111111'
    $accountId = "/subscriptions/$subscription/resourceGroups/rg/providers/Microsoft.Automation/automationAccounts/aa-test"
    $principal = '3697618c-8338-40af-ac92-247cfb97e05f'
    $old = '62866a78-f8c2-44f4-9d9f-f7955745daa9'
    $new = '7275e67e-5a2e-48c9-b23b-1239970728b9'
    $account = @{
      id = $accountId; name = 'aa-test'; type = 'Microsoft.Automation/automationAccounts'
      identity = @{ principalId = $principal; tenantId = $tenant; type = 'SystemAssigned' }
      tags = @{ workload = 'maester'; solution = 'automation-account'; environment = 'test'; managedBy = 'azd' }
    }
    $runbook = @{
      id = "$accountId/runbooks/maester-runbook"; name = 'maester-runbook'
      type = 'Microsoft.Automation/automationAccounts/runbooks'
      properties = @{ runbookType = 'PowerShell'; state = 'Published'; runtimeEnvironment = 'PowerShell-76-Maester' }
    }
    $schedule = @{
      id = "$accountId/schedules/maester-weekly-sunday"; name = 'maester-weekly-sunday'
      type = 'Microsoft.Automation/automationAccounts/schedules'
      properties = @{ isEnabled = $true; frequency = 'Week'; interval = 1; nextRun = '2026-12-13T10:34:00Z' }
    }
    $original = Copy-TestSnapshot @{
      id = "$accountId/jobSchedules/$old"
      properties = @{
        jobScheduleId = $old; schedule = @{ name = 'maester-weekly-sunday' }
        runbook = @{ name = 'maester-runbook' }; runOn = $null; parameters = $null
      }
    }
    $replacement = Copy-TestSnapshot $original
    $replacement.id = "$accountId/jobSchedules/$new"
    $replacement.properties.jobScheduleId = $new
    $replacement.properties.parameters = @{}
    $listed = Copy-TestSnapshot $replacement
    $listed.properties.parameters = $null
    $fixture = @{
      Input = Join-Path $TestDrive 'evidence.json'
      Source = Join-Path $TestDrive 'rollback.ps1'
      Journal = Join-Path $TestDrive ("mapping-{0}.json" -f [guid]::NewGuid())
    }
    Set-Content -LiteralPath $fixture.Source -Value '# retained exact 2.2 artifact'
    $hash = (Get-FileHash -LiteralPath $fixture.Source).Hash.ToLowerInvariant()
    $fixture.Evidence = @{
      accountId = $accountId; principalId = $principal; originalAccount = $account
      currentAccount = Copy-TestSnapshot $account
      originalAssociation = $original; replacementAssociation = $replacement
      currentAssociationInventory = @{ value = @($listed) }
      originalLookup = @{ resourceId = $original.id; status = 404 }
      originalSchedule = $schedule; currentSchedule = Copy-TestSnapshot $schedule
      originalRunbook = $runbook; currentRunbook = Copy-TestSnapshot $runbook
      originalPublishedSha256 = $hash; currentPublishedSha256 = $hash
    }
  }

  It 'journals a single exact equivalent mapping for operator review and preserves the original journal' {
    $mapping = Invoke-ReplacementReview
    $mapping.disposition | Should -BeExactly 'OperatorReviewRequired'
    $mapping.originalAssociationId | Should -BeExactly $old
    $mapping.replacementAssociationId | Should -BeExactly $new
    $journal = Get-Content -Raw -LiteralPath $fixture.Journal
    ($journal | ConvertFrom-Json).evidenceSha256 | Should -BeExactly (Get-FileHash $fixture.Input).Hash.ToLowerInvariant()
    { Invoke-ReplacementReview } | Should -Throw
    Get-Content -Raw -LiteralPath $fixture.Journal | Should -BeExactly $journal
  }

  It 'rejects <Problem> without journaling a mapping' -ForEach @(
    @{ Problem = '403 on original'; Mutate = { $fixture.Evidence.originalLookup.status = 403 } },
    @{ Problem = 'a 404 for a different resource'; Mutate = { $fixture.Evidence.originalLookup.resourceId += '-other' } },
    @{ Problem = 'an original association still in inventory'; Mutate = { $fixture.Evidence.currentAssociationInventory.value += $original } },
    @{ Problem = 'a second association sharing the schedule'; Mutate = {
      $other = Copy-TestSnapshot $original
      $other.properties.runbook.name = 'another-runbook'
      $fixture.Evidence.currentAssociationInventory.value += $other
    } },
    @{ Problem = 'truncated inventory'; Mutate = { $fixture.Evidence.currentAssociationInventory.nextLink = 'more' } },
    @{ Problem = 'changed linkage'; Mutate = { $fixture.Evidence.replacementAssociation.properties.runbook.name = 'different-runbook' } },
    @{ Problem = 'changed worker'; Mutate = { $fixture.Evidence.replacementAssociation.properties.runOn = 'another-worker' } },
    @{ Problem = 'changed parameters in inventory'; Mutate = { $listed.properties.parameters = @{ Mode = 'different' } } },
    @{ Problem = 'changed timestamp parameter text for the same instant'; Mutate = {
      $original.properties.parameters = @{ Since = '2026-12-13T10:34:00+00:00' }
      $replacement.properties.parameters = @{ Since = '2026-12-13T11:34:00+01:00' }
      $listed.properties.parameters = $replacement.properties.parameters
    } },
    @{ Problem = 'changed principal'; Mutate = { $fixture.Evidence.currentAccount.identity.principalId = $new } },
    @{ Problem = 'changed schedule'; Mutate = { $fixture.Evidence.currentSchedule.properties.isEnabled = $false } },
    @{ Problem = 'unrestored binding'; Mutate = { $fixture.Evidence.currentRunbook.properties.runtimeEnvironment = 'PowerShell-76-Maester-300' } },
    @{ Problem = 'corrupt rollback bytes'; Mutate = { Add-Content -LiteralPath $fixture.Source -Value '# changed' } },
    @{ Problem = 'wrong restored published digest'; Mutate = { $fixture.Evidence.currentPublishedSha256 = 'wrong' } }
  ) {
    & $Mutate
    { Invoke-ReplacementReview } | Should -Throw
    Test-Path -LiteralPath $fixture.Journal | Should -BeFalse
  }

  Context 'Explicit approval with fresh ARM checks' {
    BeforeEach {
      $null = Invoke-ReplacementReview
      $project = New-Item -ItemType Directory -Path (Join-Path $TestDrive ("project-" + [guid]::NewGuid()))
      Set-Content -LiteralPath (Join-Path $project.FullName 'azure.yaml') -Value 'name: maester-test'
      Push-Location -LiteralPath $project.FullName
      $global:MaesterReplacementTest = @{ Config = '{}'; Writes = 0; Interrupt = '' }
      $global:MaesterReplacementTest.LocalValues = @{
        AZURE_ENV_NAME = 'test'; AZURE_SUBSCRIPTION_ID = $subscription; AZURE_TENANT_ID = $tenant; AZURE_RESOURCE_GROUP = 'rg'
        automationAccountName = 'aa-test'; automationPrincipalId = $principal
        AUTOMATION_OWNED_ACCOUNT_ID = $accountId; AUTOMATION_OWNED_PRINCIPAL_ID = $principal
        AUTOMATION_OWNED_JOB_SCHEDULE_ID = $old; AUTOMATION_JOB_SCHEDULE_ID = $old
        STORAGE_ACCOUNT_NAME = 'stunchanged'
      }
      $global:MaesterReplacementTest.FixtureTarget = @{ Subscription = $subscription; Tenant = $tenant; Old = $old; New = $new; AccountId = $accountId }
      $global:MaesterReplacementTest.Archive = Join-Path $TestDrive "original-receipt-$([guid]::NewGuid()).json"
      $approveArguments = @{
        EnvironmentName = 'test'; SubscriptionId = $subscription; TenantId = $tenant; ResourceGroupName = 'rg'
        EvidencePath = $fixture.Input; RollbackSourcePath = $fixture.Source; JournalPath = $fixture.Journal
        ApprovedJournalSha256 = (Get-FileHash -LiteralPath $fixture.Journal).Hash
        OriginalReceiptArchivePath = $global:MaesterReplacementTest.Archive; ApproveExternalAssociationIdReplacement = $true; Confirm = $false
      }
      $paths = @{
        $accountId = $fixture.Evidence.currentAccount
        "$accountId/jobSchedules/$new" = $fixture.Evidence.replacementAssociation
        "$accountId/jobSchedules" = $fixture.Evidence.currentAssociationInventory
        "$accountId/schedules/maester-weekly-sunday" = $fixture.Evidence.currentSchedule
        "$accountId/runbooks/maester-runbook" = $fixture.Evidence.currentRunbook
      }
      $global:MaesterReplacementTest.Arm = @{ Paths = $paths; Calls = 0; OldStatuses = @(404, 404); ChangedSecondRead = $false; ChangeAzDReceipt = $false; ConfigureRemote = $false }
      $global:MaesterReplacementTest.Source = $fixture.Source
      $global:MaesterReplacementTest.Ambient = @{}
      foreach ($key in @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_RESOURCE_GROUP',
          'AUTOMATION_ADOPT_SOLUTION_TAG', 'AUTOMATION_UPGRADE_PRESERVE_ACCESS')) {
        $global:MaesterReplacementTest.Ambient[$key] = [Environment]::GetEnvironmentVariable($key)
        Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue
      }
      Mock az {
        $global:LASTEXITCODE = 0
        if (($args -join ' ') -cne "account get-access-token --subscription $($global:MaesterReplacementTest.FixtureTarget.Subscription) --resource https://management.azure.com/ --output json") {
          throw 'Unexpected token command.'
        }
        @{ subscription = $global:MaesterReplacementTest.FixtureTarget.Subscription; tenant = $global:MaesterReplacementTest.FixtureTarget.Tenant; accessToken = 'mock' } | ConvertTo-Json
      }
      Mock azd {
        $global:LASTEXITCODE = 0
        switch ($args -join ' ') {
          'config show' { $global:MaesterReplacementTest.Config }
          'env get-values --output json' {
            if ($global:MaesterReplacementTest.Interrupt -eq 'before-readback' -and $global:MaesterReplacementTest.Writes) {
              throw 'Interrupted before readback.'
            }
            $global:MaesterReplacementTest.LocalValues | ConvertTo-Json
          }
          'env get-values -e test --output json' { $global:MaesterReplacementTest.LocalValues | ConvertTo-Json }
          "env set -e test AUTOMATION_OWNED_JOB_SCHEDULE_ID=$($global:MaesterReplacementTest.FixtureTarget.New) AUTOMATION_JOB_SCHEDULE_ID=$($global:MaesterReplacementTest.FixtureTarget.New)" {
            $receipt = Get-Content -Raw -LiteralPath $global:MaesterReplacementTest.Archive | ConvertFrom-Json
            if ($receipt.originalReceipt.AUTOMATION_OWNED_JOB_SCHEDULE_ID -cne $global:MaesterReplacementTest.FixtureTarget.Old) { throw 'Missing original receipt before write.' }
            if ($global:MaesterReplacementTest.Interrupt -eq 'before-write') { throw 'Interrupted after archive creation.' }
            $global:MaesterReplacementTest.Writes++
            $global:MaesterReplacementTest.LocalValues.AUTOMATION_OWNED_JOB_SCHEDULE_ID = $global:MaesterReplacementTest.FixtureTarget.New
            $global:MaesterReplacementTest.LocalValues.AUTOMATION_JOB_SCHEDULE_ID = $global:MaesterReplacementTest.FixtureTarget.New
          }
          default { throw 'Unexpected azd command.' }
        }
      }
      Mock Invoke-WebRequest {
        if ($Method -ne 'Get' -or $Uri.Host -cne 'management.azure.com' -or $MaximumRedirection -ne 0 -or
            $Headers['Cache-Control'] -cne 'no-cache') { throw 'Unexpected ARM request.' }
        $path = $Uri.AbsolutePath
        $round = [int][Math]::Floor($global:MaesterReplacementTest.Arm.Calls / 7)
        $global:MaesterReplacementTest.Arm.Calls++
        if ($global:MaesterReplacementTest.Arm.Paths.ContainsKey($path)) {
          $document = $global:MaesterReplacementTest.Arm.Paths[$path] | ConvertTo-Json -Depth 20
          if ($global:MaesterReplacementTest.Arm.ChangedSecondRead -and $round -eq 1 -and $path -ceq $global:MaesterReplacementTest.FixtureTarget.AccountId) {
            $changed = $document | ConvertFrom-Json
            $changed.tags | Add-Member -NotePropertyName 'drift' -NotePropertyValue 'detected'
            $document = $changed | ConvertTo-Json -Depth 20
          }
          return @{ StatusCode = 200; Content = $document }
        }
        if ($path -ceq "$($global:MaesterReplacementTest.FixtureTarget.AccountId)/runbooks/maester-runbook/content") {
          return @{ StatusCode = 200; RawContentStream = [IO.MemoryStream]::new([IO.File]::ReadAllBytes($global:MaesterReplacementTest.Source)) }
        }
        if ($path -ceq "$($global:MaesterReplacementTest.FixtureTarget.AccountId)/jobSchedules/$($global:MaesterReplacementTest.FixtureTarget.Old)") {
          if ($round -eq 1 -and $global:MaesterReplacementTest.Arm.ChangeAzDReceipt) {
            $global:MaesterReplacementTest.LocalValues.automationPrincipalId = $global:MaesterReplacementTest.FixtureTarget.New
          }
          if ($round -eq 1 -and $global:MaesterReplacementTest.Arm.ConfigureRemote) {
            $global:MaesterReplacementTest.Config = '{"state":{"remote":{"backend":"AzureBlobStorage"}}}'
          }
          return @{ StatusCode = $global:MaesterReplacementTest.Arm.OldStatuses[$round] }
        }
        throw "Unexpected ARM read at '$path'."
      }
    }

    AfterEach {
      Pop-Location
      foreach ($key in $global:MaesterReplacementTest.Ambient.Keys) {
        $value = $global:MaesterReplacementTest.Ambient[$key]
        if ($null -eq $value) { Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue }
        else { Set-Item -LiteralPath "Env:$key" -Value $value }
      }
      Remove-Variable MaesterReplacementTest -Scope Global
    }

    It 'archives the original receipt before updating only the selected azd GUID keys after two matching GET passes' {
      $approved = & $script:approve @approveArguments
      $approved.approvedReplacementAssociationId | Should -BeExactly $new
      $approved.originalReceipt.AUTOMATION_JOB_SCHEDULE_ID | Should -BeExactly $old
      $global:MaesterReplacementTest.LocalValues.AUTOMATION_OWNED_JOB_SCHEDULE_ID | Should -BeExactly $new
      $global:MaesterReplacementTest.LocalValues.AUTOMATION_JOB_SCHEDULE_ID | Should -BeExactly $new
      $global:MaesterReplacementTest.LocalValues.STORAGE_ACCOUNT_NAME | Should -BeExactly 'stunchanged'
      $global:MaesterReplacementTest.Arm.Calls | Should -Be 14
      Should -Invoke Invoke-WebRequest -Exactly 14
      ($approveArguments.ApprovedJournalSha256) | Should -BeExactly (Get-FileHash -LiteralPath $fixture.Journal).Hash
      $global:MaesterReplacementTest.Writes | Should -Be 1
    }

    It 'uses an explicit custom solution tag in preservation mode and rejects a case mismatch' {
      $fixture.Evidence.originalAccount.tags.solution = 'Custom-Solution'
      $fixture.Evidence.currentAccount.tags.solution = 'Custom-Solution'
      $fixture.Journal = Join-Path $TestDrive 'custom-review.json'
      $null = Invoke-ReplacementReview
      $approveArguments.JournalPath = $fixture.Journal
      $approveArguments.ApprovedJournalSha256 = (Get-FileHash -LiteralPath $fixture.Journal).Hash
      $values = $global:MaesterReplacementTest.LocalValues
      $values.AUTOMATION_ADOPT_SOLUTION_TAG = 'custom-solution'
      $values.AUTOMATION_UPGRADE_PRESERVE_ACCESS = 'true'
      { & $script:approve @approveArguments } | Should -Throw '*deployment solution tag*'
      $values.AUTOMATION_ADOPT_SOLUTION_TAG = 'Custom-Solution'
      $approved = & $script:approve @approveArguments
      $approved.approvedReplacementAssociationId | Should -BeExactly $new
      $values.AUTOMATION_ADOPT_SOLUTION_TAG | Should -BeExactly 'Custom-Solution'
      $values.AUTOMATION_UPGRADE_PRESERVE_ACCESS | Should -BeExactly 'true'
    }

    It 'makes no provider reads or receipt changes for WhatIf' {
      & $script:approve @approveArguments -WhatIf
      Should -Invoke Invoke-WebRequest -Exactly 0
      Test-Path -LiteralPath $global:MaesterReplacementTest.Archive | Should -BeFalse
      $global:MaesterReplacementTest.LocalValues.AUTOMATION_OWNED_JOB_SCHEDULE_ID | Should -BeExactly $old
    }

    It 'rejects <Problem> and leaves selected metadata untouched' -ForEach @(
      @{ Problem = 'no explicit external ID approval'; Mutate = { $approveArguments.ApproveExternalAssociationIdReplacement = $false }; Error = '*Explicitly approve*' },
      @{ Problem = 'a journal with a different replacement despite a matching digest'; Mutate = {
        $journal = Get-Content -Raw -LiteralPath $fixture.Journal | ConvertFrom-Json
        $journal.replacementAssociationId = $principal
        $journal | ConvertTo-Json | Set-Content -LiteralPath $fixture.Journal
        $approveArguments.ApprovedJournalSha256 = (Get-FileHash -LiteralPath $fixture.Journal).Hash
      }; Error = '*differs from the verified evidence*' },
      @{ Problem = 'a different approved journal digest'; Mutate = { $approveArguments.ApprovedJournalSha256 = 'f' * 64 }; Error = '*journal SHA-256*' },
      @{ Problem = 'a different selected environment'; Mutate = { $global:MaesterReplacementTest.LocalValues.AZURE_ENV_NAME = 'other' }; Error = '*default azd environment*' },
      @{ Problem = 'a different selected tenant'; Mutate = { $global:MaesterReplacementTest.LocalValues.AZURE_TENANT_ID = $new }; Error = '*AZURE_TENANT_ID*' },
      @{ Problem = 'a different owned receipt'; Mutate = { $global:MaesterReplacementTest.LocalValues.AUTOMATION_OWNED_ACCOUNT_ID = '/unrelated' }; Error = '*AUTOMATION_OWNED_ACCOUNT_ID*' },
      @{ Problem = 'a lingering adoption override'; Mutate = { $global:MaesterReplacementTest.LocalValues.AUTOMATION_ADOPT_JOB_SCHEDULE_ID = $old }; Error = '*no ownership adoption overrides*' },
      @{ Problem = '403 for the original GUID'; Mutate = { $global:MaesterReplacementTest.Arm.OldStatuses[0] = 403 }; Error = '*Received HTTP 403*' },
      @{ Problem = 'a reappearing original GUID'; Mutate = { $global:MaesterReplacementTest.Arm.OldStatuses[1] = 200 }; Error = '*Received HTTP 200*' },
      @{ Problem = 'remote state introduced during provider verification'; Mutate = { $global:MaesterReplacementTest.Arm.ConfigureRemote = $true }; Error = '*effective azd user configuration*' },
      @{ Problem = 'azd target drift during the provider reads'; Mutate = { $global:MaesterReplacementTest.Arm.ChangeAzDReceipt = $true }; Error = '*automationPrincipalId*' },
      @{ Problem = 'provider instability across the two passes'; Mutate = { $global:MaesterReplacementTest.Arm.ChangedSecondRead = $true }; Error = '*fresh ARM reads differ*' },
      @{ Problem = 'a changed worker'; Mutate = { $global:MaesterReplacementTest.Arm.Paths["$accountId/jobSchedules/$new"].properties.runOn = 'different' }; Error = '*worker*' },
      @{ Problem = 'changed parameter text'; Mutate = { $global:MaesterReplacementTest.Arm.Paths["$accountId/jobSchedules/$new"].properties.parameters = @{ Tag = 'different' } }; Error = '*parameters*' },
      @{ Problem = 'an additional association using either endpoint'; Mutate = {
        $global:MaesterReplacementTest.Arm.Paths["$accountId/jobSchedules"].value += $original
      }; Error = '*exactly one replacement*' },
      @{ Problem = 'an incomplete association inventory'; Mutate = { $global:MaesterReplacementTest.Arm.Paths["$accountId/jobSchedules"].nextLink = 'truncated' }; Error = '*inventory was incomplete*' },
      @{ Problem = 'a different live principal'; Mutate = { $global:MaesterReplacementTest.Arm.Paths[$accountId].identity.principalId = $new }; Error = '*ownership receipt*' },
      @{ Problem = 'changed live published bytes'; Mutate = {
        $global:MaesterReplacementTest.Source = Join-Path $TestDrive 'different-published.ps1'
        Set-Content $global:MaesterReplacementTest.Source '# unexpected provider content'
      }; Error = '*published source/runtime do not match*' }
    ) {
      & $Mutate
      { & $script:approve @approveArguments } | Should -Throw $Error
      Test-Path -LiteralPath $global:MaesterReplacementTest.Archive | Should -BeFalse
      $global:MaesterReplacementTest.LocalValues.AUTOMATION_OWNED_JOB_SCHEDULE_ID | Should -BeExactly $old
      $global:MaesterReplacementTest.LocalValues.AUTOMATION_JOB_SCHEDULE_ID | Should -BeExactly $old
    }

    It 'refuses to overwrite an existing receipt archive and leaves azd untouched' {
      Set-Content -LiteralPath $global:MaesterReplacementTest.Archive -Value 'original archive'
      { & $script:approve @approveArguments } | Should -Throw '*differs from the exact approved operation*'
      Should -Invoke Invoke-WebRequest -Exactly 0
      Get-Content -LiteralPath $global:MaesterReplacementTest.Archive | Should -BeExactly 'original archive'
      $global:MaesterReplacementTest.LocalValues.AUTOMATION_OWNED_JOB_SCHEDULE_ID | Should -BeExactly $old
    }

    It 'resumes after <Interruption> with the same archive and fresh provider reads' -ForEach @(
      @{ Interruption = 'archive creation'; Point = 'before-write'; Error = '*Interrupted after archive creation*'; Persisted = $false }
      @{ Interruption = 'the azd write'; Point = 'before-readback'; Error = '*Interrupted before readback*'; Persisted = $true }
    ) {
      $state = $global:MaesterReplacementTest
      $state.Interrupt = $Point
      { & $script:approve @approveArguments } | Should -Throw $Error
      $expectedId = if ($Persisted) { $new } else { $old }
      $state.LocalValues.AUTOMATION_OWNED_JOB_SCHEDULE_ID | Should -BeExactly $expectedId
      $state.LocalValues.AUTOMATION_JOB_SCHEDULE_ID | Should -BeExactly $expectedId
      $archiveDigest = (Get-FileHash -LiteralPath $state.Archive).Hash

      $state.Interrupt = ''
      $state.Arm.Calls = 0
      $resumed = & $script:approve @approveArguments
      $resumed.originalReceipt.AUTOMATION_OWNED_JOB_SCHEDULE_ID | Should -BeExactly $old
      $state.Arm.Calls | Should -Be 14
      $state.Writes | Should -Be 1
      (Get-FileHash -LiteralPath $state.Archive).Hash | Should -BeExactly $archiveDigest
      $state.LocalValues.AUTOMATION_JOB_SCHEDULE_ID | Should -BeExactly $new
    }

    It 'requires the exact archive and exact approved journal after the azd write' {
      $state = $global:MaesterReplacementTest
      $null = & $script:approve @approveArguments
      $state.Arm.Calls = 0
      $archiveBytes = [IO.File]::ReadAllBytes($state.Archive)
      Remove-Item -LiteralPath $state.Archive
      { & $script:approve @approveArguments } | Should -Throw '*archive is missing*'
      [IO.File]::WriteAllBytes($state.Archive, $archiveBytes)
      Add-Content -LiteralPath $state.Archive -Value ' '
      { & $script:approve @approveArguments } | Should -Throw '*archive is missing or differs*'
      [IO.File]::WriteAllBytes($state.Archive, $archiveBytes)
      Add-Content -LiteralPath $fixture.Journal -Value ' '
      { & $script:approve @approveArguments } | Should -Throw '*journal SHA-256*'
      $approveArguments.ApprovedJournalSha256 = (Get-FileHash -LiteralPath $fixture.Journal).Hash
      { & $script:approve @approveArguments } | Should -Throw '*archive is missing or differs*'
      $state.Arm.Calls | Should -Be 0
      $state.Writes | Should -Be 1
    }

    It 'stops for explicit recovery on a mixed pair even with a valid archive' {
      $state = $global:MaesterReplacementTest
      $null = & $script:approve @approveArguments
      $state.Arm.Calls = 0
      $state.LocalValues.AUTOMATION_JOB_SCHEDULE_ID = $old
      { & $script:approve @approveArguments } | Should -Throw '*mixed or unrecognized*'
      $state.Arm.Calls | Should -Be 0
      $state.Writes | Should -Be 1
    }

    It 'rejects <Configuration> before invoking any azd environment command' -ForEach @(
      @{ Configuration = 'project remote state'; Manifest = "name: test`nstate: { remote: { backend: AzureBlobStorage } }"; Config = '{}'; Error = '*Project state configuration*' }
      @{ Configuration = 'a quoted project key'; Manifest = "name: test`n`"state`": { remote: { backend: AzureBlobStorage } }"; Config = '{}'; Error = '*plain top-level mapping*' }
      @{ Configuration = 'effective user remote state'; Manifest = 'name: test'; Config = '{"state":{"remote":{"backend":"AzureBlobStorage"}}}'; Error = '*effective azd user configuration*' }
      @{ Configuration = 'ambiguous user state'; Manifest = 'name: test'; Config = '{"state":null}'; Error = '*effective azd user configuration*' }
      @{ Configuration = 'unreadable user configuration'; Manifest = 'name: test'; Config = ''; Error = '*verify effective azd user configuration*' }
      @{ Configuration = 'alternate YAML line separators'; Manifest = "name: test`u{0085}state: {remote: {backend: AzureBlobStorage}}"; Config = '{}'; Error = '*unsupported whitespace*' }
    ) {
      Set-Content -LiteralPath './azure.yaml' -Value $Manifest
      $global:MaesterReplacementTest.Config = $Config
      { & $script:approve @approveArguments } | Should -Throw $Error
      Should -Invoke azd -Exactly 0 -ParameterFilter { $args[0] -eq 'env' }
      Should -Invoke Invoke-WebRequest -Exactly 0
    }
  }
}
