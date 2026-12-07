#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)]
  [string]$PackageDirectory
)

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSEdition -ne 'Core' -or $PSVersionTable.PSVersion.PreReleaseLabel -or [Environment]::Version.Major -ne 10) {
  throw 'Run the offline qualification on stable PowerShell 7.6 or later with .NET 10.'
}
if (Get-Module Maester, Microsoft.Graph.Authentication, Pester) {
  throw 'Start qualification in a fresh pwsh -NoProfile process.'
}
$PackageDirectory = (Resolve-Path -LiteralPath $PackageDirectory).ProviderPath

# Exercise the exact byte verifier, lock, and native result validator from the maintained runbook.
$runbook = Join-Path $PSScriptRoot '../../scripts/Invoke-MaesterAutomationRunbook.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($runbook, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'The maintained runbook does not parse.' }
$lock = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$runtimePackages'
  }, $true).Right.Expression.SafeGetValue()
if ($lock.ContainsKey('Pester')) { throw 'The maintained Maester 3.0.0 runbook lock must not include Pester.' }
if ($lock.Maester.Version -cne '3.0.0' -or
    $lock.Maester.Sha256 -ine '56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10') {
  throw 'The maintained runbook does not pin the verified Maester 3.0.0 Gallery digest.'
}
$loader = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Import-LockedRuntimeModule'
  }, $true)
$validator = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-MaesterNativeAssessmentResult'
  }, $true)
. ([scriptblock]::Create($loader.Extent.Text))
. ([scriptblock]::Create($validator.Extent.Text))

function Invoke-NativeAssessment {
  param([hashtable]$Parameters, [string]$ReportDirectory)

  New-Item -ItemType Directory -Path $ReportDirectory | Out-Null
  $htmlPath = Join-Path $ReportDirectory 'TestResults.html'
  $jsonPath = Join-Path $ReportDirectory 'TestResults.json'
  $junitPath = Join-Path $ReportDirectory 'TestResults.xml'
  $output = @(Maester\Invoke-Maester @Parameters -NonInteractive -PassThru -OutputMode Plain -DisableTelemetry -SkipVersionCheck `
      -OutputHtmlFile $htmlPath -OutputJsonFile $jsonPath -Config @{ Output = @{ TestResult = @{ Path = $junitPath; Format = 'JUnitXml' } } } `
      -ErrorAction Continue 2>&1)
  $invocationErrors = @($output | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
  $results = @($output | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] })
  if ($invocationErrors.Count) { throw "Maester emitted $($invocationErrors.Count) invocation errors." }
  if ($results.Count -ne 1 -or $results[0].CatalogVersion -ne '3.0.0' -or $results[0].SchemaVersion -ne '2.1') {
    throw 'Expected one Maester 3.0.0 result with report schema 2.1.'
  }
  $expectedPaths = @($htmlPath, $jsonPath)
  if (-not $Parameters.DryRun) { $expectedPaths += $junitPath }
  foreach ($path in $expectedPaths) {
    if ((Get-Item -LiteralPath $path).Length -le 0) { throw "Maester produced an empty artifact at '$path'." }
  }
  $result = $results[0]
  $json = Get-Content -LiteralPath $jsonPath -Raw | ConvertFrom-Json
  if ($json.SchemaVersion -ne $result.SchemaVersion -or $json.CatalogVersion -ne $result.CatalogVersion) {
    throw 'Maester JSON schema or catalog version differs from the returned result.'
  }
  foreach ($report in $result, $json) {
    $rows = @($report.Tests | Where-Object { $null -ne $_ })
    if ($rows.Count -eq 0 -or $rows.Count -ne $report.TotalCount) { throw 'Maester returned an empty or incomplete test inventory.' }
    if (@($rows | Where-Object { -not $_.Id -or $_.Result -cnotin 'Passed', 'Failed', 'Error', 'Skipped', 'NotRun', 'Investigate' }).Count) {
      throw 'Maester returned an invalid test row.'
    }
    foreach ($status in 'Passed', 'Failed', 'Error', 'Skipped', 'NotRun', 'Investigate') {
      if ($null -eq $report."${status}Count" -or $report."${status}Count" -ne @($rows | Where-Object Result -CEQ $status).Count) {
        throw "Maester $status count disagrees with test rows."
      }
    }
  }
  $differences = Compare-Object @($result.Tests | ForEach-Object { "$($_.Id)|$($_.Result)" }) @($json.Tests | ForEach-Object { "$($_.Id)|$($_.Result)" }) -CaseSensitive
  if ($differences) { throw 'Maester JSON rows disagree with the returned result.' }

  $junit = if (-not $Parameters.DryRun) { [xml](Get-Content -LiteralPath $junitPath -Raw) }
  [pscustomobject]@{
    RawOutput = $output
    Result    = $result
    JUnit     = $junit
    HtmlPath  = $htmlPath
    JsonPath  = $jsonPath
    JunitPath = $junitPath
  }
}

