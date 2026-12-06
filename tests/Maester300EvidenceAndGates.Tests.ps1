Describe 'Maester 3.0.0 typed evidence, host/validation gates, runtime target, and Graph consent' {
  BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:repoRoot 'scripts/Maester.AutomationEvidence.psm1') -Force
    Import-Module (Join-Path $script:repoRoot 'scripts/Maester-GraphConsent.psm1') -Force
    . (Join-Path $script:repoRoot 'scripts/PreservationMetadata.ps1')
    $script:runbookContent = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
    $script:packages = Get-AutomationEvidencePackages -RunbookContent $script:runbookContent
  }

  AfterAll {
    Remove-Module Maester.AutomationEvidence, Maester-GraphConsent -Force -ErrorAction SilentlyContinue
  }

  Context '7.6/.NET 10 host gate' {
    It 'accepts stable PowerShell 7.6+ Core on .NET 10+ and exact observed 7.6.0-preview.5 on .NET 10' {
      { Assert-AutomationEvidenceRuntime -PowerShell '7.6.0' -DotNet '10.0.0' -Edition 'Core' } | Should -Not -Throw
      { Assert-AutomationEvidenceRuntime -PowerShell '7.6.6' -DotNet '10.0.9' -Edition 'Core' } | Should -Not -Throw
      { Assert-AutomationEvidenceRuntime -PowerShell '7.6.0-preview.5' -DotNet '10.0.9' -Edition 'Core' } | Should -Not -Throw
    }

    It 'rejects unsupported host version <PowerShell> / .NET <DotNet> / <Edition>' -ForEach @(
      @{ PowerShell = '7.4.6'; DotNet = '10.0.0'; Edition = 'Core' }
      @{ PowerShell = '7.6.0-preview.4'; DotNet = '10.0.9'; Edition = 'Core' }
      @{ PowerShell = '7.6.0-rc.1'; DotNet = '10.0.9'; Edition = 'Core' }
      @{ PowerShell = '7.6.0'; DotNet = '9.0.1'; Edition = 'Core' }
      @{ PowerShell = '7.6.0'; DotNet = '10.0.0'; Edition = 'Desktop' }
    ) {
      { Assert-AutomationEvidenceRuntime -PowerShell $PowerShell -DotNet $DotNet -Edition $Edition } | Should -Throw '*runtimeInvalid*'
    }
  }

  Context 'Package lock and typed assessment evidence' {
    It 'extracts the 8 locked packages with Maester 3.0.0 and no Pester' {
      $script:packages.Count | Should -Be 8
      $script:packages['Maester'] | Should -BeExactly '3.0.0'
      $script:packages.ContainsKey('Pester') | Should -BeFalse
    }

    It 'accepts a valid Maester 3.0.0 RuntimeValidationOnly receipt and rejects PesterLoaded=true' {
      $modules = @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester') | ForEach-Object {
        @{ Name = $_; Version = $script:packages[$_]; Path = "/tmp/$_/$($script:packages[$_])/$_.psd1"; ModuleBase = "/tmp/$_/$($script:packages[$_])" }
      }
      $validJson = (@{
        Kind = 'Maester.RuntimeValidation'; SchemaVersion = 1; PowerShellVersion = '7.6.0-preview.5'
        DotNetVersion = '10.0.9'; Edition = 'Core'; PesterLoaded = $false; Modules = $modules
      } | ConvertTo-Json -Depth 10 -Compress)

      $evidence = Read-AutomationJobEvidence -Output $validJson -JobContent $script:runbookContent `
        -ExpectedContent $script:runbookContent -JobId '11111111-1111-4111-8111-111111111111' `
        -NotBefore ([datetimeoffset]::UtcNow.AddMinutes(-1)) -RuntimeValidationOnly
      $evidence.Scope | Should -BeExactly 'RuntimeImportsOnly'
      $evidence.Runtime.PesterLoaded | Should -BeFalse
      $evidence.Runtime.Modules['Maester'] | Should -BeExactly '3.0.0'

      $badJson = $validJson.Replace('"PesterLoaded":false', '"PesterLoaded":true')
      { Read-AutomationJobEvidence -Output $badJson -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId '11111111-1111-4111-8111-111111111111' `
          -NotBefore ([datetimeoffset]::UtcNow.AddMinutes(-1)) -RuntimeValidationOnly } | Should -Throw '*jobEvidenceInvalidOrMismatched*'
    }

    It 'accepts a valid job-bound assessment receipt and rejects tampered or mismatched fields' {
      $jobId = '22222222-2222-4222-8222-222222222222'
      $now = [datetimeoffset]::UtcNow
      $corePkgs = [ordered]@{}
      foreach ($name in @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester')) {
        $corePkgs[$name] = $script:packages[$name]
      }
      $receiptObj = [ordered]@{
        SchemaVersion = 2; Kind = 'Maester.AssessmentReceipt'; RequestedJobId = $jobId
        StartedAt = $now.AddSeconds(-30).ToString('o'); CompletedAt = $now.ToString('o')
        Runtime = [ordered]@{ PowerShell = '7.6.6'; DotNet = '10.0.0'; Edition = 'Core'; PesterLoaded = $false; Packages = $corePkgs }
        Assessment = [ordered]@{
          Outcome = 'Completed'; CatalogVersion = '3.0.0'; ReportSchemaVersion = '2.1'
          Counts = [ordered]@{ TotalCount = 10; PassedCount = 6; FailedCount = 2; ErrorCount = 0; SkippedCount = 2; NotRunCount = 0; InvestigateCount = 0 }
          ReportSha256 = ('a' * 64); JunitSha256 = ('b' * 64)
        }
        Publication = [ordered]@{ Archive = 'Published'; Latest = 'Published'; WebApp = 'Disabled'; Mail = 'Disabled' }
      }
      $line = 'MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receiptObj | ConvertTo-Json -Depth 10 -Compress)
      $evidence = Read-AutomationJobEvidence -Output "Running...`n$line`nDone" -JobContent $script:runbookContent `
        -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectStorage
      $evidence.Receipt.Assessment.CatalogVersion | Should -BeExactly '3.0.0'
      $evidence.Receipt.Publication.Mail | Should -BeExactly 'Disabled'

      # Reject mismatched source bytes
      { Read-AutomationJobEvidence -Output $line -JobContent ($script:runbookContent + "`n# drifted") `
          -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) } | Should -Throw '*jobEvidenceInvalidOrMismatched*'

      # Reject wrong job ID
      { Read-AutomationJobEvidence -Output $line -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId '33333333-3333-4333-8333-333333333333' -NotBefore $now.AddMinutes(-1) } | Should -Throw '*jobEvidenceInvalidOrMismatched*'

      # Reject non-zero ErrorCount
      $badErrorLine = $line.Replace('"ErrorCount":0', '"ErrorCount":1').Replace('"TotalCount":10', '"TotalCount":11')
      { Read-AutomationJobEvidence -Output $badErrorLine -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) } | Should -Throw '*jobEvidenceInvalidOrMismatched*'

      # Reject duplicate JSON key
      $dupJson = $line.Replace('"Mail":"Disabled"', '"Mail":"Disabled","mail":"Enabled"')
      { Read-AutomationJobEvidence -Output $dupJson -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) } | Should -Throw '*jobEvidenceInvalidOrMismatched*'
    }
  }

  Context 'Explicit runtime target resolution' {
    AfterEach {
      Remove-Item Env:AUTOMATION_RUNTIME_ENVIRONMENT_NAME -ErrorAction SilentlyContinue
    }

    It 'defaults to PowerShell-76-Maester and accepts an explicit retained-rollback target name' {
      Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{} | Should -BeExactly 'PowerShell-76-Maester'
      Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{ AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester-300' } | Should -BeExactly 'PowerShell-76-Maester-300'
    }

    It 'rejects process-only, conflicting, or unsafe runtime target names' {
      $env:AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester-300'
      { Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{} } | Should -Throw '*process-only targets are not accepted*'
      { Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{ AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester' } } | Should -Throw '*differs from the selected azd environment*'
      Remove-Item Env:AUTOMATION_RUNTIME_ENVIRONMENT_NAME -ErrorAction SilentlyContinue
      { Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{ AUTOMATION_RUNTIME_ENVIRONMENT_NAME = '../bad' } } | Should -Throw '*must start with a letter*'
    }
  }

  Context 'Reviewed least-privilege Graph consent' {
    It 'keeps Minimal (8) and Extended (19) strictly read-only without Mail.Send by default' {
      $minimal = Get-MaesterReviewedGraphRoles -PermissionProfile Minimal
      $extended = Get-MaesterReviewedGraphRoles -PermissionProfile Extended
      $minimal.Count | Should -Be 8
      $extended.Count | Should -Be 19
      $minimal | Should -Not -Contain 'Mail.Send'
      $extended | Should -Not -Contain 'Mail.Send'
      $extended | Should -Not -Contain 'ReportSettings.ReadWrite.All'
      $extended | Should -Not -Contain 'AccessReview.Read.All'
      $extended | Should -Not -Contain 'AgentIdentity.Read.All'
    }

    It 'computes deterministic plan hashes, enforces approval on missing roles, and allows idempotent reruns' {
      $tenant = '11111111-1111-4111-8111-111111111111'
      $principal = '22222222-2222-4222-8222-222222222222'
      $plan = New-MaesterGraphConsentPlan -TenantId $tenant -PrincipalObjectId $principal -PermissionProfile Minimal -ExistingRoleValues @('Directory.Read.All')
      $plan.removalPolicy | Should -BeExactly 'PreserveExistingGrants'
      $plan.missing.Count | Should -Be 7
      $plan.missing | Should -Not -Contain 'Directory.Read.All'
      $plan.planHash | Should -Match '^[0-9a-f]{64}$'

      { Assert-MaesterGraphConsentApproval -Plan $plan -ApprovedPlanHash '' } | Should -Throw '*requires approval of plan hash*'
      { Assert-MaesterGraphConsentApproval -Plan $plan -ApprovedPlanHash $plan.planHash } | Should -Not -Throw

      # Tampered plan must fail even with original hash
      $tampered = $plan | ConvertTo-Json -Depth 10 | ConvertFrom-Json
      $tampered.includeMailSend = $true
      { Assert-MaesterGraphConsentApproval -Plan $tampered -ApprovedPlanHash $plan.planHash } | Should -Throw '*modified after generation*'

      # Zero missing roles needs no approval hash on rerun
      $complete = New-MaesterGraphConsentPlan -TenantId $tenant -PrincipalObjectId $principal -PermissionProfile Minimal -ExistingRoleValues $plan.desired
      $complete.missing.Count | Should -Be 0
      { Assert-MaesterGraphConsentApproval -Plan $complete -ApprovedPlanHash '' } | Should -Not -Throw
    }

    It 'never infers IncludeMailSend from MAIL_RECIPIENT in Setup-PostDeploy.ps1' {
      $setupText = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts/Setup-PostDeploy.ps1') -Raw
      $setupText | Should -Not -Match 'mailRecipientForGraph'
      $setupText | Should -Match 'INCLUDE_MAIL_SEND'
    }
  }
}
