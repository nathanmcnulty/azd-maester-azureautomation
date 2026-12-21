Describe 'Maester 3.0.0 typed evidence, host/validation gates, runtime target, and Graph consent' {
  BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:repoRoot 'scripts/Maester.AutomationEvidence.psm1') -Force
    Import-Module (Join-Path $script:repoRoot 'scripts/Maester-GraphConsent.psm1') -Force
    . (Join-Path $script:repoRoot 'scripts/PreservationMetadata.ps1')
    $script:runbookContent = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
    $script:packages = Get-AutomationEvidencePackages -RunbookContent $script:runbookContent

    function New-ValidAssessmentReceiptObject {
      param(
        [string]$JobId = '22222222-2222-4222-8222-222222222222',
        [datetimeoffset]$Now = [datetimeoffset]::UtcNow,
        [string]$Archive = 'Published',
        [string]$ArchiveBlobName = 'maester-report-2026-12-06-120000.html.gz',
        [string]$Latest = 'Published',
        [hashtable]$ExtraWorkloads = @{},
        [hashtable]$ExtraPackages = @{}
      )
      $pkgs = [ordered]@{}
      foreach ($name in @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')) {
        $pkgs[$name] = $script:packages[$name]
      }
      foreach ($k in $ExtraPackages.Keys) { $pkgs[$k] = $ExtraPackages[$k] }
      $workloads = [ordered]@{
        Entra = [ordered]@{
          Enabled        = $true
          Connected      = $true
          CompletedCount = 8
          SkippedCount   = 2
          CompletedIds   = @('MT.1068', 'MT.1069')
          SkipReasons    = [ordered]@{ ServiceNotConnected = 2 }
        }
      }
      foreach ($k in $ExtraWorkloads.Keys) { $workloads[$k] = $ExtraWorkloads[$k] }
      [ordered]@{
        SchemaVersion  = 2
        Kind           = 'Maester.AssessmentReceipt'
        RequestedJobId = $JobId
        StartedAt      = $Now.AddSeconds(-30).ToString('o')
        CompletedAt    = $Now.ToString('o')
        Runtime        = [ordered]@{
          PowerShell   = '7.6.6'
          DotNet       = '10.0.0'
          Edition      = 'Core'
          PesterLoaded = $true
          Packages     = $pkgs
        }
        Assessment     = [ordered]@{
          Outcome             = 'Completed'
          CatalogVersion      = '3.0.0'
          ReportSchemaVersion = '2.1'
          Counts              = [ordered]@{
            TotalCount       = 10
            PassedCount      = 6
            FailedCount      = 2
            ErrorCount       = 0
            SkippedCount     = 2
            NotRunCount      = 0
            InvestigateCount = 0
          }
          Workloads           = $workloads
          SkipReasons         = [ordered]@{ ServiceNotConnected = 2 }
          ReportSha256        = ('a' * 64)
          JunitSha256         = ('b' * 64)
        }
        Publication    = [ordered]@{
          Archive         = $Archive
          ArchiveBlobName = $ArchiveBlobName
          Latest          = $Latest
          WebApp          = 'Disabled'
          Mail            = 'Disabled'
        }
      }
    }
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

  Context 'Package lock, typed assessment evidence, workload coverage, and complete storage delivery' {
    It 'extracts the 9 locked packages with Maester 3.0.0 and Pester 6.2.0' {
      $script:packages.Count | Should -Be 9
      $script:packages['Maester'] | Should -BeExactly '3.0.0'
      $script:packages['Pester'] | Should -BeExactly '6.2.0'
    }

    It 'accepts a valid Maester 3.0.0 RuntimeValidationOnly receipt and rejects PesterLoaded=false' {
      $modules = @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester') | ForEach-Object {
        @{ Name = $_; Version = $script:packages[$_]; Path = "/tmp/$_/$($script:packages[$_])/$_.psd1"; ModuleBase = "/tmp/$_/$($script:packages[$_])" }
      }
      $validJson = (@{
        Kind = 'Maester.RuntimeValidation'; SchemaVersion = 1; PowerShellVersion = '7.6.0-preview.5'
        DotNetVersion = '10.0.9'; Edition = 'Core'; PesterLoaded = $true; Modules = $modules
      } | ConvertTo-Json -Depth 10 -Compress)

      $evidence = Read-AutomationJobEvidence -Output $validJson -JobContent $script:runbookContent `
        -ExpectedContent $script:runbookContent -JobId '11111111-1111-4111-8111-111111111111' `
        -NotBefore ([datetimeoffset]::UtcNow.AddMinutes(-1)) -RuntimeValidationOnly
      $evidence.Scope | Should -BeExactly 'RuntimeImportsOnly'
      $evidence.Runtime.PesterLoaded | Should -BeTrue
      $evidence.Runtime.Modules['Maester'] | Should -BeExactly '3.0.0'

      $badJson = $validJson.Replace('"PesterLoaded":true', '"PesterLoaded":false')
      { Read-AutomationJobEvidence -Output $badJson -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId '11111111-1111-4111-8111-111111111111' `
          -NotBefore ([datetimeoffset]::UtcNow.AddMinutes(-1)) -RuntimeValidationOnly } | Should -Throw '*jobEvidenceInvalidOrMismatched*'
    }

    It 'accepts a valid job-bound assessment receipt and rejects tampered or mismatched fields' {
      $jobId = '22222222-2222-4222-8222-222222222222'
      $now = [datetimeoffset]::UtcNow
      $receiptObj = New-ValidAssessmentReceiptObject -JobId $jobId -Now $now
      $line = 'MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receiptObj | ConvertTo-Json -Depth 10 -Compress)
      $evidence = Read-AutomationJobEvidence -Output "Running...`n$line`nDone" -JobContent $script:runbookContent `
        -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectStorage
      $evidence.WorkloadCoverageVerified | Should -BeTrue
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

    It 'independently binds the Minimal receipt to its reviewed selection and executed results' {
      $jobId = '22222222-2222-4222-8222-222222222222'
      $now = [datetimeoffset]::UtcNow
      $receipt = New-ValidAssessmentReceiptObject -JobId $jobId -Now $now
      $receipt.SchemaVersion = 3
      $ids = @('CIS.M365.5.1.2.2', 'CIS.M365.5.1.2.3', 'MT.1001', 'MT.1006', 'MT.1007', 'MT.1008', 'MT.1009',
        'MT.1010', 'MT.1011', 'MT.1014', 'MT.1015', 'MT.1016')
      $receipt.Selection = @{ Mode = 'MinimalEntra'; RequestedTestIds = @(); RequestedTags = @(); SelectedTestIds = $ids; SkippedTestIds = @($ids[8..11]) }
      $receipt.Assessment.Counts.TotalCount = 12
      $receipt.Assessment.Counts.SkippedCount = 4
      $receipt.Assessment.Workloads.Entra.CompletedIds = @($ids[0..7])
      $run = @{
        JobContent = $script:runbookContent; ExpectedContent = $script:runbookContent; JobId = $jobId
        NotBefore = $now.AddMinutes(-1); ExpectedAssessmentSelection = 'Default'
      }
      $prefix = 'MAESTER_ASSESSMENT_RECEIPT_V1:'
      $valid = $prefix + ($receipt | ConvertTo-Json -Depth 10 -Compress)
      (Read-AutomationJobEvidence @run -Output $valid).Scope | Should -BeExactly 'MinimalEntra'
      $receipt.Assessment.Workloads.Entra.CompletedIds[0] = $ids[11]
      { Read-AutomationJobEvidence @run -Output ($prefix + ($receipt | ConvertTo-Json -Depth 10 -Compress)) } | Should -Throw '*minimalExecutionMismatch*'
      $receipt.Assessment.Workloads.Entra.CompletedIds[0] = $ids[0]
      $receipt.Selection.SelectedTestIds = @($ids[0..10]) + 'MT.1085'
      { Read-AutomationJobEvidence @run -Output ($prefix + ($receipt | ConvertTo-Json -Depth 10 -Compress)) } | Should -Throw '*minimalSelectionMismatch*'
      $run.ExpectedAssessmentSelection = 'Full'
      { Read-AutomationJobEvidence @run -Output $valid } | Should -Throw '*selectionModeMismatch*'
      $receipt.Selection = @{ Mode = 'BuiltIn'; RequestedTestIds = @(); RequestedTags = @(); SelectedTestIds = @(); SkippedTestIds = @() }
      (Read-AutomationJobEvidence @run -Output ($prefix + ($receipt | ConvertTo-Json -Depth 10 -Compress))).Scope | Should -BeExactly 'BuiltIn'
    }

    It 'validates explicit requests separately from the receipt executed IDs' {
      $jobId = '22222222-2222-4222-8222-222222222222'
      $now = [datetimeoffset]::UtcNow
      $receipt = New-ValidAssessmentReceiptObject -JobId $jobId -Now $now
      $receipt.SchemaVersion = 3
      $receipt.Assessment.Counts.PassedCount = 1
      $receipt.Assessment.Counts.FailedCount = 1
      $receipt.Assessment.Counts.TotalCount = 4
      $receipt.Assessment.Workloads.Entra.CompletedCount = 2
      $ids = @('MT.1068', 'MT.1069')
      $receipt.Selection = @{ Mode = 'ExplicitSelectors'; RequestedTestIds = $ids; RequestedTags = @('Entra'); SelectedTestIds = @(); SkippedTestIds = @() }
      $run = @{
        JobContent = $script:runbookContent; ExpectedContent = $script:runbookContent; JobId = $jobId
        NotBefore = $now.AddMinutes(-1); ExpectedAssessmentSelection = 'Default'; ExpectedTestIds = $ids; ExpectedTags = @('Entra')
      }
      $prefix = 'MAESTER_ASSESSMENT_RECEIPT_V1:'
      (Read-AutomationJobEvidence @run -Output ($prefix + ($receipt | ConvertTo-Json -Depth 10 -Compress))).Scope | Should -BeExactly 'ExplicitSelectors'
      $receipt.Selection.RequestedTags = @('Different')
      { Read-AutomationJobEvidence @run -Output ($prefix + ($receipt | ConvertTo-Json -Depth 10 -Compress)) } | Should -Throw '*requestedSelectionMismatch*'
      $receipt.Selection.RequestedTags = @('Entra')
      $receipt.Assessment.Counts.PassedCount = 2
      $receipt.Assessment.Counts.TotalCount = 5
      { Read-AutomationJobEvidence @run -Output ($prefix + ($receipt | ConvertTo-Json -Depth 10 -Compress)) } | Should -Throw '*explicitExecutionMismatch*'
    }

    It 'rejects ExpectStorage when Archive is Warning, Disabled, or missing ArchiveBlobName' -ForEach @(
      @{ Archive = 'Warning'; Blob = '' }
      @{ Archive = 'Disabled'; Blob = '' }
      @{ Archive = 'Published'; Blob = '' }
      @{ Archive = 'Published'; Blob = 'bad.txt' }
    ) {
      $jobId = '22222222-2222-4222-8222-222222222222'
      $now = [datetimeoffset]::UtcNow
      $receiptObj = New-ValidAssessmentReceiptObject -JobId $jobId -Now $now -Archive $Archive -ArchiveBlobName $Blob -Latest 'Published'
      $line = 'MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receiptObj | ConvertTo-Json -Depth 10 -Compress)
      { Read-AutomationJobEvidence -Output $line -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectStorage } | Should -Throw '*publication*'
    }

    It 'requires identified completed rows for core Entra and each expected enabled workload' {
      $jobId = '22222222-2222-4222-8222-222222222222'
      $now = [datetimeoffset]::UtcNow
      $noExchange = New-ValidAssessmentReceiptObject -JobId $jobId -Now $now
      $line = 'MAESTER_ASSESSMENT_RECEIPT_V1:' + ($noExchange | ConvertTo-Json -Depth 10 -Compress)
      { Read-AutomationJobEvidence -Output $line -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectExchangeImport } | Should -Throw '*jobEvidenceInvalidOrMismatched*'

      # Missing requested test ID fails
      { Read-AutomationJobEvidence -Output $line -JobContent $script:runbookContent `
          -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectedTestIds @('MT.9999') } | Should -Throw '*requestedTestNotCompleted*'

      # Exchange enabled + connected + completed row passes
      $withExchange = New-ValidAssessmentReceiptObject -JobId $jobId -Now $now `
        -ExtraPackages @{ ExchangeOnlineManagement = $script:packages['ExchangeOnlineManagement'] } `
        -ExtraWorkloads @{ Exchange = [ordered]@{ Enabled = $true; Connected = $true; CompletedCount = 1; SkippedCount = 0; CompletedIds = @('EXO.1001'); SkipReasons = [ordered]@{} } }
      $exLine = 'MAESTER_ASSESSMENT_RECEIPT_V1:' + ($withExchange | ConvertTo-Json -Depth 10 -Compress)
      $ev = Read-AutomationJobEvidence -Output $exLine -JobContent $script:runbookContent `
        -ExpectedContent $script:runbookContent -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectExchangeImport -ExpectStorage
      $ev.WorkloadCoverageVerified | Should -BeTrue
    }
  }

  Context 'Loopback HTTP validation entry point: raw text/plain JSON output and job-specific runbookContent' {
    It 'parses RuntimeValidationOnly single-object JSON served as text/plain and detects concurrent runbookContent drift' {
      $modules = @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester') | ForEach-Object {
        @{ Name = $_; Version = $script:packages[$_]; Path = "/tmp/$_/$($script:packages[$_])/$_.psd1"; ModuleBase = "/tmp/$_/$($script:packages[$_])" }
      }
      $runtimeJson = (@{
        Kind = 'Maester.RuntimeValidation'; SchemaVersion = 1; PowerShellVersion = '7.6.6'
        DotNetVersion = '10.0.12'; Edition = 'Core'; PesterLoaded = $true; Modules = $modules
      } | ConvertTo-Json -Depth 10 -Compress)

      $tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
      $tcp.Start()
      $port = ([System.Net.IPEndPoint]$tcp.LocalEndpoint).Port
      $tcp.Stop()

      $prefix = "http://127.0.0.1:$port/"
      $listener = [System.Net.HttpListener]::new()
      $listener.Prefixes.Add($prefix)
      $listener.Start()

      $serverScript = {
        param($Listener, $ExpectedContent, $JobContent, $RuntimeJson)
        while ($Listener.IsListening) {
          try {
            $ctx = $Listener.GetContext()
          }
          catch { break }
          $path = $ctx.Request.Url.AbsolutePath
          $method = $ctx.Request.HttpMethod
          $body = ''
          $ctype = 'application/json'
          if ($method -eq 'GET' -and $path -like '*/runbooks/maester-runbook') {
            $body = (@{
              id = $path; type = 'Microsoft.Automation/automationAccounts/runbooks'
              properties = @{ state = 'Published'; runbookType = 'PowerShell' }
            } | ConvertTo-Json -Depth 10 -Compress)
          }
          elseif ($method -eq 'GET' -and $path -like '*/runbooks/maester-runbook/content') {
            $ctype = 'text/powershell'
            $body = $ExpectedContent
          }
          elseif ($method -eq 'PUT' -and $path -like '*/jobs/*') {
            $body = '{"properties":{"status":"New"}}'
          }
          elseif ($method -eq 'GET' -and $path -like '*/jobs/*/streams') {
            $body = '{"value":[]}'
          }
          elseif ($method -eq 'GET' -and $path -like '*/jobs/*/runbookContent') {
            $ctype = 'text/powershell'
            $body = $JobContent
          }
          elseif ($method -eq 'GET' -and $path -like '*/jobs/*/output') {
            # Serve single-object JSON as text/plain (the exact shape Invoke-RestMethod corrupted).
            $ctype = 'text/plain'
            $body = $RuntimeJson
          }
          elseif ($method -eq 'GET' -and $path -like '*/jobs/*') {
            $body = '{"properties":{"status":"Completed"}}'
          }
          $bytes = [Text.Encoding]::UTF8.GetBytes($body)
          $ctx.Response.ContentType = $ctype
          $ctx.Response.ContentLength64 = $bytes.Length
          $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
          $ctx.Response.OutputStream.Close()
        }
      }

      # 1. Passing run: pre-job content and job-specific /runbookContent match; output is text/plain JSON.
      $ps1 = [powershell]::Create().AddScript($serverScript).AddArgument($listener).AddArgument($script:runbookContent).AddArgument($script:runbookContent).AddArgument($runtimeJson)
      $handle1 = $ps1.BeginInvoke()
      try {
        function az { 'fake-token' }
        function Get-AzCliSubscriptionContext { param($SubscriptionId, $TenantId) [pscustomobject]@{ tenantId = '11111111-1111-4111-8111-111111111111' } }
        Mock Import-Module {}
        Mock Start-Sleep {}
        $realIrm = Get-Command Microsoft.PowerShell.Utility\Invoke-RestMethod
        $realIwr = Get-Command Microsoft.PowerShell.Utility\Invoke-WebRequest
        Mock Invoke-RestMethod {
          param($Method, $Uri, $Headers, $Body, $ContentType, $MaximumRedirection, $TimeoutSec)
          $mapped = ([string]$Uri).Replace('https://management.azure.com/', $prefix)
          $p = @{ Method = $Method; Uri = $mapped; Headers = $Headers }
          if ($null -ne $Body) { $p['Body'] = $Body }
          if ($ContentType) { $p['ContentType'] = $ContentType }
          & $realIrm @p
        }
        Mock Invoke-WebRequest {
          param($Method, $Uri, $Headers, $MaximumRedirection, $TimeoutSec)
          $mapped = ([string]$Uri).Replace('https://management.azure.com/', $prefix)
          & $realIwr -Method $Method -Uri $mapped -Headers $Headers -MaximumRedirection 0 -TimeoutSec 10
        }

        $res = & (Join-Path $script:repoRoot 'scripts/Invoke-RunbookValidation.ps1') `
          -SubscriptionId 'sub-lab' -TenantId '11111111-1111-4111-8111-111111111111' `
          -ResourceGroupName 'rg-lab' -AutomationAccountName 'aa-lab' `
          -RuntimeValidationOnly -PassThru
        $res.ValidationPassed | Should -BeTrue
        $res.Evidence.Scope | Should -BeExactly 'RuntimeImportsOnly'
        $res.Evidence.Runtime.Modules['Maester'] | Should -BeExactly '3.0.0'
      }
      finally {
        $listener.Stop()
        $listener.Close()
        try { $ps1.EndInvoke($handle1) } catch {}
        $ps1.Dispose()
      }

      # 2. Concurrent publication drift: pre-job content matches, but /jobs/{jobId}/runbookContent drifted.
      $listener2 = [System.Net.HttpListener]::new()
      $listener2.Prefixes.Add($prefix)
      $listener2.Start()
      $ps2 = [powershell]::Create().AddScript($serverScript).AddArgument($listener2).AddArgument($script:runbookContent).AddArgument($script:runbookContent + "`n# concurrently replaced").AddArgument($runtimeJson)
      $handle2 = $ps2.BeginInvoke()
      try {
        { & (Join-Path $script:repoRoot 'scripts/Invoke-RunbookValidation.ps1') `
            -SubscriptionId 'sub-lab' -TenantId '11111111-1111-4111-8111-111111111111' `
            -ResourceGroupName 'rg-lab' -AutomationAccountName 'aa-lab' `
            -RuntimeValidationOnly -PassThru } | Should -Throw '*jobEvidenceInvalidOrMismatched*'
      }
      finally {
        $listener2.Stop()
        $listener2.Close()
        try { $ps2.EndInvoke($handle2) } catch {}
        $ps2.Dispose()
      }
    }
  }

  Context 'Explicit runtime target resolution' {
    AfterEach {
      Remove-Item Env:AUTOMATION_RUNTIME_ENVIRONMENT_NAME -ErrorAction SilentlyContinue
    }

    It 'defaults to PowerShell-76-Maester-300 and accepts an explicit retained-rollback target name' {
      Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{} | Should -BeExactly 'PowerShell-76-Maester-300'
      Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{ AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester-Custom' } | Should -BeExactly 'PowerShell-76-Maester-Custom'
    }

    It 'rejects process-only, conflicting, or unsafe runtime target names' {
      $env:AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester-300'
      { Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{} } | Should -Throw '*process-only targets are not accepted*'
      { Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{ AUTOMATION_RUNTIME_ENVIRONMENT_NAME = 'PowerShell-76-Maester' } } | Should -Throw '*differs from the selected azd environment*'
      Remove-Item Env:AUTOMATION_RUNTIME_ENVIRONMENT_NAME -ErrorAction SilentlyContinue
      { Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues @{ AUTOMATION_RUNTIME_ENVIRONMENT_NAME = '../bad' } } | Should -Throw '*must start with a letter*'
    }
  }

  Context 'Reviewed least-privilege Graph consent with paginated inventory, extra grants, and drift protection' {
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

    It 'paginates assignments, filters to enabled Application roles, includes preExistingExtra in plan hash, and enforces approval' {
      $tenant = '11111111-1111-4111-8111-111111111111'
      $principal = '22222222-2222-4222-8222-222222222222'
      $graphSpId = '33333333-3333-4333-8333-333333333333'
      $inventory = Get-MaesterGraphRoleInventory -TenantId $tenant -PrincipalObjectId $principal -InvokeRequest {
        param($Method, $Uri, $TenantId)
        if ($Uri.Contains('/servicePrincipals?')) {
          return [pscustomobject]@{
            value = @([pscustomobject]@{
              id = $graphSpId; appId = '00000003-0000-0000-c000-000000000000'
              appRoles = @(
                [pscustomobject]@{ id = 'r-dir'; value = 'Directory.Read.All'; isEnabled = $true; allowedMemberTypes = @('Application') }
                [pscustomobject]@{ id = 'r-extra'; value = 'AuditLog.Read.All'; isEnabled = $true; allowedMemberTypes = @('Application') }
                [pscustomobject]@{ id = 'r-disabled'; value = 'Reports.Read.All'; isEnabled = $false; allowedMemberTypes = @('Application') }
              )
            })
          }
        }
        if ($Uri -like '*skiptoken=p2*') {
          return [pscustomobject]@{
            value = @(
              [pscustomobject]@{ id = 'assign-extra'; principalId = $principal; resourceId = $graphSpId; appRoleId = 'r-extra' }
            )
          }
        }
        return [pscustomobject]@{
          value = @(
            [pscustomobject]@{ id = 'assign-dir'; principalId = $principal; resourceId = $graphSpId; appRoleId = 'r-dir' }
          )
          '@odata.nextLink' = "https://graph.microsoft.com/v1.0/servicePrincipals/$principal/appRoleAssignments?`$skiptoken=p2"
        }
      }

      $inventory.ResourceServicePrincipalId | Should -BeExactly $graphSpId
      $inventory.PreExistingAssignmentIds | Should -Be @('assign-dir', 'assign-extra')
      $inventory.PreExistingRoleValues | Should -Contain 'Directory.Read.All'
      $inventory.PreExistingRoleValues | Should -Contain 'AuditLog.Read.All'
      $inventory.EnabledRolesByValue.ContainsKey('Reports.Read.All') | Should -BeFalse

      $plan = New-MaesterGraphConsentPlan -TenantId $tenant -PrincipalObjectId $principal -PermissionProfile Minimal `
        -ExistingRoleValues $inventory.PreExistingRoleValues -ResourceServicePrincipalId $inventory.ResourceServicePrincipalId
      $plan.removalPolicy | Should -BeExactly 'PreserveExistingGrants'
      $plan.existing | Should -Be @('Directory.Read.All')
      $plan.preExistingExtra | Should -Be @('AuditLog.Read.All')
      $plan.missing.Count | Should -Be 7
      $plan.missing | Should -Not -Contain 'Directory.Read.All'
      $plan.planHash | Should -Match '^[0-9a-f]{64}$'

      { Assert-MaesterGraphConsentApproval -Plan $plan -ApprovedPlanHash '' } | Should -Throw '*requires approval of plan hash*'
      { Assert-MaesterGraphConsentApproval -Plan $plan -ApprovedPlanHash $plan.planHash } | Should -Not -Throw

      # Tampered preExistingExtra must fail even with original hash
      $tampered = $plan | ConvertTo-Json -Depth 10 | ConvertFrom-Json
      $tampered.preExistingExtra = @()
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

  Context 'Encrypted MailRecipient guard and distinct authenticated storage readback' {
    It 'fails closed when Automation variable MailRecipient is encrypted and its value is hidden' {
      $encryptedVar = [pscustomobject]@{
        name       = 'MailRecipient'
        properties = [pscustomobject]@{ isEncrypted = $true; value = $null }
      }
      { Assert-Maester300UpgradeCompatibility `
          -EnvironmentValues @{} `
          -RuntimeEnvironmentName 'PowerShell-76-Maester-300' `
          -HasExistingAccount $true `
          -AllowMaester300Migration $true `
          -Variables @($encryptedVar) `
          -PublishedContent '# v2' `
          -LocalContent '# v3' `
          -Stage 'preprovision' } | Should -Throw '*compatibility.v3.existingVariableMailUnsupported*encrypted*'
    }

    It 'verifies distinct authenticated archive and latest blob readback against receipt ReportSha256 and rejects tampered bytes or metadata' {
      $reportBytes = [Text.Encoding]::UTF8.GetBytes('<!doctype html><html><body>verified</body></html>')
      $expectedSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($reportBytes)).ToLowerInvariant()
      $ms = [IO.MemoryStream]::new()
      try {
        $gz = [IO.Compression.GzipStream]::new($ms, [IO.Compression.CompressionMode]::Compress, $true)
        try { $gz.Write($reportBytes, 0, $reportBytes.Length) } finally { $gz.Dispose() }
        $gzBytes = $ms.ToArray()
      }
      finally { $ms.Dispose() }

      $readback = Test-AutomationStorageReadback `
        -StorageAccountName 'stmaesterlab01' `
        -ArchiveBlobName 'maester-report-2026-12-07-040000.html.gz' `
        -ExpectedReportSha256 $expectedSha `
        -FetchBlob {
          param($container, $blob)
          if ($container -eq 'latest' -and $blob -eq 'latest.html') {
            return [pscustomobject]@{ Bytes = $reportBytes; ContentType = 'text/html'; ContentEncoding = '' }
          }
          if ($container -eq 'archive' -and $blob -eq 'maester-report-2026-12-07-040000.html.gz') {
            return [pscustomobject]@{ Bytes = $gzBytes; ContentType = 'application/gzip'; ContentEncoding = 'gzip' }
          }
          throw "Unexpected blob $container/$blob"
        }
      $readback.Kind | Should -BeExactly 'Maester.StorageReadbackEvidence'
      $readback.StorageReadbackVerified | Should -BeTrue
      $readback.LatestSha256 | Should -BeExactly $expectedSha
      $readback.ArchiveDecompressedSha256 | Should -BeExactly $expectedSha

      # Reject mismatched latest.html bytes
      { Test-AutomationStorageReadback `
          -StorageAccountName 'stmaesterlab01' `
          -ArchiveBlobName 'maester-report-2026-12-07-040000.html.gz' `
          -ExpectedReportSha256 $expectedSha `
          -FetchBlob {
            param($container, $blob)
            if ($container -eq 'latest') { return [pscustomobject]@{ Bytes = [Text.Encoding]::UTF8.GetBytes('<html>tampered</html>'); ContentType = 'text/html'; ContentEncoding = '' } }
            return [pscustomobject]@{ Bytes = $gzBytes; ContentType = 'application/gzip'; ContentEncoding = 'gzip' }
          } } | Should -Throw '*storageReadback.latestHashMismatch*'

      # Reject missing gzip Content-Encoding on archive
      { Test-AutomationStorageReadback `
          -StorageAccountName 'stmaesterlab01' `
          -ArchiveBlobName 'maester-report-2026-12-07-040000.html.gz' `
          -ExpectedReportSha256 $expectedSha `
          -FetchBlob {
            param($container, $blob)
            if ($container -eq 'latest') { return [pscustomobject]@{ Bytes = $reportBytes; ContentType = 'text/html'; ContentEncoding = '' } }
            return [pscustomobject]@{ Bytes = $gzBytes; ContentType = 'application/gzip'; ContentEncoding = '' }
          } } | Should -Throw '*storageReadback.archiveContentEncoding*'
    }
  }

  Context 'End-to-end producer-to-reader contract (mixed full-discovery and 21+ explicit test IDs)' {
    BeforeAll {
      $script:producerHelper = Join-Path $TestDrive 'Invoke-ProducerGate.ps1'
      $runnerPath = Join-Path $script:repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1'
      $tokens = $null; $parseErrors = $null
      $ast = [Management.Automation.Language.Parser]::ParseFile($runnerPath, [ref]$tokens, [ref]$parseErrors)
      if ($parseErrors.Count) { throw 'Runbook has parse errors.' }
      $validatorAst = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-MaesterNativeAssessmentResult' }, $true)
      $helperScript = @'
param(
  [Parameter(Mandatory)][string]$ReportJsonPath,
  [Parameter(Mandatory)][string]$HtmlPath,
  [Parameter(Mandatory)][string]$JunitPath,
  [string]$RequestedTestIdsCsv = ''
)
$ErrorActionPreference = 'Stop'
'@ + "`n" + $validatorAst.Extent.Text + "`n" + @'
$report = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $ReportJsonPath -Raw) -NoEnumerate
$reqIds = if ([string]::IsNullOrWhiteSpace($RequestedTestIdsCsv)) { @() } else { @($RequestedTestIdsCsv -split ',' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
$validated = Assert-MaesterNativeAssessmentResult -RawOutput @($report) -OutputHtmlPath $HtmlPath -OutputJsonPath $ReportJsonPath -OutputJunitPath $JunitPath `
  -RequestedTestIds $reqIds -EnabledWorkloads @('Entra') -WorkloadConnections @{ Entra = $true }
$validated | ConvertTo-Json -Depth 12 -Compress
'@
      Set-Content -LiteralPath $script:producerHelper -Value $helperScript

      function Write-ProducerArtifacts {
        param([object[]]$Rows, [string]$Dir)
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $report = [pscustomobject]@{
          CatalogVersion   = '3.0.0'
          SchemaVersion    = '2.1'
          TotalCount       = $Rows.Count
          PassedCount      = @($Rows | Where-Object Result -CEQ 'Passed').Count
          FailedCount      = @($Rows | Where-Object Result -CEQ 'Failed').Count
          ErrorCount       = @($Rows | Where-Object Result -CEQ 'Error').Count
          SkippedCount     = @($Rows | Where-Object Result -CEQ 'Skipped').Count
          NotRunCount      = @($Rows | Where-Object Result -CEQ 'NotRun').Count
          InvestigateCount = @($Rows | Where-Object Result -CEQ 'Investigate').Count
          Tests            = $Rows
        }
        $json = $report | ConvertTo-Json -Depth 10 -Compress
        $utf8 = [Text.Encoding]::UTF8.GetBytes($json)
        $ms = [IO.MemoryStream]::new()
        try {
          $gz = [IO.Compression.GzipStream]::new($ms, [IO.Compression.CompressionMode]::Compress, $true)
          try { $gz.Write($utf8, 0, $utf8.Length) } finally { $gz.Dispose() }
          $b64 = [Convert]::ToBase64String($ms.ToArray())
        } finally { $ms.Dispose() }
        $html = "<!doctype html><html><body><script type=`"application/octet-stream`" id=`"maester-report-data`" data-encoding=`"gzip+base64`">$b64</script></body></html>"
        $cases = foreach ($r in $Rows) {
          if ($r.Result -ceq 'NotRun') { continue }
          $cls = [Security.SecurityElement]::Escape([string]$r.Block)
          $nm = [Security.SecurityElement]::Escape("$($r.Block).$($r.Name)")
          switch ($r.Result) {
            'Failed'  { "<testcase classname=`"$cls`" name=`"$nm`"><failure message=`"finding`"/></testcase>" }
            'Skipped' { "<testcase classname=`"$cls`" name=`"$nm`"><skipped message=`"skipped`"/></testcase>" }
            default   { "<testcase classname=`"$cls`" name=`"$nm`"/>" }
          }
        }
        $caseList = @($cases)
        $junit = "<testsuites><testsuite name=`"Maester`" tests=`"$($caseList.Count)`" errors=`"0`">$($caseList -join '')</testsuite></testsuites>"
        $htmlPath = Join-Path $Dir 'report.html'
        $jsonPath = Join-Path $Dir 'report.json'
        $junitPath = Join-Path $Dir 'report.xml'
        Set-Content -LiteralPath $htmlPath -Value $html
        Set-Content -LiteralPath $jsonPath -Value $json
        Set-Content -LiteralPath $junitPath -Value $junit
        return [pscustomobject]@{ Report = $report; HtmlPath = $htmlPath; JsonPath = $jsonPath; JunitPath = $junitPath }
      }
    }

    It 'accepts mixed full-discovery including skipped ActiveDirectory rows from producer through Read-AutomationJobEvidence' {
      $rows = @(
        [pscustomobject]@{ Id = 'MT.1068'; Block = 'Entra ID'; Name = 'MT.1068: Tenant creation'; Service = @('Graph'); Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
        [pscustomobject]@{ Id = 'MT.1069'; Block = 'Entra ID'; Name = 'MT.1069: Group creation'; Service = @('Graph'); Format = 'Native'; Result = 'Failed'; ReasonCode = $null }
        [pscustomobject]@{ Id = 'AD-CFG-01'; Block = 'Active Directory'; Name = 'AD-CFG-01: Tombstone'; Service = @('ActiveDirectory'); Format = 'Native'; Result = 'Skipped'; ReasonCode = 'ServiceNotConnected' }
        [pscustomobject]@{ Id = 'AD-CFG-02'; Block = 'Active Directory'; Name = 'AD-CFG-02: Recycle Bin'; Service = @('ActiveDirectory'); Format = 'Native'; Result = 'Skipped'; ReasonCode = 'ServiceNotConnected' }
        [pscustomobject]@{ Id = 'MT.1080'; Block = 'SharePoint'; Name = 'MT.1080: SPO check'; Service = @('SharePointOnline'); Format = 'Native'; Result = 'Skipped'; ReasonCode = 'ServiceNotConnected' }
      )
      $art = Write-ProducerArtifacts -Rows $rows -Dir (Join-Path $TestDrive 'mixed-discovery')
      $rawOut = & pwsh -NoProfile -File $script:producerHelper -ReportJsonPath $art.JsonPath -HtmlPath $art.HtmlPath -JunitPath $art.JunitPath
      $LASTEXITCODE | Should -Be 0
      $validated = ($rawOut -join '') | ConvertFrom-Json -AsHashtable
      $validated.Workloads.ContainsKey('ActiveDirectory') | Should -BeFalse
      $validated.Workloads['Other'].SkippedCount | Should -Be 3
      $validated.Workloads['Entra'].CompletedCount | Should -Be 2

      $jobId = '44444444-4444-4444-8444-444444444444'
      $now = [datetimeoffset]::UtcNow
      $pkgs = [ordered]@{}
      foreach ($name in @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')) { $pkgs[$name] = $script:packages[$name] }
      $receipt = [ordered]@{
        SchemaVersion  = 2
        Kind           = 'Maester.AssessmentReceipt'
        RequestedJobId = $jobId
        StartedAt      = $now.AddSeconds(-10).ToString('o')
        CompletedAt    = $now.ToString('o')
        Runtime        = [ordered]@{ PowerShell = '7.6.6'; DotNet = '10.0.12'; Edition = 'Core'; PesterLoaded = $true; Packages = $pkgs }
        Assessment     = [ordered]@{
          Outcome             = 'Completed'
          CatalogVersion      = $validated.CatalogVersion
          ReportSchemaVersion = $validated.ReportSchemaVersion
          Counts              = $validated.Counts
          Workloads           = $validated.Workloads
          SkipReasons         = $validated.SkipReasons
          ReportSha256        = $validated.ReportSha256
          JunitSha256         = $validated.JunitSha256
        }
        Publication    = [ordered]@{ Archive = 'Published'; ArchiveBlobName = 'maester-report-2026-12-07-043000.html.gz'; Latest = 'Published'; WebApp = 'Disabled'; Mail = 'Disabled' }
      }
      $line = 'MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receipt | ConvertTo-Json -Depth 10 -Compress)
      $ev = Read-AutomationJobEvidence -Output $line -JobContent $script:runbookContent -ExpectedContent $script:runbookContent `
        -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectStorage
      $ev.WorkloadCoverageVerified | Should -BeTrue
      $ev.Receipt.Assessment.Workloads['Other'].SkippedCount | Should -Be 3
    }

    It 'preserves all 25 explicitly requested test IDs from producer through Read-AutomationJobEvidence without 20-item truncation' {
      $requestedIds = @(1..25 | ForEach-Object { "MT.$(1000 + $_)" })
      $rows = @($requestedIds | ForEach-Object {
        [pscustomobject]@{ Id = $_; Block = 'Entra ID'; Name = "$($_): Explicit check"; Service = @('Graph'); Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
      })
      $art = Write-ProducerArtifacts -Rows $rows -Dir (Join-Path $TestDrive 'explicit-25')
      $rawOut = & pwsh -NoProfile -File $script:producerHelper -ReportJsonPath $art.JsonPath -HtmlPath $art.HtmlPath -JunitPath $art.JunitPath -RequestedTestIdsCsv ($requestedIds -join ',')
      $LASTEXITCODE | Should -Be 0
      $validated = ($rawOut -join '') | ConvertFrom-Json -AsHashtable
      @($validated.Workloads['Entra'].CompletedIds).Count | Should -Be 25

      $jobId = '55555555-5555-4555-8555-555555555555'
      $now = [datetimeoffset]::UtcNow
      $pkgs = [ordered]@{}
      foreach ($name in @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')) { $pkgs[$name] = $script:packages[$name] }
      $receipt = [ordered]@{
        SchemaVersion  = 2
        Kind           = 'Maester.AssessmentReceipt'
        RequestedJobId = $jobId
        StartedAt      = $now.AddSeconds(-10).ToString('o')
        CompletedAt    = $now.ToString('o')
        Runtime        = [ordered]@{ PowerShell = '7.6.6'; DotNet = '10.0.12'; Edition = 'Core'; PesterLoaded = $true; Packages = $pkgs }
        Assessment     = [ordered]@{
          Outcome             = 'Completed'
          CatalogVersion      = $validated.CatalogVersion
          ReportSchemaVersion = $validated.ReportSchemaVersion
          Counts              = $validated.Counts
          Workloads           = $validated.Workloads
          SkipReasons         = $validated.SkipReasons
          ReportSha256        = $validated.ReportSha256
          JunitSha256         = $validated.JunitSha256
        }
        Publication    = [ordered]@{ Archive = 'Published'; ArchiveBlobName = 'maester-report-2026-12-07-043500.html.gz'; Latest = 'Published'; WebApp = 'Disabled'; Mail = 'Disabled' }
      }
      $line = 'MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receipt | ConvertTo-Json -Depth 10 -Compress)
      $ev = Read-AutomationJobEvidence -Output $line -JobContent $script:runbookContent -ExpectedContent $script:runbookContent `
        -JobId $jobId -NotBefore $now.AddMinutes(-1) -ExpectStorage -ExpectedTestIds $requestedIds
      $ev.WorkloadCoverageVerified | Should -BeTrue
      @($ev.Receipt.Assessment.Workloads['Entra'].CompletedIds).Count | Should -Be 25
    }
  }
}
