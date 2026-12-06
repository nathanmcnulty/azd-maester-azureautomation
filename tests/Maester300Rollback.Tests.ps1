Describe 'Paired offline rollback from Maester 3.0.0 to effective 2.2.0' {
  BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:repoRoot 'scripts/JobScheduleOwnership.ps1')
    Import-Module (Join-Path $script:repoRoot 'scripts/Maester.AutomationEvidence.psm1') -Force

    $script:maester220Sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C'
    $script:maester300Sha256 = '56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10'
    $script:runbook300Content = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
    $script:runbook220Content = @"
# Effective 2.2.0 rollback runbook snapshot
`$runtimePackages = @{
  'Maester' = @{ Version = '2.2.0'; Sha256 = '$script:maester220Sha256' }
  'Pester' = @{ Version = '6.2.0'; Sha256 = 'E6AC7418D4F12500269AACA58AE56CF1CAAFBBF1AFA2CEC334E289D1CF50A239' }
}
"@
  }

  AfterAll {
    Remove-Module Maester.AutomationEvidence -Force -ErrorAction SilentlyContinue
  }

  It 'restores the retained 2.2.0 runtime and 2.2.0 runbook as a verified pair without revoking grants or touching schedule/association' {
    $accountId = '/subscriptions/sub-lab/resourceGroups/rg-lab/providers/Microsoft.Automation/automationAccounts/aa-lab'
    $scheduleProps = @{
      startTime = '2026-12-13T10:34:00Z'; expiryTime = '2099-12-31T23:59:00Z'; interval = 1
      frequency = 'Week'; timeZone = 'UTC'; advancedSchedule = @{ weekDays = @('Sunday') }; isEnabled = $true
    }
    $associationProps = @{
      jobScheduleId = '22222222-2222-4222-8222-222222222222'
      schedule = @{ name = 'maester-weekly-sunday' }
      runbook = @{ name = 'maester-runbook' }
      parameters = @{ Custom = 'keep-me' }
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

    # Step 1 of paired rollback: republish the exact 2.2.0 runbook bytes.
    $state.Calls.Add('PUT draft/content (2.2.0)')
    $state.Calls.Add('POST publish (2.2.0)')
    $state.PublishedContent = $script:runbook220Content

    # Step 2 of paired rollback: runtime-only PATCH back to retained PowerShell-76-Maester.
    $changed = Update-MaesterExistingRunbookRuntime `
      -ExpectedAccountId $accountId `
      -ExpectedRuntimeName 'PowerShell-76-Maester' `
      -ExpectedRuntimeVersion '7.6' `
      -ExpectedContent $script:runbook220Content `
      -GetResource {
        param($path)
        $state.Calls.Add("GET $path")
        switch ($path -replace '\?.*$', '') {
          "$accountId/runtimeEnvironments/PowerShell-76-Maester" { return ($state.Retained220Runtime | ConvertTo-Json -Depth 20 | ConvertFrom-Json) }
          "$accountId/runbooks/maester-runbook" { return ($state.Runbook | ConvertTo-Json -Depth 20 | ConvertFrom-Json) }
          default { throw "Unexpected GET: $path" }
        }
      } `
      -GetContent {
        param($path)
        $state.Calls.Add("CONTENT GET $path")
        return $state.PublishedContent
      } `
      -PatchResource {
        param($path, $body)
        $state.Calls.Add("PATCH $path")
        $parsed = $body | ConvertFrom-Json
        $state.Runbook.properties.runtimeEnvironment = $parsed.properties.runtimeEnvironment
        return ($state.Runbook | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
      }

    $changed | Should -BeTrue
    $state.Runbook.properties.runtimeEnvironment | Should -BeExactly 'PowerShell-76-Maester'
    $state.Runbook.properties.state | Should -BeExactly 'Published'
    (Get-AutomationEvidenceSource -Content $state.PublishedContent) | Should -BeExactly (Get-AutomationEvidenceSource -Content $script:runbook220Content)
    (ConvertTo-MaesterCanonicalJson $scheduleProps) | Should -BeExactly $beforeScheduleJson
    (ConvertTo-MaesterJobSchedulePropertiesJson $associationProps) | Should -BeExactly $beforeAssociationJson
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