function Get-ExpectedQualificationRow {
  param($Result, [string]$Id, [string]$Outcome)

  $rows = @($Result.Tests | Where-Object Id -CEQ $Id)
  if ($rows.Count -ne 1 -or $rows[0].Result -cne $Outcome) {
    throw "Expected exactly one row for '$Id' with result '$Outcome'."
  }
  $rows[0]
}

$root = Join-Path ([IO.Path]::GetTempPath()) "maester3-qualification-$([guid]::NewGuid())"
$moduleRoot = Join-Path $root 'modules'
$previousModulePath = $env:PSModulePath
$isolatedModulePath = "$moduleRoot$([IO.Path]::PathSeparator)$PSHOME/Modules"
try {
  New-Item -ItemType Directory -Path $moduleRoot -Force | Out-Null
  $env:PSModulePath = $isolatedModulePath
  foreach ($name in 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester') {
    Import-LockedRuntimeModule -Name $name -PackageLock $lock -DestinationRoot $moduleRoot -PackageDirectory $PackageDirectory
  }
  # Az.Accounts can restore other search paths on import. Reset before discovery.
  $env:PSModulePath = $isolatedModulePath
  if (Get-Module Pester -ListAvailable) { throw 'Qualification requires Pester to be absent.' }

  $empty = New-Item -ItemType Directory -Path (Join-Path $root empty)
  $builtIn = Invoke-NativeAssessment -Parameters @{ Path = $empty.FullName; DryRun = $true; SkipGraphConnect = $true } -ReportDirectory (Join-Path $root builtin)
  $readyCount = @($builtIn.Result.Tests | Where-Object ReasonCode -EQ DryRun).Count
  $defaultPack = @($builtIn.Result.Tests | Where-Object Id -EQ 'ZTA')
  if ($readyCount -eq 0 -or $builtIn.Result.ErrorCount -or $defaultPack.Count -ne 1 -or $defaultPack[0].ReasonCode -ne 'LongRunning') {
    throw 'Built-in discovery did not produce an error-free plan with the long-running ZTA test excluded.'
  }
  $pack = Invoke-NativeAssessment -Parameters @{ Path = $empty.FullName; DryRun = $true; SkipGraphConnect = $true; Pack = 'ZTA'; SkipBuiltIn = $true } -ReportDirectory (Join-Path $root pack)
  if ($pack.Result.TotalCount -ne 1 -or $pack.Result.Tests[0].Id -ne 'ZTA' -or $pack.Result.Tests[0].ReasonCode -ne 'ServiceNotConnected') {
    throw 'The explicit ZTA pack was not discovered in isolation.'
  }

  $custom = New-Item -ItemType Directory -Path (Join-Path $root 'tests/Custom') -Force
  foreach ($outcome in 'Passed', 'Failed', 'Error') {
    $body = @{ Passed = 'return $true'; Failed = 'return $false'; Error = "throw 'Synthetic native error'" }[$outcome]
    @"
function Test-Qualification$outcome {
    [MaesterTest(Id = 'QUAL.$outcome', Title = 'Qualification $outcome')]
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    $body
}
"@ | Set-Content -LiteralPath (Join-Path $custom.FullName "Test.QUAL.$outcome.ps1")
    "Offline native qualification fixture for $outcome." | Set-Content -LiteralPath (Join-Path $custom.FullName "Test.QUAL.$outcome.md")
  }
  $valid = Invoke-NativeAssessment -Parameters @{ Path = $custom.FullName; SkipBuiltIn = $true; TestId = 'QUAL.Passed', 'QUAL.Failed' } -ReportDirectory (Join-Path $root valid)
  $verifiedBytes = $null
  $validated = Assert-MaesterNativeAssessmentResult -RawOutput $valid.RawOutput -OutputHtmlPath $valid.HtmlPath -OutputJsonPath $valid.JsonPath -OutputJunitPath $valid.JunitPath -RequestedTestIds @('QUAL.Passed', 'QUAL.Failed') -VerifiedReportBytes ([ref]$verifiedBytes)
  if ($validated.Counts.PassedCount -ne 1 -or $validated.Counts.FailedCount -ne 1 -or $null -eq $verifiedBytes -or $verifiedBytes.Length -le 0) {
    throw 'Production native validator returned unexpected counts or empty verified byte snapshot.'
  }
  $nonEntraRejected = try {
    Assert-MaesterNativeAssessmentResult -RawOutput $valid.RawOutput -OutputHtmlPath $valid.HtmlPath -OutputJsonPath $valid.JsonPath -OutputJunitPath $valid.JunitPath | Out-Null
    ''
  } catch { $_.Exception.Message }
  if ($nonEntraRejected -notlike "*Enabled workload 'Entra' completed zero assessment rows*") {
    throw "Production gate unexpectedly allowed non-catalog custom rows to satisfy Entra workload gate: $nonEntraRejected"
  }

  # Verify real-package catalog provenance with the pinned Maester 3.0.0 module loaded:
  # genuine MT.1068 provenance (Block='Entra ID', Format='Native', Source='Maester', Suite='Maester')
  # satisfies Entra, while spoofed Source='Custom'/Suite='Custom' or Format=$null is rejected.
  $maesterLoaded = Get-Module -Name Maester | Where-Object { $_.Version -eq [version]'3.0.0' } | Select-Object -First 1
  foreach ($provCase in @(
    @{ Name = 'genuine'; Format = 'Native'; Source = 'Maester'; Suite = 'Maester'; ShouldPass = $true }
    @{ Name = 'spoof-custom'; Format = 'Native'; Source = 'Custom'; Suite = 'Custom'; ShouldPass = $false }
    @{ Name = 'spoof-null-format'; Format = $null; Source = 'Maester'; Suite = 'Maester'; ShouldPass = $false }
  )) {
    $caseDir = New-Item -ItemType Directory -Path (Join-Path $root "prov-$($provCase.Name)") -Force
    $caseHtml = Join-Path $caseDir.FullName 'TestResults.html'
    $caseJson = Join-Path $caseDir.FullName 'TestResults.json'
    $caseJunit = Join-Path $caseDir.FullName 'TestResults.xml'
    $caseResult = [pscustomobject]@{
      SchemaVersion    = '2.1'
      CatalogVersion   = '3.0.0'
      EndOfJson        = 'EndOfJson'
      Result           = 'Passed'
      TotalCount       = 1
      PassedCount      = 1
      FailedCount      = 0
      ErrorCount       = 0
      SkippedCount     = 0
      NotRunCount      = 0
      InvestigateCount = 0
      Tests            = @(
        [pscustomobject]@{
          Id         = 'MT.1068'
          Name       = 'MT.1068: Tenant creation should be restricted'
          Block      = 'Entra ID'
          Format     = $provCase.Format
          Source     = $provCase.Source
          Suite      = $provCase.Suite
          Result     = 'Passed'
          ReasonCode = $null
          ReasonDetail = $null
          Duration   = '00:00:00.0100000'
        }
      )
    }
    ($caseResult | ConvertTo-Json -Depth 5 -WarningAction SilentlyContinue) | Out-File -FilePath $caseJson -Encoding utf8
    (Maester\Get-MtHtmlReport -MaesterResults $caseResult -RedactUserIdentity None) | Out-File -FilePath $caseHtml -Encoding utf8
    & $maesterLoaded { param($r, $p) Export-MtTestResultXml -MaesterResults $r -Path $p -Format JUnitXml -ErrorAction Stop } $caseResult $caseJunit
    if ($provCase.ShouldPass) {
      $provValidated = Assert-MaesterNativeAssessmentResult -RawOutput @($caseResult) -OutputHtmlPath $caseHtml -OutputJsonPath $caseJson -OutputJunitPath $caseJunit -EnabledWorkloads @('Entra') -WorkloadConnections @{ Entra = $true }
      if ($provValidated.Workloads['Entra'].CompletedCount -ne 1) {
        throw 'Production gate did not credit genuine pinned-catalog MT.1068 to Entra.'
      }
    }
    else {
      $spoofRejected = try {
        Assert-MaesterNativeAssessmentResult -RawOutput @($caseResult) -OutputHtmlPath $caseHtml -OutputJsonPath $caseJson -OutputJunitPath $caseJunit -EnabledWorkloads @('Entra') -WorkloadConnections @{ Entra = $true } | Out-Null
        ''
      } catch { $_.Exception.Message }
      if ($spoofRejected -notlike "*Enabled workload 'Entra' completed zero assessment rows*") {
        throw "Production gate unexpectedly accepted $($provCase.Name) MT.1068 for Entra workload gate: $spoofRejected"
      }
    }
  }
  $null = Get-ExpectedQualificationRow -Result $valid.Result -Id 'QUAL.Passed' -Outcome 'Passed'
  $failed = Get-ExpectedQualificationRow -Result $valid.Result -Id 'QUAL.Failed' -Outcome 'Failed'
  $null = Get-ExpectedQualificationRow -Result $valid.Result -Id 'QUAL.Error' -Outcome 'NotRun'
  $junitFailures = $valid.JUnit.SelectNodes('//testcase[failure]')
  if ($valid.Result.TotalCount -ne 3 -or $junitFailures.Count -ne 1 -or
      $junitFailures[0].GetAttribute('classname') -cne $failed.Block -or
      $junitFailures[0].GetAttribute('name') -cne "$($failed.Block).$($failed.Name)") {
    throw 'Expected three synthetic rows and the sole JUnit failure to match QUAL.Failed.'
  }

  @'
Describe 'Offline legacy fixture' {
    It 'QUAL.1001: Legacy must never execute' { throw 'Pester was unexpectedly run.' }
}
'@ | Set-Content -LiteralPath (Join-Path $custom.FullName 'Legacy.Tests.ps1')
  $invalid = Invoke-NativeAssessment -Parameters @{ Path = $custom.Parent.FullName; SkipBuiltIn = $true; SkipGraphConnect = $true } -ReportDirectory (Join-Path $root invalid)
  $null = Get-ExpectedQualificationRow -Result $invalid.Result -Id 'QUAL.Passed' -Outcome 'Passed'
  $null = Get-ExpectedQualificationRow -Result $invalid.Result -Id 'QUAL.Failed' -Outcome 'Failed'
  $native = Get-ExpectedQualificationRow -Result $invalid.Result -Id 'QUAL.Error' -Outcome 'Error'
  if ($invalid.Result.TotalCount -ne 4 -or $invalid.Result.ErrorCount -ne 2) {
    throw 'Expected native results and separate errors for the native exception and unavailable Pester.'
  }
  $legacy = @($invalid.Result.Tests | Where-Object ReasonCode -EQ 'PesterNotAvailable')
  $nativeXml = @($invalid.JUnit.SelectNodes('//testcase[skipped]') | Where-Object {
      $_.GetAttribute('classname') -ceq $native.Block -and $_.GetAttribute('name') -ceq "$($native.Block).$($native.Name)"
    })
  if ($native.ReasonDetail -notlike '*Synthetic native error*' -or
      $legacy.Count -ne 1 -or $legacy[0].Result -cne 'Error' -or $nativeXml.Count -ne 1) {
    throw 'Expected the native exception and missing Pester as separate errors, with the native exception skipped in JUnit.'
  }
  $rejection = try {
    Assert-MaesterNativeAssessmentResult -RawOutput $invalid.RawOutput -OutputHtmlPath $invalid.HtmlPath -OutputJsonPath $invalid.JsonPath -OutputJunitPath $invalid.JunitPath
  } catch { $_.Exception.Message }
  if ($rejection -notlike '*PesterNotAvailable*') { throw "Production gate did not reject PesterNotAvailable: $rejection" }

  # Also verify native error alone (without legacy file) is rejected by production validator.
  Remove-Item -LiteralPath (Join-Path $custom.FullName 'Legacy.Tests.ps1') -Force
  $nativeOnly = Invoke-NativeAssessment -Parameters @{ Path = $custom.FullName; SkipBuiltIn = $true; SkipGraphConnect = $true; TestId = 'QUAL.Passed', 'QUAL.Error' } -ReportDirectory (Join-Path $root nativeonly)
  $nativeRejection = try {
    Assert-MaesterNativeAssessmentResult -RawOutput $nativeOnly.RawOutput -OutputHtmlPath $nativeOnly.HtmlPath -OutputJsonPath $nativeOnly.JsonPath -OutputJunitPath $nativeOnly.JunitPath
  } catch { $_.Exception.Message }
  if ($nativeRejection -ne 'Maester recorded 1 test execution errors.') { throw "Production gate did not reject native execution error: $nativeRejection" }
  if (Get-Module Pester) { throw 'Pester loaded during native qualification.' }

  [pscustomobject]@{
    PowerShell       = $PSVersionTable.PSVersion.ToString()
    DotNet           = [Environment]::Version.ToString()
    MaesterSha256    = $lock.Maester.Sha256.ToLowerInvariant()
    BuiltInRows      = $builtIn.Result.TotalCount
    BuiltInPlanned   = $readyCount
    ExplicitPack     = 'ZTA'
    Passed           = $invalid.Result.PassedCount
    Failed           = $invalid.Result.FailedCount
    Errors           = $invalid.Result.ErrorCount
    NativeErrorJUnit = 'Skipped'
  }
}
finally {
  Remove-Module Maester, Microsoft.Graph.Authentication, Az.Accounts -Force -ErrorAction SilentlyContinue
  $env:PSModulePath = $previousModulePath
  if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
