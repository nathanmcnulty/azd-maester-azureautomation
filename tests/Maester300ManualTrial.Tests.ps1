Describe 'Manual Maester 3.0 through the maintained validation entry point' {
  BeforeAll {
    $scripts = Join-Path (Split-Path $PSScriptRoot) 'scripts'
    $validator = Join-Path $scripts 'Invoke-RunbookValidation.ps1'
    $runner = Join-Path $scripts 'Invoke-Maester300TrialRunbook.ps1'
    $source = Get-Content -LiteralPath $runner -Raw
    $subscription = '11111111-1111-4111-8111-111111111111'
    $tenant = '22222222-2222-4222-8222-222222222222'
    $other = '33333333-3333-4333-8333-333333333333'
    $account = "/subscriptions/$subscription/resourceGroups/rg-trial/providers/Microsoft.Automation/automationAccounts/aa-trial"
    $target = @{ SubscriptionId = $subscription; TenantId = $tenant; ResourceGroupName = 'rg-trial'; AutomationAccountName = 'aa-trial' }
    $locks = [ordered]@{ NuGet = '1.3.3'; PackageManagement = '1.4.8.1'; PowerShellGet = '2.2.5'; 'Az.Accounts' = '5.5.3'; 'Microsoft.Graph.Authentication' = '2.41.0'; Pester = '6.2.0'; Maester = '3.0.0' }
    $savedAz = (Get-Item Function:global:az -ErrorAction SilentlyContinue)?.ScriptBlock
  }
  AfterEach {
    Remove-Variable -Name maesterTrialMock -Scope Global -ErrorAction SilentlyContinue
    if ($savedAz) { Set-Item Function:global:az $savedAz }
    else { Remove-Item Function:global:az -ErrorAction SilentlyContinue }
  }

  BeforeEach {
    $state = @{ Tenant = $tenant; Runtime = 'PowerShell-76-Maester-300'; Published = $source; Executed = $source; Status = 'Completed'; Job = ''; Writes = @(); Fault = ''; Mutation = '' }
    $global:maesterTrialMock = @{ Subscription = $subscription; Tenant = $tenant; State = $state }
    function global:az {
      $global:LASTEXITCODE = 0
      if ($args[0] -eq 'rest') {
        return (@{ id = "/subscriptions/$($global:maesterTrialMock.Subscription)"; subscriptionId = $global:maesterTrialMock.Subscription; tenantId = $($global:maesterTrialMock.State.Tenant); displayName = 'Trial'; state = 'Enabled' } | ConvertTo-Json -Compress)
      }
      if ($args[0] -eq 'account' -and $args[1] -eq 'get-access-token') {
        return (@{ accessToken = 'offline'; tenant = $global:maesterTrialMock.Tenant; subscription = $global:maesterTrialMock.Subscription } | ConvertTo-Json -Compress)
      }
      throw 'Unexpected CLI operation'
    }
    Mock Start-Sleep {}
    Mock Invoke-RestMethod {
      if ($Method -eq 'PUT') {
        if ($Uri -notmatch '/jobs/(?<Job>[0-9a-f-]{36})\?') { throw 'Unexpected write target' }
        $state.Job = $Matches.Job
        $state.Writes += ($Body | ConvertFrom-Json)
        return
      }
      if ($Method -ne 'GET') { throw 'Unexpected method' }
      if ($Uri -like '*/runbooks/maester-300-manual-trial?*') {
        return [pscustomobject]@{ id = "$account/runbooks/maester-300-manual-trial"; type = 'Microsoft.Automation/automationAccounts/runbooks'; properties = [pscustomobject]@{ state = 'Published'; runbookType = 'PowerShell'; runtimeEnvironment = $state.Runtime } }
      }
      if ($Uri -like "*/jobs/$($state.Job)?*") {
        return [pscustomobject]@{ id = if ($state.Fault -eq 'job') { "$account/jobs/$other" } else { "$account/jobs/$($state.Job)" }; properties = [pscustomobject]@{ status = $state.Status } }
      }
      throw "Unexpected read: $Uri"
    }
    Mock Invoke-WebRequest {
      if ($Method -ne 'GET' -or $MaximumRedirection -ne 0) { throw 'Unexpected raw request' }
      if ($Uri -like '*/runbooks/maester-300-manual-trial/content?*') { return [pscustomobject]@{ Content = $state.Published; Headers = @{} } }
      if ($Uri -like "*/jobs/$($state.Job)/runbookContent?*") { return [pscustomobject]@{ Content = [Text.Encoding]::UTF8.GetBytes($state.Executed); Headers = @{} } }
      if ($Uri -like "*/jobs/$($state.Job)/output?*") {
        if ($state.Fault -in 'assessment', 'published') {
          $ids = @('CIS.M365.5.1.2.2','CIS.M365.5.1.2.3','MT.1001','MT.1006','MT.1007','MT.1008','MT.1009','MT.1010','MT.1011','MT.1014','MT.1015','MT.1016')
          $now = [datetimeoffset]::UtcNow.ToString('o')
          $receipt = @{
            Kind = 'Maester.AssessmentReceipt'; SchemaVersion = 3; RequestedJobId = $state.Job; StartedAt = $now; CompletedAt = $now
            Selection = @{ Mode = 'MinimalEntra'; RequestedTestIds = @(); RequestedTags = @(); SelectedTestIds = $ids; SkippedTestIds = @() }
            Runtime = @{ PowerShell = '7.6.6'; DotNet = '10.0.12'; Edition = 'Core'; PesterLoaded = $true; Packages = $locks }
            Assessment = @{
              Outcome = 'Completed'; CatalogVersion = '3.0.0'; ReportSchemaVersion = '2.1'
              Counts = @{ TotalCount = 12; PassedCount = 11; FailedCount = 1; ErrorCount = 0; SkippedCount = 0; NotRunCount = 0; InvestigateCount = 0 }
              Workloads = @{ Entra = @{ Enabled = $true; Connected = $true; CompletedCount = 12; SkippedCount = 0; CompletedIds = $ids; SkipReasons = @{} } }
              SkipReasons = @{}; ReportSha256 = ('a' * 64); JunitSha256 = ('b' * 64)
            }
            Publication = @{ Archive = 'Disabled'; ArchiveBlobName = ''; Latest = 'Disabled'; WebApp = 'Disabled'; Mail = 'Disabled' }
          }
          # The locked catalog also contributes 902 unselected NotRun rows.
          # Per-workload SkippedCount includes these, unlike Counts.SkippedCount.
          $a = $receipt.Assessment
          $c = $a.Counts
          $entra = $a.Workloads.Entra
          $entra.CompletedIds = $ids.Clone()
          $c.TotalCount = 914
          $c.NotRunCount = 902
          $a.SkipReasons = @{ NotSelected = 901; ExcludedById = 1 }
          $entra.SkippedCount = 357
          $entra.SkipReasons = @{ NotSelected = 357 }
          foreach ($pair in @{Other=341; Exchange=159; Teams=23; Azure=21}.GetEnumerator()) {
            $a.Workloads[$pair.Key] = @{
              Enabled = $false; Connected = $false; CompletedCount = 0; CompletedIds = @()
              SkippedCount = $pair.Value; SkipReasons = @{ NotSelected = $pair.Value }
            }
          }
          $a.Workloads.Other.SkippedCount++
          $a.Workloads.Other.SkipReasons.ExcludedById = 1
          switch ($state.Mutation) {
            'selected-skip' {
              $receipt.Selection.SkippedTestIds = @('MT.1001')
              $c.FailedCount--
              $c.SkippedCount++
              $entra.CompletedCount--
              $entra.CompletedIds = @($ids | Where-Object { $_ -cne 'MT.1001' })
              $entra.SkippedCount++
              $entra.SkipReasons.LicenseNotFound = 1
              $a.SkipReasons.LicenseNotFound = 1
            }
            'investigate' { $c.FailedCount--; $c.InvestigateCount++ }
            'unclassified-notrun' { $c.TotalCount++; $c.NotRunCount++ }
            'reason-disagreement' { $a.SkipReasons.NotSelected--; $a.SkipReasons.ExcludedById++ }
            'workload-disagreement' { $entra.SkippedCount++ }
            'disguised-skip' {
              $a.SkipReasons.NotSelected--; $a.SkipReasons.LicenseNotFound = 1
              $entra.SkipReasons.NotSelected--; $entra.SkipReasons.LicenseNotFound = 1
            }
            'wrong-job' { $receipt.RequestedJobId = $other }
            'missing-id' { $receipt.Selection.SelectedTestIds = $ids[1..11] }
            'case-selected' { $receipt.Selection.SelectedTestIds[2] = 'mt.1001' }
            'case-completed' { $entra.CompletedIds[2] = 'mt.1001' }
            'duplicate-completed' { $entra.CompletedIds[2] = $ids[3] }
            'missing-completed' { $entra.CompletedIds = $ids[1..11] }
            'extra-completed' { $entra.CompletedIds += 'MT.1001' }
            'wrong-count' { $entra.CompletedCount-- }
            'extra-pass' { $c.TotalCount++; $c.PassedCount++ }
            'extra-skip' { $c.TotalCount++; $c.SkippedCount++ }
            'unexpected-workload' { $a.Workloads.Other.CompletedIds = @('MT.1001'); $a.Workloads.Other.CompletedCount++ }
          }
          if ($state.Fault -eq 'published') { $receipt.Publication.Latest = 'Published' }
          return [pscustomobject]@{ Content = ('MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receipt | ConvertTo-Json -Depth 10 -Compress)); Headers = @{'Content-Type'='text/plain'} }
        }
        $modules = @($locks.GetEnumerator() | ForEach-Object { @{ Name = $_.Key; Version = $_.Value; Path = "/verified/$($_.Key).psd1"; ModuleBase = '/verified' } })
        if ($state.Fault -eq 'lock') { ($modules | Where-Object Name -eq 'Maester').Version = '2.2.0' }
        $json = @{ Kind = 'Maester.RuntimeValidation'; SchemaVersion = 1; Modules = $modules; PowerShellVersion = '7.6.6'; DotNetVersion = '10.0.12'; Edition = 'Core'; PesterLoaded = $true } | ConvertTo-Json -Depth 5 -Compress
        return [pscustomobject]@{ Content = $json; Headers = @{'Content-Type'='text/plain'} }
      }
      throw "Unexpected raw read: $Uri"
    }
  }
  It 'uses the dedicated source, runtime, tenant and job, and reads the locked imports receipt' {
    $result = & $validator @target -ManualMaester300Trial -RuntimeValidationOnly -PassThru
    $result.Evidence.Scope | Should -BeExactly 'RuntimeImportsOnly'
    $result.Evidence.Runtime.Modules.Maester | Should -BeExactly '3.0.0'
    $state.Writes.Count | Should -Be 1
    $job = $state.Writes[0].properties
    $job.runbook.name | Should -BeExactly 'maester-300-manual-trial'
    $job.parameters.ManualMaester300Trial | Should -BeExactly 'true'
    ($job.parameters.ValidationJobId | ConvertFrom-Json) | Should -BeExactly $result.JobId
    ($job.parameters.ExpectedTenantId | ConvertFrom-Json) | Should -BeExactly $tenant
  }
  It 'accepts only the job-bound nonpublishing Minimal Entra assessment' {
    $state.Fault = 'assessment'
    $result = & $validator @target -ManualMaester300Trial -PassThru
    $result.Evidence.Scope | Should -BeExactly 'MinimalEntra'
    $result.Evidence.Receipt.Assessment.Counts.FailedCount | Should -Be 1
    $result.Evidence.Receipt.Assessment.Counts.NotRunCount | Should -Be 902
    $result.Evidence.Receipt.Assessment.Counts.SkippedCount | Should -Be 0
    $result.Evidence.Receipt.Assessment.Workloads.Entra.CompletedIds.Count | Should -Be 12
    $state.Fault = 'published'
    { & $validator @target -ManualMaester300Trial } | Should -Throw '*unexpectedPublicationOrScope*'
  }
  It 'rejects <Mutation> through the manual job validator' -ForEach @(
    @{ Mutation='selected-skip'; Reason='minimalExecutionMismatch' }
    @{ Mutation='investigate'; Reason='minimalExecutionMismatch' }
    @{ Mutation='unclassified-notrun'; Reason='minimalNotRunMismatch' }
    @{ Mutation='reason-disagreement'; Reason='minimalNotRunMismatch' }
    @{ Mutation='workload-disagreement'; Reason='minimalNotRunMismatch' }
    @{ Mutation='disguised-skip'; Reason='minimalNotRunMismatch' }
    @{ Mutation='wrong-job'; Reason='jobId' }
    @{ Mutation='missing-id'; Reason='minimalSelectionMismatch' }
    @{ Mutation='case-selected'; Reason='minimalSelectionMismatch' }
    @{ Mutation='case-completed'; Reason='minimalExecutionMismatch' }
    @{ Mutation='duplicate-completed'; Reason='minimalExecutionMismatch' }
    @{ Mutation='missing-completed'; Reason='minimalExecutionMismatch' }
    @{ Mutation='extra-completed'; Reason='minimalExecutionMismatch' }
    @{ Mutation='wrong-count'; Reason='minimalExecutionMismatch' }
    @{ Mutation='extra-pass'; Reason='minimalExecutionMismatch' }
    @{ Mutation='extra-skip'; Reason='minimalExecutionMismatch' }
    @{ Mutation='unexpected-workload'; Reason='minimalWorkloadMismatch' }
  ) {
    $state.Fault = 'assessment'
    $state.Mutation = $Mutation
    { & $validator @target -ManualMaester300Trial } | Should -Throw "*jobEvidenceInvalidOrMismatched*$Reason*"
    $state.Writes.Count | Should -Be 1
  }

  It 'loads the exact Nuget.psd1 member of the locked NuGet version and still rejects altered bytes' {
    $ast = [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$null)
    $loader = $ast.Find({ param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Import-LockedRuntimeModule'
    }, $true)
    . ([scriptblock]::Create($loader.Extent.Text))
    $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'member')
    Set-Content -LiteralPath (Join-Path $folder 'Nuget.psd1') -Value '@{ModuleVersion="1.3.3"}'
    $package = Join-Path $TestDrive 'NuGet.1.3.3.nupkg'
    [IO.Compression.ZipFile]::CreateFromDirectory($folder.FullName, $package)
    $lock = @{ NuGet = @{ Version = '1.3.3'; Sha256 = (Get-FileHash -LiteralPath $package).Hash } }
    $installed = Join-Path $TestDrive 'installed'
    try {
      Import-LockedRuntimeModule NuGet $lock $installed $TestDrive
      $manifest = Join-Path $installed 'NuGet/1.3.3/Nuget.psd1'
      (Get-Module NuGet | Where-Object Path -CEQ $manifest).Name | Should -BeExactly 'Nuget'
      Add-Content -LiteralPath $package -Value 'changed'
      { Import-LockedRuntimeModule NuGet $lock $installed $TestDrive } | Should -Throw '*failed SHA-256 verification*'
    }
    finally {
      Get-Module NuGet | Where-Object ModuleBase -EQ (Join-Path $installed 'NuGet/1.3.3') | Remove-Module -Force
    }
  }

  It 'requires manual opt-in and refuses a conflicting ordinary runbook name' {
    { & $validator @target -RunbookName 'MaEsTeR-300-Manual-Trial' } | Should -Throw '*explicitManualOptInRequired*'
    { & $validator @target -ManualMaester300Trial -RunbookName 'maester-runbook' } | Should -Throw '*conflictingOptions*'
    $state.Writes.Count | Should -Be 0
  }
  It 'rejects a different runtime before starting a job' {
    $state.Runtime = 'PowerShell-76-Maester'
    { & $validator @target -ManualMaester300Trial } | Should -Throw '*runtimeBindingMismatch*'
    $state.Writes.Count | Should -Be 0
  }
  It 'rejects ordinal source drift before starting a job' {
    $state.Published = $source + [char]0xAD
    { & $validator @target -ManualMaester300Trial } | Should -Throw '*publishedContentMismatch*'
    $state.Writes.Count | Should -Be 0
  }
  It 'rejects a different tenant before starting a job' {
    $state.Tenant = $other
    { & $validator @target -ManualMaester300Trial } | Should -Throw '*belongs to tenant*'
    $state.Writes.Count | Should -Be 0
  }
  It 'rejects wrong job, source or 2.2 import evidence after submit' {
    $state.Fault = 'job'
    { & $validator @target -ManualMaester300Trial -RuntimeValidationOnly } | Should -Throw '*jobReadbackMismatch*'
    $state.Fault = ''
    $state.Executed = $source + [char]0xAD
    { & $validator @target -ManualMaester300Trial -RuntimeValidationOnly } | Should -Throw '*jobEvidenceInvalidOrMismatched*'
    $state.Executed = $source
    $state.Fault = 'lock'
    { & $validator @target -ManualMaester300Trial -RuntimeValidationOnly } | Should -Throw '*runtime module mismatch*'
  }
  It 'requires the job-process Global managed identity, selected tenant and every Minimal read role' {
    $ast = [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$null)
    $functions = 'Get-MaesterTrialGraphContext', 'Get-MaesterMinimalEntraContract', 'Get-MaesterDefaultEntraTestIds'
    foreach ($name in $functions) {
      $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name }, $true)
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    $contract = Get-MaesterMinimalEntraContract
    $graph = [pscustomobject]@{ AuthType = 'ManagedIdentity'; Environment = 'Global'; TenantId = $tenant; Scopes = $contract.RequiredRoles }
    function Connect-MgGraph {
      [CmdletBinding()]
      param([switch]$Identity, [string]$ContextScope, [switch]$NoWelcome)
      if (-not $Identity -or $ContextScope -cne 'Process') { throw 'Missing process identity scope' }
    }
    function Get-MgContext { $graph }
    $ctx = Get-MaesterTrialGraphContext -TenantId $tenant
    @(Get-MaesterDefaultEntraTestIds -AssessmentSelection Default -GraphRoles $ctx.Scopes).Count | Should -Be 12
    { Get-MaesterDefaultEntraTestIds -AssessmentSelection Default -GraphRoles @($ctx.Scopes | Select-Object -Skip 1) } | Should -Throw '*Missing roles*'
    $graph.TenantId = $other
    { Get-MaesterTrialGraphContext -TenantId $tenant } | Should -Throw '*graphTenantMismatch*'
    $graph.TenantId = $tenant
    $graph.AuthType = 'Delegated'
    { Get-MaesterTrialGraphContext -TenantId $tenant } | Should -Throw '*graphTenantMismatch*'
  }
  It 'refuses the trial runbook without an explicit, correlated manual job before package access' {
    { & $runner } | Should -Throw '*explicitManualJobRequired*'
    { & $runner -ManualMaester300Trial $true -ValidationJobId $subscription } | Should -Throw '*explicitManualJobRequired*'
    { & $runner -ManualMaester300Trial $true -ValidationJobId $subscription -ExpectedTenantId $tenant } | Should -Throw '*jobTargetMismatch*'
    Should -Invoke Invoke-WebRequest -Times 0 -Exactly
  }
}
