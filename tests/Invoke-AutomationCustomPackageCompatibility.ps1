#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = [IO.Directory]::CreateTempSubdirectory('automation-custom-offline-').FullName
$global:AutomationCustomTransportAttempts = 0
function Set-TransportTripwires {
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Connect-AzAccount','Connect-MgGraph','Invoke-MgGraphRequest','Send-MtMail','Send-MtTeamsMessage','Install-Module','az') {
    Set-Item "function:global:$command" -Value { $global:AutomationCustomTransportAttempts++; throw 'OFFLINE_TRANSPORT_FORBIDDEN' }
  }
}
Set-TransportTripwires
try {
  Import-Module (Join-Path $repo 'scripts/Maester.CustomTests.psm1') -Force
  $source = Join-Path $work 'reviewed'
  $null = New-Item -ItemType Directory -Path $source
  @'
BeforeAll { . (Join-Path $PSScriptRoot 'Arithmetic.ps1') }
Describe 'Inert reviewed package' {
  It 'CUSTOM.FIXTURE.1: Arithmetic via a reviewed helper' { Get-FixtureNumber | Should -Be 42 }
}
'@ | Set-Content (Join-Path $source 'Arithmetic.Tests.ps1')
  'function Get-FixtureNumber { 6 * 7 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $tenant = [guid]'11111111-1111-4111-8111-111111111111'
  $subscription = [guid]'22222222-2222-4222-8222-222222222222'
  $approved = New-MaesterCustomPackage $source (Join-Path $work 'approved') FIXTURE https://example.org/synthetic ('a' * 40) $tenant $subscription
  $moduleRoot = Join-Path $work 'Modules'
  $runbook = Join-Path $repo 'scripts/Invoke-MaesterAutomationRunbook.ps1'
  $ast = [Management.Automation.Language.Parser]::ParseFile($runbook, [ref]$null, [ref]$null)
  $runtimeTable = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$runtimePackages'
  }, $true)
  $runtimeImport = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Import-LockedRuntimeModule'
  }, $true)
  if (-not $runtimeTable -or -not $runtimeImport) { throw 'Could not find the maintained runbook modules or pins.' }
  . ([scriptblock]::Create($runtimeTable.Extent.Text))
  $legacyMaester = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$legacyMaesterPackage'
  }, $true)
  $runtimePackages.Maester = $legacyMaester.Right.Expression.SafeGetValue()
  . ([scriptblock]::Create($runtimeImport.Extent.Text))
  foreach ($module in 'Pester','Microsoft.Graph.Authentication','Maester') {
    Import-LockedRuntimeModule -Name $module -PackageLock $runtimePackages -DestinationRoot $moduleRoot -PackageDirectory $ModulePackageDirectory
  }
  $runtimeMaester = (Get-Command Invoke-Maester -ErrorAction Stop).Module
  if ($runtimeMaester.ModuleBase -cne (Join-Path $moduleRoot 'Maester/2.2.0') -or $runtimeMaester.Version -ne [version]'2.2.0') {
    throw 'The compatibility assessment did not select the locked Maester module.'
  }
  Set-TransportTripwires
  $package = Read-MaesterCustomPackage $approved.Path $approved.ManifestSha256
  Assert-MaesterCustomTarget $package $tenant $tenant $subscription
  $locked = Join-Path $runtimeMaester.ModuleBase 'maester-tests'
  $copy = Join-Path $work 'full-composite'
  Copy-Item -LiteralPath $locked -Destination $copy -Recurse
  $inventory = Add-MaesterCustomTests $package $copy
  $lockedCount = @(Get-ChildItem -LiteralPath $locked -File -Recurse -Filter '*.Tests.ps1').Count
  if ($lockedCount -eq 0 -or @(Get-ChildItem -LiteralPath $copy -File -Recurse -Filter '*.Tests.ps1').Count -ne ($lockedCount + 1)) {
    throw 'Locked test inventory was not preserved.'
  }
  foreach ($file in Get-ChildItem -LiteralPath $locked -File -Recurse -Force) {
    $relative = [IO.Path]::GetRelativePath($locked, $file.FullName)
    if ((Get-FileHash -LiteralPath $file.FullName).Hash -cne $inventory[$relative]) {
      throw 'The built-in tests changed during packaging.'
    }
  }

  # Full built-in discovery would exercise service hooks. Run only a
  # synthetic built-in and the verified package through the production adapter.
  $synthetic = Join-Path $work 'synthetic-built-in'
  $null = New-Item -ItemType Directory -Path $synthetic
  "Describe 'Offline built-in' { It 'OFFLINE.BUILTIN.1: Inert built-in' { 1 | Should -Be 1 } }" |
    Set-Content (Join-Path $synthetic 'BuiltIn.Tests.ps1')
  $options = @{
    OutputFolder = Join-Path $work 'reports'
    NonInteractive = $true
    SkipGraphConnect = $true
    PesterConfiguration = [PesterConfiguration]@{ TestRegistry = @{ Enabled = $false } }
  }
  # Invoke the rendered runbook's exact approved report path with the real
  # verifier and assessment adapter. The synthetic suite replaces tenant tests.
  $archiveId = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Storage/storageAccounts/fixturearchive"
  $render = @{
    PackageRoot = $approved.Path
    ApprovedManifestSha256 = $approved.ManifestSha256
    StorageAccountResourceId = $archiveId
    OutputPath = Join-Path $work 'approved-runbook.ps1'
  }
  $rendered = & (Join-Path $repo 'scripts/New-MaesterAutomationCustomRunbook.ps1') @render
  $generated = Get-Content -LiteralPath $rendered.Path -Raw
  $runtimeStart = $generated.IndexOf('$runtimePackages = @{', [StringComparison]::Ordinal)
  $bodyStart = $generated.IndexOf('if ($approvedCustomRequested) {', $generated.IndexOf('Write-Output "Using Maester test path:'))
  $bodyEnd = $generated.IndexOf('$tempRoot = Join-Path -Path $env:TEMP', $bodyStart)
  $cleanupStart = $generated.LastIndexOf("finally {`n  if (", [StringComparison]::Ordinal)
  if ($runtimeStart -lt 0 -or $bodyStart -lt 0 -or $bodyEnd -le $bodyStart -or $cleanupStart -le $bodyEnd) {
    throw 'Could not isolate production runbook approval, archive and cleanup.'
  }

  foreach ($functionName in 'Assert-ApprovedAutomationReportTarget','Set-BlobContent','Compress-GzipFile') {
    $functionAst = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $functionName
    }, $true)
    . ([scriptblock]::Create($functionAst.Extent.Text))
  }
  $global:AutomationFixtureSubscription = $subscription.ToString('D')
  $global:AutomationFixtureTenant = $tenant.ToString('D')
  $global:AutomationFixtureArchiveId = $archiveId
  $global:AutomationFixtureWrites = 0
  $global:AutomationFixtureArchiveBlob = $null
  $global:AutomationFixtureReads = 0
  $global:AutomationFixtureChangeTarget = $false
  function Get-PlainToken {
    param([string]$ResourceUrl,[string]$ExpectedTenantId)
    if ($ExpectedTenantId -cne $global:AutomationFixtureTenant -or $ResourceUrl -cnotin @('https://management.azure.com/','https://storage.azure.com/')) {
      throw 'Unscoped fixture token request.'
    }
    'synthetic-authentication'
  }
  function global:Invoke-RestMethod {
    param($Method,$Uri,$Headers,$InFile,$ContentType)
    if ($Method -ceq 'Get') {
      $global:AutomationFixtureReads++
      if ($Uri -ceq "https://management.azure.com/subscriptions/$($global:AutomationFixtureSubscription)?api-version=2022-12-01") {
        return @{ subscriptionId=$global:AutomationFixtureSubscription; tenantId=$global:AutomationFixtureTenant; state='Enabled' }
      }
      if ($Uri -ceq "https://management.azure.com$($global:AutomationFixtureArchiveId)?api-version=2023-05-01") {
        return @{ id=$global:AutomationFixtureArchiveId; properties=@{ allowBlobPublicAccess=($global:AutomationFixtureChangeTarget -and $global:AutomationFixtureReads -eq 4) } }
      }
    }
    if ($Method -ceq 'Put' -and $Uri -cmatch '^https://fixturearchive\.blob\.core\.windows\.net/archive/maester-custom-[0-9a-f]{64}-[0-9a-f]{32}\.html\.gz\z' -and
        $Headers['If-None-Match'] -ceq '*' -and $Headers['x-ms-blob-content-encoding'] -ceq 'gzip' -and
        $ContentType -ceq 'application/gzip' -and $global:AutomationFixtureReads -eq 4) {
      $date = [datetimeoffset]::ParseExact($Headers['x-ms-date'], 'R', [Globalization.CultureInfo]::InvariantCulture)
      if ([math]::Abs(([datetimeoffset]::UtcNow - $date).TotalSeconds) -gt 30) { throw 'Archive request has a stale date.' }
      $inputStream = [IO.File]::OpenRead($InFile)
      try {
        $gzip = [IO.Compression.GzipStream]::new($inputStream, [IO.Compression.CompressionMode]::Decompress)
        try {
          $reader = [IO.StreamReader]::new($gzip)
          try { $html = $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally { $gzip.Dispose() }
      } finally { $inputStream.Dispose() }
      if ($html -notmatch 'CUSTOM\.FIXTURE\.1') { throw 'Approved report omitted the executed case.' }
      $global:AutomationFixtureArchiveBlob = ([uri]$Uri).Segments[-1]
      $global:AutomationFixtureWrites++
      return
    }
    $global:AutomationCustomTransportAttempts++
    throw 'OFFLINE_TRANSPORT_FORBIDDEN'
  }
  $activation = $generated.Substring(0,$runtimeStart)
  $reporting = $generated.Substring($bodyStart,$bodyEnd-$bodyStart)
  $cleanup = $generated.Substring($cleanupStart)
  $productionScript = [scriptblock]::Create($activation + "`n" + '$testsPath = $synthetic' + "`n" + $reporting + "`n}`n" + $cleanup)
  $runOutput = @(& $productionScript -ApprovedCustomManifestSha256 $approved.ManifestSha256)
  $receipt = $runOutput[-1] | ConvertFrom-Json
  if ($global:AutomationFixtureWrites -ne 1 -or $receipt.status -cne 'Archived' -or
      $receipt.archiveBlob -cne $global:AutomationFixtureArchiveBlob -or
      $receipt.manifestSha256 -cne $approved.ManifestSha256 -or $receipt.archiveSha256 -cne $approved.ArchiveSha256 -or
      $receipt.executed -ne 1) {
    throw 'Rendered runbook did not publish a verified receipt for its exact private archive object.'
  }
  $global:AutomationFixtureChangeTarget = $true
  $global:AutomationFixtureReads = 0
  $mismatch = $null
  try { $null = & $productionScript -ApprovedCustomManifestSha256 $approved.ManifestSha256 }
  catch { $mismatch = $_.Exception.Message }
  if ($mismatch -cne 'custom.approvedArchiveMismatch' -or $global:AutomationFixtureWrites -ne 1) {
    throw 'The rendered runbook did not stop publication after the approved storage readback changed.'
  }
  Set-TransportTripwires
  Import-Module (Join-Path $repo 'scripts/Maester.CustomTests.psm1') -Force
  $privateBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-automation-custom-*' | Sort-Object Name | ForEach-Object Name)
  $assessment = Invoke-MaesterAutomationCustomAssessment $package $synthetic $options
  if ($assessment.Evidence.DiscoveredCount -ne 1 -or $assessment.Evidence.ExecutedCount -ne 1 -or
      $assessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Passed' -or
      -not (Test-Path -LiteralPath $assessment.ReportPath -PathType Leaf)) { throw 'Actual Maester did not execute and report the inert package.' }
  $json = Get-ChildItem -LiteralPath $options.OutputFolder -Filter '*.json' -File | Select-Object -First 1
  $counts = Get-Content -LiteralPath $json.FullName -Raw | ConvertFrom-Json
  if ($counts.PassedCount -ne 2 -or $counts.TotalCount -ne 2) { throw 'Unexpected built-in and custom test accounting.' }

  'function Get-FixtureNumber { 41 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $finding = New-MaesterCustomPackage $source (Join-Path $work 'finding') FIXTURE https://example.org/synthetic ('c' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'finding-reports'
  $policyAssessment = Invoke-MaesterAutomationCustomAssessment (Read-MaesterCustomPackage $finding.Path $finding.ManifestSha256) $synthetic $options
  if ($policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Failed' -or $policyAssessment.FailedCount -ne 1 -or
      -not (Test-Path -LiteralPath $policyAssessment.ReportPath -PathType Leaf)) {
    throw 'A normal policy assertion failure did not survive as a reported finding.'
  }

  'function Get-FixtureNumber { throw [IO.IOException]::new("offline synthetic execution error") }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $bad = New-MaesterCustomPackage $source (Join-Path $work 'failure') FIXTURE https://example.org/synthetic ('b' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'failed-reports'
  $failure = $null
  try { $null = Invoke-MaesterAutomationCustomAssessment (Read-MaesterCustomPackage $bad.Path $bad.ManifestSha256) $synthetic $options }
  catch { $failure = $_.Exception.Message }
  if ($failure -cnotin @('custom.assessmentExecutionFailed','custom.assessmentInvalid')) {
    throw "Unexpected failure classification: $failure"
  }
  'function Get-FixtureNumber { Write-Error "offline synthetic nonterminating error" -ErrorAction Continue; 42 }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $nonterminating = New-MaesterCustomPackage $source (Join-Path $work 'nonterminating') FIXTURE https://example.org/synthetic ('d' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'nonterminating-reports'
  $nonterminatingFailure = $null
  try {
    $null = Invoke-MaesterAutomationCustomAssessment (Read-MaesterCustomPackage $nonterminating.Path $nonterminating.ManifestSha256) $synthetic $options
  }
  catch { $nonterminatingFailure = $_.Exception.Message }
  if ($nonterminatingFailure -cne 'custom.assessmentExecutionFailed') {
    throw "Nonterminating test error escaped rejection: $nonterminatingFailure"
  }
  $privateAfter = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-automation-custom-*' | Sort-Object Name | ForEach-Object Name)
  if (($privateBefore -join ',') -cne ($privateAfter -join ',') -or $global:AutomationCustomTransportAttempts -ne 0) {
    throw 'Offline transport or private staging cleanup failed.'
  }
  [ordered]@{
    Maester = $runtimeMaester.Version.ToString()
    BuiltInTestsPreserved = $lockedCount
    Passed = $counts.PassedCount
    Custom = $assessment.Evidence
    PolicyFinding = $policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1']
    ExecutionFailure = $failure
    NonterminatingFailure = $nonterminatingFailure
    RenderedArchiveWrites = $global:AutomationFixtureWrites
    ChangedArchiveRejected = $true
    TransportAttempts = $global:AutomationCustomTransportAttempts
    CleanedPrivateStaging = $true
  } | ConvertTo-Json -Depth 7
}
finally {
  [IO.Directory]::Delete($work, $true)
}
