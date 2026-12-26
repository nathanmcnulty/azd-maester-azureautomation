Describe 'Maester runner result boundary' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_MODE', 'RUNNER_TEST_STORAGE', 'RUNNER_TEST_FAIL_UPLOAD', 'RUNNER_TEST_CONTROL_ID', 'RUNNER_TEST_DRIFT_DEFAULT') {
      [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
  }
  BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $runnerPath = Join-Path $repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1'
    $source = Get-Content -LiteralPath $runnerPath -Raw
    $start = $source.IndexOf('Write-Output "Running Invoke-Maester')
    $end = $source.IndexOf('# Publish to web app', $start)
    if ($start -lt 0 -or $end -le $start) { throw 'Could not isolate the production Maester run and report block.' }
    # The extracted legacy assessment ends in its enclosing branch.
    $runBlock = "if (`$true) {`n" + $source.Substring($start, $end - $start)
    $harness = @'
Import-Module Pester -RequiredVersion 6.3.0
$ErrorActionPreference = 'Continue'
$maesterInvokeParameters = @{}
$tempRoot = $env:RUNNER_TEST_TEMP_ROOT
$testsPath = $tempRoot
function Copy-MaesterRecommendationSuite { param($SourcePath,$StageRoot); $SourcePath }
function Assert-Maester22EntitlementReads { param($TestsPath,$MaesterModuleBase,$InvocationErrors) }
$StorageAccountName = $env:RUNNER_TEST_STORAGE
$ExportContainer = 'archive'
$DashboardContainer = 'latest'
$latestPath = Join-Path $tempRoot 'latest.blob'
Set-Content -LiteralPath $latestPath -Value '<html>last good assessment</html>'
if ($env:RUNNER_TEST_MODE -eq 'stale-junit') {
  Set-Content -LiteralPath (Join-Path $tempRoot 'pester-junit.xml') '<testsuites tests="2" errors="0" failures="1" disabled="0" />'
}
function Write-Step { param([string] $Message) }
function Invoke-Maester {
  [CmdletBinding()]
  param($Path,$OutputFolder,$OutputFolderFileName,[switch]$NonInteractive,[switch]$DisableTelemetry,[switch]$PassThru,$PesterConfiguration)
  if ($DisableTelemetry) {
    New-Item -Path (Join-Path $tempRoot 'telemetry-disabled') -ItemType File | Out-Null
  }
  if ($env:RUNNER_TEST_DRIFT_DEFAULT -eq '1') {
    if ($null -ne [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')) { throw 'Ordinary run inherited a drift input path.' }
    if ($PesterConfiguration.Run.ExcludePath.Value -notcontains (Join-Path $testsPath 'Maester/Drift/MT1060Drift.tests.ps1')) { throw 'Ordinary run did not exclude MT1060.' }
  }
  if ($env:RUNNER_TEST_MODE -eq 'throw') { throw 'simulated execution failure' }
  if ($env:RUNNER_TEST_MODE -eq 'result') {
    try { Write-Error -ErrorAction Stop 'Handled assertion diagnostic inside Maester.' }
    catch {}
  }
  if ($env:RUNNER_TEST_MODE -eq 'graph-stream-error') { Write-Error 'Graph entitlement management request forbidden (403).' }
  if ($env:RUNNER_TEST_MODE -in 'recommendation-denied','recommendation-empty','unrelated-discovery-error') {
    $testDirectory = Join-Path $Path 'Maester/Entra'
    if ($env:RUNNER_TEST_MODE -eq 'unrelated-discovery-error') {
      $testDirectory = Join-Path $Path 'Other/Entra'
    }
    $null = New-Item -ItemType Directory -Path $testDirectory -Force
    $recommendationsTest = Join-Path $testDirectory 'Test-EntraRecommendations.Tests.ps1'
    $line = if ($env:RUNNER_TEST_MODE -eq 'recommendation-empty') { 11 } else { 13 }
    $failure = if ($line -eq 11) { 'throw [ArgumentException]::new("Empty ForEach", "ForEach")' }
      else { 'throw [Net.Http.HttpRequestException]::new("Denied synthetic request", $null, [Net.HttpStatusCode]::Unauthorized)' }
    Set-Content -LiteralPath $recommendationsTest -Value (@('# Fixture') * ($line - 1) + $failure)
    try { & $recommendationsTest } catch {}
  }
  if ($env:RUNNER_TEST_MODE -in 'entitlement-denied','entitlement-not-found','unrelated-entitlement-denial') {
    $directory = Join-Path $Path 'Maester/Entra'
    $null = New-Item -ItemType Directory -Path $directory -Force
    $fileName = if ($env:RUNNER_TEST_MODE -eq 'unrelated-entitlement-denial') { 'Test-Unrelated.Tests.ps1' }
      else { 'Test-MtEntitlementManagementValidResourceRoles.Tests.ps1' }
    $suite = Join-Path $directory $fileName
    $status = if ($env:RUNNER_TEST_MODE -eq 'entitlement-not-found') { 404 } else { 403 }
    $failure = 'throw [Net.Http.HttpRequestException]::new("Synthetic response", $null, [Net.HttpStatusCode]{0})' -f $status
    Set-Content -LiteralPath $suite -Value @('# Fixture', '# Request site follows', $failure)
    try { & $suite } catch {}
  }
  $reportPath = Join-Path $tempRoot "$OutputFolderFileName.html"
  if ($env:RUNNER_TEST_MODE -ne 'missing') {
    Set-Content -LiteralPath $reportPath -Value '<html>security finding</html>'
  }
  if ($env:RUNNER_TEST_MODE -eq 'ambiguous-report') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'other.html') -Value '<html>another report</html>'
  }
  $outcome = 'Failed'
  $reason = 'PesterAssertionFailed'
  if ($env:RUNNER_TEST_MODE -eq 'graph-report-error') { $outcome = 'Error'; $reason = 'HttpRequestException' }
  if ($env:RUNNER_TEST_MODE -eq 'graph-failed-row') { $reason = 'HttpResponseException' }
  $detail = switch -CaseSensitive ($env:RUNNER_TEST_MODE) {
    'failed-authorization-detail' { @{
      TestSkipped = 'Error'
      SkippedReason = 'An error occurred while running the test. Status: 401 (Unauthorized)'
      TestResult = 'Error. An error occurred while running the test.'
    } }
    'failed-policy-detail' { @{
      TestSkipped = ''
      SkippedReason = $null
      TestResult = 'Policy permits unauthorized devices and a catalog name contains Forbidden.'
    } }
  }
  if ($PassThru) {
    $engineErrors = [int]($env:RUNNER_TEST_MODE -in 'mixed-discovery-error','recommendation-empty')
    $engineCount = if ($env:RUNNER_TEST_MODE -eq 'junit-count-mismatch') { 3 } else { 2 }
    $failures = [int]($outcome -eq 'Failed')
    if ($env:RUNNER_TEST_MODE -ne 'junit-missing') {
      Set-Content -LiteralPath $PesterConfiguration.TestResult.OutputPath.Value "<testsuites tests=`"$engineCount`" errors=`"$engineErrors`" failures=`"$failures`" disabled=`"0`" />"
    }
    [pscustomobject]@{
      EndOfJson = 'EndOfJson'
      CurrentVersion = [version]'2.2.0'
      TotalCount = 2
      PassedCount = 1
      FailedCount = [int]($outcome -eq 'Failed')
      ErrorCount = [int]($outcome -eq 'Error')
      InvestigateCount = 0
      SkippedCount = 0
      NotRunCount = 0
      OutputFiles = [pscustomobject]@{ OutputHtmlFile = $reportPath }
      Tests = @(
        [pscustomobject]@{ Result = 'Passed'; ErrorRecord = @() }
        [pscustomobject]@{
          Id = $env:RUNNER_TEST_CONTROL_ID
          Result = $outcome
          ErrorRecord = @([pscustomobject]@{ FullyQualifiedErrorId = $reason })
          ResultDetail = $detail
        }
      )
    }
  }
}
function Get-PlainToken { 'test-token' }
function Compress-GzipFile { param($InputPath, $OutputPath) }
function Set-BlobContent {
  param($AccountName, $Container, $BlobName, $SourcePath, $StorageToken, $ContentType, $AccessTier, $ContentEncoding)
  if ($BlobName -eq 'latest.html') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'latest-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated upload failure' }
    Copy-Item -LiteralPath $SourcePath -Destination $latestPath
  }
}
'@ + "`n" + $runBlock + "`nWrite-Output 'RUNNER_SUCCESS'`n"
    $harnessPath = Join-Path $TestDrive 'runner-harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness
  }

  It 'ignores inherited drift input in an ordinary job and restores its previous value' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'ordinary'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = ''
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $env:RUNNER_TEST_DRIFT_DEFAULT = '1'
    $prior = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    try {
      $env:MAESTER_FOLDER_DRIFT = 'ambient-fixture'
      $output = & pwsh -NoProfile -Command "& '$harnessPath'; if (`$env:MAESTER_FOLDER_DRIFT -cne 'ambient-fixture') { throw 'Ambient state changed.' }" 2>&1
      $LASTEXITCODE | Should -Be 0 -Because ($output -join ' ')
      $output -join ' ' | Should -Match 'RUNNER_SUCCESS'
    }
    finally {
      $env:RUNNER_TEST_DRIFT_DEFAULT = $null
      $restore = if ($null -eq $prior) { [Management.Automation.Language.NullString]::Value } else { $prior }
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restore, 'Process')
    }
  }

  It 'rejects a drift request on the ordinary runbook before connecting' {
    { & $runnerPath -ApprovedDriftValidationId '00000000-0000-0000-0000-000000000001' } |
      Should -Throw '*explicitApprovedRequestRequired*'
  }

  It 'exits nonzero and never creates success HTML when Invoke-Maester throws' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'throw'
    $env:RUNNER_TEST_MODE = 'throw'
    $env:RUNNER_TEST_STORAGE = ''
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS|Maester Run Completed'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'assessment.html') | Should -BeFalse
  }

  It 'exits nonzero when Maester produces no report' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'missing'
    $env:RUNNER_TEST_MODE = 'missing'
    $env:RUNNER_TEST_STORAGE = ''
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS|Maester Run Completed'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'assessment.html') | Should -BeFalse
  }

  It 'fails an incomplete assessment before replacing the last good report for <Mode>' -ForEach @(
    @{ Mode = 'graph-stream-error'; Expected = 'assessment.invocationErrors' },
    @{ Mode = 'recommendation-denied'; Expected = 'assessment.recommendationDiscoveryRequestFailed' },
    @{ Mode = 'entitlement-denied'; Expected = 'assessment.entitlementAuthorizationFailed' },
    @{ Mode = 'recommendation-empty'; Expected = 'assessment.junitErrors' },
    @{ Mode = 'graph-report-error'; Expected = 'assessment.maesterErrors' },
    @{ Mode = 'graph-failed-row'; Expected = 'assessment.unclassifiedFailure' },
    @{ Mode = 'mixed-discovery-error'; Expected = 'assessment.junitErrors' },
    @{ Mode = 'junit-missing'; Expected = 'assessment.junitInvalid' },
    @{ Mode = 'junit-count-mismatch'; Expected = 'assessment.junitCountMismatch' },
    @{ Mode = 'stale-junit'; Expected = 'assessment.outputAlreadyExists' },
    @{ Mode = 'ambiguous-report'; Expected = 'assessment.reportOutputInvalid' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT -Force | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -Match ([regex]::Escape($Expected))
    ($output -join "`n") | Should -Not -Match 'RUNNER_SUCCESS|Uploaded latest report pointer'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted') | Should -BeFalse
    (Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest.blob') -Raw).Trim() |
      Should -BeExactly '<html>last good assessment</html>'
  }

  It 'handles <Mode> for <Id> before report publication' -ForEach @(
    @{ Id = 'MT.1024.synthetic'; Mode = 'failed-authorization-detail'; Blocked = $true }
    @{ Id = 'MT.1070'; Mode = 'failed-authorization-detail'; Blocked = $true }
    @{ Id = 'MT.1106'; Mode = 'failed-assertion-only'; Blocked = $true }
    @{ Id = 'MT.1107'; Mode = 'failed-assertion-only'; Blocked = $true }
    @{ Id = 'MT.1108'; Mode = 'failed-assertion-only'; Blocked = $true }
    @{ Id = 'MT.1109'; Mode = 'failed-assertion-only'; Blocked = $true }
    @{ Id = 'MT.1110'; Mode = 'failed-assertion-only'; Blocked = $true }
    @{ Id = 'MT.1070'; Mode = 'failed-policy-detail'; Blocked = $false }
    @{ Id = 'MT.1024.synthetic'; Mode = 'failed-policy-detail'; Blocked = $false }
    @{ Id = 'MT.10240.synthetic'; Mode = 'failed-assertion-only'; Blocked = $false }
    @{ Id = 'MT.11060'; Mode = 'failed-assertion-only'; Blocked = $false }
    @{ Id = 'MT.1005'; Mode = 'failed-assertion-only'; Blocked = $false }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive "$Id-$Mode"
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_CONTROL_ID = $Id
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    try {
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be ([int]$Blocked)
      $latest = Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest.blob'
      if ($Blocked) {
        ($output -join [Environment]::NewLine) | Should -Match 'assessment.unverifiedPolicyFinding'
        Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted') | Should -BeFalse
        (Get-Content -LiteralPath $latest -Raw).Trim() | Should -BeExactly '<html>last good assessment</html>'
      }
      else {
        (Get-Content -LiteralPath $latest -Raw).Trim() | Should -BeExactly '<html>security finding</html>'
      }
    }
    finally { [Environment]::SetEnvironmentVariable('RUNNER_TEST_CONTROL_ID', [Management.Automation.Language.NullString]::Value, 'Process') }
  }

  It 'preserves genuine test findings as a successful runner result for <Mode>' -ForEach @(
    @{ Mode = 'result' }
    @{ Mode = 'unrelated-discovery-error' }
    @{ Mode = 'entitlement-not-found' }
    @{ Mode = 'unrelated-entitlement-denial' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive "finding-$Mode"
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'telemetry-disabled')) | Should -BeTrue
    (Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest.blob') -Raw).Trim() |
      Should -BeExactly '<html>security finding</html>'
    Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'assessment.html') -Raw | Should -Match 'security finding'
  }

  It 'exits nonzero when publishing the latest report fails' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'upload'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '1'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted')) | Should -BeTrue
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
  }
}
