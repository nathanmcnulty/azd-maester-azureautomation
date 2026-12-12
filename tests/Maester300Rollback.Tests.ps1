Describe 'Paired offline rollback from Maester 3.0.0 to effective 2.2.0' {
  BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:repoRoot 'scripts/JobScheduleOwnership.ps1')
    Import-Module (Join-Path $script:repoRoot 'scripts/Maester.AutomationEvidence.psm1') -Force

    $script:maester220Sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C'
    $script:maester300Sha256 = '56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10'
    $script:runbook300Content = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
    $script:runbook220Path = Join-Path $PSScriptRoot 'fixtures/Invoke-MaesterAutomationRunbook-2.2.0.ps1'
    $script:runbook220Content = Get-Content -LiteralPath $script:runbook220Path -Raw
  }

  AfterAll {
    Remove-Module Maester.AutomationEvidence -Force -ErrorAction SilentlyContinue
  }

  It 'uses the actual 509-line Maester 2.2.0 runbook source from origin/main' {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($script:runbook220Path, [ref]$tokens, [ref]$errors)
    $errors.Count | Should -Be 0
    $lock = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$runtimePackages'
    }, $true).Right.Expression.SafeGetValue()
    $lock['Maester'].Version | Should -BeExactly '2.2.0'
    $lock['Maester'].Sha256 | Should -BeExactly $script:maester220Sha256
    $lock['Pester'].Version | Should -BeExactly '6.2.0'
    (Get-AutomationEvidenceSource -Content $script:runbook220Content) | Should -Not -Be (Get-AutomationEvidenceSource -Content $script:runbook300Content)
  }

  It 'restores the retained 2.2.0 runtime and actual 2.2.0 runbook via draft PUT, publish POST, and runtime PATCH without revoking grants or touching schedule/association' {
    $accountId = '/subscriptions/sub-lab/resourceGroups/rg-lab/providers/Microsoft.Automation/automationAccounts/aa-lab'
    $scheduleProps = @{
      startTime = '2026-12-13T10:34:00Z'; expiryTime = '2099-12-31T23:59:00Z'; interval = 1
      frequency = 'Week'; timeZone = 'UTC'; advancedSchedule = @{ weekDays = @('Sunday') }; isEnabled = $true
    }
    $associationProps = @{
      jobScheduleId = '22222222-2222-4222-8222-222222222222'
      schedule = @{ name = 'maester-weekly-sunday' }
      runbook = @{ name = 'maester-runbook' }
      parameters = @{ Custom = 'keep-me'; MailRecipient = 'secops@contoso.com' }
      runOn = $null
    }
    $beforeScheduleJson = ConvertTo-MaesterCanonicalJson $scheduleProps
    $beforeAssociationJson = ConvertTo-MaesterJobSchedulePropertiesJson $associationProps

    # Simulate an Automation account running Maester 3.0.0 on PowerShell-76-Maester-300
    # with retained 2.2.0 runtime PowerShell-76-Maester still present.
    $state = @{
      Runbook = [pscustomobject]@{
        id = "$accountId/runbooks/maester-runbook"; name = 'maester-runbook'
        type = 'Microsoft.Automation/automationAccounts/runbooks'; location = 'eastus2'
        tags = @{ workload = 'maester'; solution = 'automation-account' }
        properties = [pscustomobject]@{
          state = 'Published'; runbookType = 'PowerShell'; runtimeEnvironment = 'PowerShell-76-Maester-300'
          description = 'Runbook to execute Maester report workflow'; logProgress = $true; logVerbose = $false
        }
      }
      DraftContent     = ''
      PublishedContent = $script:runbook300Content
      Retained220Runtime = [pscustomobject]@{
        id = "$accountId/runtimeEnvironments/PowerShell-76-Maester"; name = 'PowerShell-76-Maester'
        type = 'Microsoft.Automation/automationAccounts/runtimeEnvironments'; location = 'eastus2'
        properties = [pscustomobject]@{
          runtime = [pscustomobject]@{ language = 'PowerShell'; version = '7.6' }
          provisioningState = 'Succeeded'
        }
      }
      Calls = [Collections.Generic.List[string]]::new()
    }

    $invokeArm = {
      param([string]$Method, [string]$Path, [string]$Body = '')
      $state.Calls.Add("$Method $Path")
      $cleanPath = $Path -replace '\?.*$', ''
      if ($Method -eq 'PUT' -and $cleanPath -eq "$accountId/runbooks/maester-runbook/draft/content") {
        $state.DraftContent = $Body
        $state.Runbook.properties.state = 'Edit'
        return $null
      }
      if ($Method -eq 'POST' -and $cleanPath -eq "$accountId/runbooks/maester-runbook/publish") {
        if ([string]::IsNullOrEmpty($state.DraftContent)) { throw 'Cannot publish empty draft.' }
        $state.PublishedContent = $state.DraftContent
        $state.DraftContent = ''
        $state.Runbook.properties.state = 'Published'
        return $null
      }
      if ($Method -eq 'GET' -and $cleanPath -eq "$accountId/runtimeEnvironments/PowerShell-76-Maester") {
        return ($state.Retained220Runtime | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
      }
      if ($Method -eq 'GET' -and $cleanPath -eq "$accountId/runbooks/maester-runbook") {
        return ($state.Runbook | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
      }
      if ($Method -eq 'GET' -and $cleanPath -eq "$accountId/runbooks/maester-runbook/content") {
        return $state.PublishedContent
      }
      if ($Method -eq 'PATCH' -and $cleanPath -eq "$accountId/runbooks/maester-runbook") {
        $parsed = $Body | ConvertFrom-Json
        $state.Runbook.properties.runtimeEnvironment = $parsed.properties.runtimeEnvironment
        return ($state.Runbook | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
      }
      throw "Unexpected ARM call: $Method $Path"
    }

    # Step 1 of paired rollback: upload draft and publish the actual 2.2.0 runbook bytes.
    & $invokeArm 'PUT' "$accountId/runbooks/maester-runbook/draft/content?api-version=2024-10-23" $script:runbook220Content
    $state.Runbook.properties.state | Should -BeExactly 'Edit'
    & $invokeArm 'POST' "$accountId/runbooks/maester-runbook/publish?api-version=2024-10-23" '{}'
    $state.Runbook.properties.state | Should -BeExactly 'Published'

    # Step 2 of paired rollback: runtime-only PATCH back to retained PowerShell-76-Maester.
    $changed = Update-MaesterExistingRunbookRuntime `
      -ExpectedAccountId $accountId `
      -ExpectedRuntimeName 'PowerShell-76-Maester' `
      -ExpectedRuntimeVersion '7.6' `
      -ExpectedContent $script:runbook220Content `
      -GetResource { param($path) & $invokeArm 'GET' $path } `
      -GetContent { param($path) & $invokeArm 'GET' $path } `
      -PatchResource { param($path, $body) & $invokeArm 'PATCH' $path $body }

    $changed | Should -BeTrue
    $state.Runbook.properties.runtimeEnvironment | Should -BeExactly 'PowerShell-76-Maester'
    $state.Runbook.properties.state | Should -BeExactly 'Published'
    (Get-AutomationEvidenceSource -Content $state.PublishedContent) | Should -BeExactly (Get-AutomationEvidenceSource -Content $script:runbook220Content)
    (ConvertTo-MaesterCanonicalJson $scheduleProps) | Should -BeExactly $beforeScheduleJson
    (ConvertTo-MaesterJobSchedulePropertiesJson $associationProps) | Should -BeExactly $beforeAssociationJson
    ($state.Calls -join '|') | Should -Match 'PUT .*/draft/content'
    ($state.Calls -join '|') | Should -Match 'POST .*/publish'
    ($state.Calls -join '|') | Should -Match 'PATCH .*/runbooks/maester-runbook'
    ($state.Calls -join '|') | Should -Not -Match 'DELETE |graph\.microsoft\.com|roleAssignments|jobSchedules'
  }

  It 'refuses unpaired rollback when published runbook bytes still contain Maester 3.0.0' {
    $accountId = '/subscriptions/sub-lab/resourceGroups/rg-lab/providers/Microsoft.Automation/automationAccounts/aa-lab'
    $runbook = [pscustomobject]@{
      id = "$accountId/runbooks/maester-runbook"; name = 'maester-runbook'
      type = 'Microsoft.Automation/automationAccounts/runbooks'; location = 'eastus2'
      tags = @{ workload = 'maester' }
      properties = [pscustomobject]@{
        state = 'Published'; runbookType = 'PowerShell'; runtimeEnvironment = 'PowerShell-76-Maester-300'
        description = 'Runbook'; logProgress = $true; logVerbose = $false
      }
    }
    $retained220Runtime = [pscustomobject]@{
      id = "$accountId/runtimeEnvironments/PowerShell-76-Maester"; name = 'PowerShell-76-Maester'
      type = 'Microsoft.Automation/automationAccounts/runtimeEnvironments'; location = 'eastus2'
      properties = [pscustomobject]@{
        runtime = [pscustomobject]@{ language = 'PowerShell'; version = '7.6' }
        provisioningState = 'Succeeded'
      }
    }
    $patchCalled = $false
    {
      Update-MaesterExistingRunbookRuntime `
        -ExpectedAccountId $accountId `
        -ExpectedRuntimeName 'PowerShell-76-Maester' `
        -ExpectedRuntimeVersion '7.6' `
        -ExpectedContent $script:runbook220Content `
        -GetResource {
          param($path)
          if ($path -like '*/runtimeEnvironments/*') { return $retained220Runtime }
          return $runbook
        } `
        -GetContent { return $script:runbook300Content } `
        -PatchResource { $patchCalled = $true }
    } | Should -Throw
    $patchCalled | Should -BeFalse
  }
}
