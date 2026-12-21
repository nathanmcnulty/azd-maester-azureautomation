Describe 'Maester 3.0.0 native runner result boundary and blob publication' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_MODE', 'RUNNER_TEST_STORAGE', 'RUNNER_TEST_FAIL_UPLOAD') {
      [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
  }

  BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $runnerPath = Join-Path $repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1'
    $source = Get-Content -LiteralPath $runnerPath -Raw
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($runnerPath, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw 'Runbook has PowerShell parse errors.' }
    $validatorAst = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-MaesterNativeAssessmentResult' }, $true)
    $engineFunctions = $ast.FindAll({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in @('Read-MaesterAssessmentXml', 'Get-MaesterXmlCounts', 'Assert-MaesterPesterEngineEvidence', 'Assert-MaesterNativeSelectionEvidence')
    }, $true) | ForEach-Object { $_.Extent.Text }
    $selectorAst = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-MaesterDefaultEntraTestIds' }, $true)
    $contractAst = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-MaesterMinimalEntraContract' }, $true)
    . ([scriptblock]::Create($selectorAst.Extent.Text))
    . ([scriptblock]::Create($contractAst.Extent.Text))
    $blobAst = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-BlobContent' }, $true)
    if (-not $validatorAst -or -not $blobAst) { throw 'Could not isolate native assessment validator or Set-BlobContent.' }
    . ([scriptblock]::Create($blobAst.Extent.Text))

    $start = $source.IndexOf("`$outputHtmlPath = Join-Path")
    $finish = $source.IndexOf('Write-Output "Runbook finished at ', $start)
    $end = if ($finish -ge 0) { $source.IndexOf("`n", $finish) } else { -1 }
    if ($start -lt 0 -or $end -le $start) { throw 'Could not isolate the production Maester run and report block.' }
    $runBlock = $source.Substring($start, $end - $start)

    $lockAst = $ast.Find({
      param($n)
      $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$runtimePackages'
    }, $true)

    # Supply fixture-only catalog entries independently from the emitted rows.
    $catalogFixture = @'
  foreach ($id in @(if ($NativeSelectionEvidence) { (Get-MaesterMinimalEntraContract).TestIds })) {
    $catalogById[$id] = [pscustomobject]@{
      Id = $id; Format = 'Native'; Service = @('Graph'); Block = 'Entra ID'
      Source = 'Maester'; Suite = 'Maester'; File = "tests/$id.ps1"; Parameters = @()
    }
  }
'@
    $validatorSource = $validatorAst.Extent.Text
    $catalogIndex = $validatorSource.IndexOf('  if ($maesterMod) {', [StringComparison]::Ordinal)
    $validator = $validatorSource.Insert($catalogIndex, "$catalogFixture`n")
    $harness = @'
param([string[]]$Tag)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 6.2.0
$tempRoot = $env:RUNNER_TEST_TEMP_ROOT
$StorageAccountName = $env:RUNNER_TEST_STORAGE
$ExportContainer = 'archive'
$DashboardContainer = 'latest'
$TestId = @(if ($env:RUNNER_TEST_MODE -in @('explicit-id','explicit-expanded')) { 'MT.1001' })
if ($env:RUNNER_TEST_MODE -in @('explicit-tag','explicit-tag-drift')) { $Tag = @('Entra') }
$ctx = $null
$AssessmentSelection = if ($env:RUNNER_TEST_MODE -like 'default-entra-*') { 'Default' } else { 'Full' }
$includeExchange = $false
$includeTeams = $false
$includeAzure = $false
$exoConnected = $false
$teamsConnected = $false
$MailRecipient = 'user@contoso.com'
$startedAt = [datetimeoffset]::UtcNow.ToString('o')
$ValidationJobId = '22222222-2222-4222-8222-222222222222'
'@ + "`n" + ($engineFunctions -join "`n") + "`n" + $validator + "`n" + $selectorAst.Extent.Text + "`n" + $contractAst.Extent.Text + "`n" + $lockAst.Extent.Text + "`n" + @'
$importedPackageVersions = @{}
foreach ($name in 'NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester') {
  $importedPackageVersions[$name] = $runtimePackages[$name].Version
}
$ctx = [pscustomobject]@{ Scopes = (Get-MaesterMinimalEntraContract).RequiredRoles; TenantId = 'ca4966bc-31ec-4f99-aa8e-e6dddb712c93' }
function New-TestReport {
  param([object[]]$Tests, [switch]$StringZeroCounts)
  $passed = @($Tests | Where-Object Result -CEQ 'Passed').Count
  $failed = @($Tests | Where-Object Result -CEQ 'Failed').Count
  $err = @($Tests | Where-Object Result -CEQ 'Error').Count
  $skipped = @($Tests | Where-Object Result -CEQ 'Skipped').Count
  $notRun = @($Tests | Where-Object Result -CEQ 'NotRun').Count
  $investigate = @($Tests | Where-Object Result -CEQ 'Investigate').Count
  [pscustomobject]@{
    CatalogVersion   = '3.0.0'
    SchemaVersion    = '2.1'
    TotalCount       = $Tests.Count
    PassedCount      = if ($StringZeroCounts) { '0' } else { $passed }
    FailedCount      = if ($StringZeroCounts) { '0' } else { $failed }
    ErrorCount       = $err
    SkippedCount     = $skipped
    NotRunCount      = $notRun
    InvestigateCount = if ($StringZeroCounts) { '0' } else { $investigate }
    Tests            = $Tests
  }
}

function New-BoundHtmlReport {
  param($Report)
  $json = $Report | ConvertTo-Json -Depth 10 -Compress
  $utf8Bytes = [Text.Encoding]::UTF8.GetBytes($json)
  $ms = [IO.MemoryStream]::new()
  try {
    $gz = [IO.Compression.GzipStream]::new($ms, [IO.Compression.CompressionMode]::Compress, $true)
    try { $gz.Write($utf8Bytes, 0, $utf8Bytes.Length) } finally { $gz.Dispose() }
    $b64 = [Convert]::ToBase64String($ms.ToArray())
  }
  finally { $ms.Dispose() }
  return "<!doctype html><html><body><div id=`"root`"></div><script type=`"application/octet-stream`" id=`"maester-report-data`" data-encoding=`"gzip+base64`">$b64</script></body></html>"
}

function New-BoundJunitXml {
  param($Report)
  $cases = foreach ($t in @($Report.Tests)) {
    if ($t.Result -ceq 'NotRun') { continue }
    $cls = if ($t.PSObject.Properties['Block'] -and $t.Block) { [Security.SecurityElement]::Escape([string]$t.Block) } else { 'Entra' }
    $name = if ($t.PSObject.Properties['Name'] -and $t.Name) { [Security.SecurityElement]::Escape("$cls.$($t.Name)") } else { [Security.SecurityElement]::Escape([string]$t.Id) }
    switch ($t.Result) {
      'Failed'  { "<testcase classname=`"$cls`" name=`"$name`"><failure message=`"finding`"/></testcase>" }
      'Skipped' { "<testcase classname=`"$cls`" name=`"$name`"><skipped message=`"skipped`"/></testcase>" }
      default   { "<testcase classname=`"$cls`" name=`"$name`"/>" }
    }
  }
  $caseList = @($cases)
  return "<testsuites><testsuite name=`"Maester`" tests=`"$($caseList.Count)`" errors=`"0`">$($caseList -join '')</testsuite></testsuites>"
}

function Invoke-Maester {
  [CmdletBinding()]
  param($NonInteractive, $PassThru, $OutputMode, $DisableTelemetry, $SkipVersionCheck, $OutputHtmlFile, $OutputJsonFile, $Config, $TestId, $Tag, $MailRecipient, $PesterConfiguration, $Path, $ExcludeTestId, [switch]$SkipPack)
  Set-Content -LiteralPath (Join-Path $tempRoot 'invoked') -Value 'true'
  if ($PesterConfiguration.TestResult.OutputFormat.Value -cne 'NUnit3' -or -not $PesterConfiguration.TestResult.Enabled.Value) { throw 'Missing expected raw Pester configuration.' }
  if ($ExcludeTestId.Count -ne 1 -or $ExcludeTestId[0] -cne 'MT.1060') { throw 'Default drift exclusion was not applied.' }
  $native = [bool]$Config.Metadata
  if ($native -and (-not $SkipPack -or @(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0)) { throw 'Expected isolated built-in input.' }
  if ($MailRecipient) { throw 'Invocation-time MailRecipient must not be passed to Maester 3.0.0.' }
  if ($env:RUNNER_TEST_MODE -eq 'result' -and ($TestId -or $Tag)) { throw 'Full must reach native discovery without implicit selectors' }
  if ($env:RUNNER_TEST_MODE -eq 'throw') { throw 'simulated execution failure' }
  if ($env:RUNNER_TEST_MODE -eq 'emitted-error') {
    Write-Error 'simulated emitted nonterminating error'
  }
  $tests = switch ($env:RUNNER_TEST_MODE) {
    { $_ -like 'default-entra-*' } {
      if ($TestId.Count -ne 12) { throw 'expected twelve reviewed default IDs' }
      if ($env:RUNNER_TEST_MODE -eq 'default-entra-empty') { break }
      for ($i = 0; $i -lt $TestId.Count; $i++) {
        $id = $TestId[$i]
        $outcome = 'Passed'
        if ($i -eq 0) {
          $outcome = switch ($env:RUNNER_TEST_MODE) {
            'default-entra-error' { 'Error' }
            'default-entra-not-run' { 'NotRun' }
            default { 'Failed' }
          }
        }
        if ($i -eq 1 -and $env:RUNNER_TEST_MODE -in @('default-entra-explained-skip', 'default-entra-unexplained-skip')) { $outcome = 'Skipped' }
        $reason = if ($outcome -eq 'Skipped' -and $env:RUNNER_TEST_MODE -eq 'default-entra-explained-skip') { 'LicenseMissing' }
        if ($i -eq 1 -and $env:RUNNER_TEST_MODE -eq 'default-entra-missing') { continue }
        if ($i -eq 1 -and $env:RUNNER_TEST_MODE -eq 'default-entra-duplicate') { $id = $TestId[0] }
        [pscustomobject]@{ Id = $id; Block = 'Entra ID'; Name = "${id}: Check"; Service = @('Graph'); Format = 'Native'; Result = $outcome; ReasonCode = $reason }
      }
      if ($env:RUNNER_TEST_MODE -eq 'default-entra-expanded') {
        [pscustomobject]@{ Id = 'MT.1085'; Block = 'Entra ID'; Name = 'MT.1085: Unselected'; Service = @('Graph'); Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
      }
    }
    'explicit-id' {
      if (@($TestId).Count -ne 1 -or $TestId[0] -cne 'MT.1001') { throw 'explicit ID not forwarded' }
      [pscustomobject]@{ Id = 'MT.1001'; Block = 'Entra ID'; Name = 'MT.1001: Check'; Service = @('Graph'); Format = 'Native'; Result = 'Failed'; ReasonCode = $null }
    }
    'missing' { @([pscustomobject]@{ Id = 'MT.1001'; Block = 'Entra'; Name = 'MT.1001: Check 1'; Format = 'Native'; Result = 'Passed'; ReasonCode = $null }) }
    'native-error' {
      @(
        [pscustomobject]@{ Id = 'MT.1001'; Block = 'Entra'; Name = 'MT.1001: Check 1'; Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
        [pscustomobject]@{ Id = 'MT.1002'; Block = 'Entra'; Name = 'MT.1002: Check 2'; Format = 'Native'; Result = 'Error'; ReasonCode = 'Exception' }
      )
    }
    'missing-pester' {
      @(
        [pscustomobject]@{ Id = 'MT.1001'; Block = 'Entra'; Name = 'MT.1001: Check 1'; Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
        [pscustomobject]@{ Id = 'LEGACY.1'; Block = 'Entra'; Name = 'LEGACY.1: Legacy'; Format = 'Pester'; Result = 'Error'; ReasonCode = 'PesterNotAvailable' }
      )
    }
    'zero-completed' {
      @(
        [pscustomobject]@{ Id = 'MT.1001'; Block = 'Entra'; Name = 'MT.1001: Check 1'; Format = 'Native'; Result = 'Skipped'; ReasonCode = 'ServiceNotConnected' }
      )
    }
    'string-zero-counts' {
      @(
        [pscustomobject]@{ Id = 'MT.1001'; Block = 'Entra'; Name = 'MT.1001: Check 1'; Format = 'Native'; Result = 'Skipped'; ReasonCode = 'ServiceNotConnected' }
      )
    }
    'ad-only-row' {
      @(
        [pscustomobject]@{ Id = 'AD-CFG-01'; Block = 'Active Directory'; Name = 'AD-CFG-01: Tombstone'; Service = @('ActiveDirectory'); Tag = @(); Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
      )
    }
    'unknown-entra-block' {
      @(
        [pscustomobject]@{ Id = 'CUSTOM.9999'; Block = 'Entra'; Name = 'CUSTOM.9999: Spoofed Entra block'; Service = @('Graph'); Tag = @('Entra'); Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
      )
    }
    'spoofed-custom-source' {
      @(
        [pscustomobject]@{ Id = 'MT.1068'; Block = 'Entra ID'; Name = 'MT.1068: Spoofed custom source'; Service = @('Graph'); Source = 'Custom'; Suite = 'Custom'; Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
      )
    }
    'spoofed-null-format' {
      @(
        [pscustomobject]@{ Id = 'MT.1068'; Block = 'Entra ID'; Name = 'MT.1068: Missing format'; Service = @('Graph'); Source = 'Maester'; Suite = 'Maester'; Format = $null; Result = 'Passed'; ReasonCode = $null }
      )
    }
    default {
      @(
        [pscustomobject]@{ Id = 'MT.1001'; Block = 'Entra ID'; Name = 'MT.1001: Check 1'; Service = @('Graph'); Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
        [pscustomobject]@{ Id = 'MT.1002'; Block = 'Entra ID'; Name = 'MT.1002: Check 2'; Service = @('Graph'); Format = 'Native'; Result = 'Failed'; ReasonCode = $null }
      )
    }
  }
  $tests = @($tests | Where-Object { $null -ne $_ })
  if (-not $native -and $tests.Count -gt 0 -and $env:RUNNER_TEST_MODE -notin @('missing-pester', 'spoofed-null-format', 'no-engine')) {
    $tests[0].Format = 'Pester'
    $records = if ($env:RUNNER_TEST_MODE -eq 'pester-provider-error') {
      @([pscustomobject]@{ FullyQualifiedErrorId = 'HttpResponseException' })
    } elseif ($tests[0].Result -ceq 'Failed') {
      @([pscustomobject]@{ FullyQualifiedErrorId = 'PesterAssertionFailed' })
    }
    $tests[0] | Add-Member -NotePropertyName ErrorRecord -NotePropertyValue @($records | Where-Object { $null -ne $_ })
    if ($env:RUNNER_TEST_MODE -eq 'mixed-engine') {
      $xml = '<test-run total="1" passed="1" failed="0" skipped="0" inconclusive="0"><test-suite><failure/><test-case/></test-suite></test-run>'
    }
    elseif ($env:RUNNER_TEST_MODE -eq 'engine-count-drift') {
      $xml = '<test-run total="2" passed="2" failed="0" skipped="0" inconclusive="0"><test-suite><test-case/><test-case/></test-suite></test-run>'
    }
    else {
      $passed = [int]($tests[0].Result -ceq 'Passed')
      $failed = [int]($tests[0].Result -ceq 'Failed')
      $xml = "<test-run total=`"1`" passed=`"$passed`" failed=`"$failed`" skipped=`"0`" inconclusive=`"0`"><test-suite><test-case/></test-suite></test-run>"
    }
    Set-Content -LiteralPath $PesterConfiguration.TestResult.OutputPath.Value -Value $xml
  }
  if ($native) {
    foreach ($test in $tests) {
      $test | Add-Member -NotePropertyMembers @{
        Source = 'Maester'; Suite = 'Maester'; ScriptBlockFile = "tests/$($test.Id).ps1"
        ParentId = $null; InstanceId = $null; ErrorRecord = @(); Diagnostics = @()
      }
    }
    if ($env:RUNNER_TEST_MODE -eq 'default-entra-dynamic') { $tests[0].InstanceId = 'unsupported-instance' }
    if ($env:RUNNER_TEST_MODE -eq 'default-entra-operational') { $tests[0].Diagnostics = @('ERROR: provider failure') }
  }
  if ($env:RUNNER_TEST_MODE -eq 'mixed-dynamic-native') {
    $tests[1] | Add-Member -NotePropertyMembers @{ ParentId = 'MT.1060'; InstanceId = 'MT.1060.Sample.1' }
  }
  $report = New-TestReport -Tests $tests -StringZeroCounts:($env:RUNNER_TEST_MODE -eq 'string-zero-counts')
  $echoedTags = @()
  if ($env:RUNNER_TEST_MODE -in @('explicit-tag','explicit-tag-drift')) {
    if (@($Tag).Count -ne 1 -or $Tag[0] -cne 'Entra' -or $TestId) { throw 'explicit tag not forwarded' }
    $echoedTags = if ($env:RUNNER_TEST_MODE -eq 'explicit-tag-drift') { @('Different') } else { @('Entra') }
  }
  $report | Add-Member -NotePropertyName Selection -NotePropertyValue ([pscustomobject]@{
    DryRun = $env:RUNNER_TEST_MODE -eq 'default-entra-dry-run'; IncludeTag = @($echoedTags)
    BuiltIn = 'All'; UnknownIds = @(); Superseded = @(); ExcludeTag = @('Preview', 'LongRunning', 'AD')
  })
  if ($native) {
    $ids = if ($env:RUNNER_TEST_MODE -eq 'default-entra-selector-drift') { @('MT.9999') } else { $TestId }
    $quotedIds = @($ids | ForEach-Object { "'$_'" }) -join ', '
    $report | Add-Member -NotePropertyMembers @{
      RunMetadata = [pscustomobject]@{ RunId = if ($env:RUNNER_TEST_MODE -eq 'default-entra-stale') { 'stale' } else { $Config.Metadata.RunId } }
      TenantContext = [pscustomobject]@{ TenantId = $ctx.TenantId; Services = [pscustomobject]@{ Graph = $true } }
      InvokeCommand = "Invoke-Maester -TestId @($quotedIds) -SkipPack -Path '$Path'"
      PesterConfig = $null
    }
    if ($env:RUNNER_TEST_MODE -eq 'default-entra-ambiguous') {
      Set-Content -LiteralPath $PesterConfiguration.TestResult.OutputPath.Value -Value '<test-run/>'
    }
  }
  $report | Add-Member -NotePropertyName OutputFiles -NotePropertyValue ([pscustomobject]@{ OutputHtmlFile = $OutputHtmlFile })
  if ($env:RUNNER_TEST_MODE -ne 'missing') {
    $html = switch ($env:RUNNER_TEST_MODE) {
      'arbitrary-html' { '<html>exact security finding</html>' }
      'legacy-uncompressed-html' {
        $rawB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($report | ConvertTo-Json -Depth 10 -Compress)))
        "<!doctype html><html><body><script id=`"report-data`">$rawB64</script></body></html>"
      }
      'mismatched-html' {
        $otherReport = New-TestReport -Tests @([pscustomobject]@{ Id = 'MT.9999'; Block = 'Entra'; Name = 'Other'; Format = 'Native'; Result = 'Passed'; ReasonCode = $null })
        New-BoundHtmlReport -Report $otherReport
      }
      default { New-BoundHtmlReport -Report $report }
    }
    $junit = switch ($env:RUNNER_TEST_MODE) {
      'arbitrary-junit' { '<testsuites><testsuite tests="2"/></testsuites>' }
      'mismatched-junit' { '<testsuites><testsuite tests="2" errors="0"><testcase classname="Entra" name="Entra.MT.1001: Check 1"/><testcase classname="Entra" name="Entra.MT.1002: Check 2"/></testsuite></testsuites>' }
      'reused-junit' { '<testsuites><testsuite tests="2" errors="0"><testcase classname="Entra" name="Entra.MT.1001: Check 1"/><testcase classname="Entra" name="Entra.MT.1001: Check 1"><failure message="finding"/></testcase></testsuite></testsuites>' }
      default { New-BoundJunitXml -Report $report }
    }
    Set-Content -LiteralPath $OutputHtmlFile -Value $html
    if ($env:RUNNER_TEST_MODE -eq 'ambiguous-report') { Set-Content -LiteralPath (Join-Path $tempRoot 'unexpected.html') -Value $html }
    Set-Content -LiteralPath $OutputJsonFile -Value ($report | ConvertTo-Json -Depth 10)
    Set-Content -LiteralPath (Join-Path $tempRoot 'maester-report.xml') -Value $junit
  }
  return $report
}

function Get-PlainToken { 'test-token' }
function Compress-GzipFile {
  param($InputPath, [byte[]]$InputBytes, $OutputPath)
  if ($InputBytes) {
    Set-Content -LiteralPath (Join-Path $tempRoot 'archive-source-sha256') -Value ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($InputBytes)).ToLowerInvariant())
  }
  Set-Content -LiteralPath $OutputPath -Value 'gz'
}
function Set-BlobContent {
  param($AccountName, $Container, $BlobName, $SourcePath, [byte[]]$SourceBytes, $StorageToken, $ContentType, $AccessTier, $ContentEncoding)
  if ($BlobName -eq 'latest.html') {
    if ($SourceBytes) {
      [IO.File]::WriteAllBytes((Join-Path $tempRoot 'latest-published-bytes.blob'), $SourceBytes)
      Set-Content -LiteralPath (Join-Path $tempRoot 'latest-source-sha256') -Value ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($SourceBytes)).ToLowerInvariant())
    }
    elseif ($SourcePath) {
      Set-Content -LiteralPath (Join-Path $tempRoot 'latest-source-path') -Value $SourcePath
    }
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated upload failure' }
  }
}
'@ + "`n" + $runBlock + "`nWrite-Output 'RUNNER_SUCCESS'`n"
    $harnessPath = Join-Path $TestDrive 'runner-harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness
  }

  It 'limits the implicit Entra-only selection and retains each explicit selection path' {
    $contract = Get-MaesterMinimalEntraContract
    $rolesModule = Import-Module (Join-Path $PSScriptRoot '../scripts/Maester-GraphConsent.psm1') -Force -PassThru
    try { (($contract.RequiredRoles | Sort-Object) -join ',') | Should -BeExactly ((Get-MaesterReviewedGraphRoles -PermissionProfile Minimal | Sort-Object) -join ',') }
    finally { Remove-Module $rolesModule }
    $ids = @(Get-MaesterDefaultEntraTestIds -AssessmentSelection Default -GraphRoles $contract.RequiredRoles)
    { Get-MaesterDefaultEntraTestIds -AssessmentSelection Default -GraphRoles @('Directory.Read.All') } | Should -Throw '*Missing roles*'
    $expected = @(
      'CIS.M365.5.1.2.2', 'CIS.M365.5.1.2.3',
      'MT.1001', 'MT.1006', 'MT.1007', 'MT.1008', 'MT.1009', 'MT.1010',
      'MT.1011', 'MT.1014', 'MT.1015', 'MT.1016'
    )
    (($ids | Sort-Object) -join ',') | Should -BeExactly (($expected | Sort-Object) -join ',')
    @(Get-MaesterDefaultEntraTestIds -AssessmentSelection Full).Count | Should -Be 0
    @(Get-MaesterDefaultEntraTestIds -AssessmentSelection Default -TestId 'MT.1085').Count | Should -Be 0
    @(Get-MaesterDefaultEntraTestIds -AssessmentSelection Default -Tag 'some-tag').Count | Should -Be 0
    @(Get-MaesterDefaultEntraTestIds -AssessmentSelection Default -IncludeOptionalWorkload).Count | Should -Be 0
  }

  It 'validates a curated assessment with executed native policy findings' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'default-entra-good'
    $env:RUNNER_TEST_MODE = 'default-entra-good'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') | Should -BeTrue
  }

  It 'publishes a valid Minimal receipt when the optional Tag parameter is omitted' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'tag-omitted'
    $env:RUNNER_TEST_MODE = 'default-entra-tag-omitted'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
    $prefix = 'MAESTER_ASSESSMENT_RECEIPT_V1:'
    $lines = @($output | Where-Object { $_ -is [string] -and $_.StartsWith($prefix, [StringComparison]::Ordinal) })
    $lines.Count | Should -Be 1
    $receipt = $lines[0].Substring($prefix.Length) | ConvertFrom-Json
    $receipt.SchemaVersion | Should -Be 3
    $receipt.Selection.Mode | Should -BeExactly 'MinimalEntra'
    $receipt.Selection.RequestedTags.Count | Should -Be 0
    $receipt.Assessment.Outcome | Should -BeExactly 'Completed'
    $receipt.Publication.Archive | Should -BeExactly 'Published'
    $receipt.Publication.Latest | Should -BeExactly 'Published'
    $latest = Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-published-bytes.blob'
    (Get-FileHash -LiteralPath $latest).Hash.ToLowerInvariant() | Should -BeExactly $receipt.Assessment.ReportSha256
  }

  It 'forbids publication when the default Entra selection reports <Problem>' -ForEach @(
    @{ Problem = 'a native execution error'; Mode = 'default-entra-error'; Message = 'recorded 1 test execution errors' },
    @{ Problem = 'an unassessed selected test'; Mode = 'default-entra-not-run'; Message = 'did not assess or explicitly skip' },
    @{ Problem = 'an unexpected executed test'; Mode = 'default-entra-expanded'; Message = 'outside the selected default Entra set' },
    @{ Problem = 'an unexplained skip'; Mode = 'default-entra-unexplained-skip'; Message = 'did not explain why it skipped' }
    @{ Problem = 'a skipped required case'; Mode = 'default-entra-explained-skip'; Message = 'assessment.nativeExecutionIncomplete' }
    @{ Problem = 'an empty inventory'; Mode = 'default-entra-empty'; Message = 'empty or invalid test inventory' }
    @{ Problem = 'a missing ID'; Mode = 'default-entra-missing'; Message = 'did not assess or explicitly skip' }
    @{ Problem = 'a duplicate ID'; Mode = 'default-entra-duplicate'; Message = 'invalid or duplicate test row' }
    @{ Problem = 'an unexpected instance'; Mode = 'default-entra-dynamic'; Message = 'assessment.nativeExecutionIncomplete' }
    @{ Problem = 'a provider diagnostic'; Mode = 'default-entra-operational'; Message = 'assessment.nativeExecutionIncomplete' }
    @{ Problem = 'a dry run'; Mode = 'default-entra-dry-run'; Message = 'Selection.DryRun must be false' }
    @{ Problem = 'a stale run ID'; Mode = 'default-entra-stale'; Message = 'assessment.nativeInvocationMismatch' }
    @{ Problem = 'selection drift'; Mode = 'default-entra-selector-drift'; Message = 'assessment.nativeSelectorMismatch' }
    @{ Problem = 'unexpected engine XML'; Mode = 'default-entra-ambiguous'; Message = 'assessment.unexpectedPesterEvidence' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match $Message
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') | Should -BeFalse
  }

  It 'runs and publishes through <Mode>' -ForEach @(
    @{ Mode = 'result' }, @{ Mode = 'explicit-id' }, @{ Mode = 'explicit-tag' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ("selection-$Mode")
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
  }

  It 'blocks publication when explicit execution differs from <Mode>' -ForEach @(
    @{ Mode = 'explicit-expanded'; Message = 'assessment.nativeInventoryMismatch' },
    @{ Mode = 'explicit-tag-drift'; Message = 'tag selectors differ' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match $Message
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') | Should -BeFalse
  }

  It 'exits nonzero and never publishes when Invoke-Maester throws' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'throw'
    $env:RUNNER_TEST_MODE = 'throw'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-path') | Should -BeFalse
  }

  It 'exits nonzero when Invoke-Maester emits a nonterminating ErrorRecord' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'emitted-error'
    $env:RUNNER_TEST_MODE = 'emitted-error'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'emitted 1 invocation errors'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-path') | Should -BeFalse
  }

  It 'exits nonzero when Maester produces no report artifacts' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'missing'
    $env:RUNNER_TEST_MODE = 'missing'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-path') | Should -BeFalse
  }

  It 'rejects native test execution errors before publication' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'native-error'
    $env:RUNNER_TEST_MODE = 'native-error'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'recorded 1 test execution errors'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-path') | Should -BeFalse
  }

  It 'rejects missing-Pester PesterNotAvailable errors before publication' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'missing-pester'
    $env:RUNNER_TEST_MODE = 'missing-pester'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'PesterNotAvailable'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-path') | Should -BeFalse
  }

  It 'rejects zero completed assessment tests before publication' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'zero-completed'
    $env:RUNNER_TEST_MODE = 'zero-completed'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'completed no assessment tests'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-path') | Should -BeFalse
  }

  It 'rejects string-valued zero counts with one skipped row before publication' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'string-zero-counts'
    $env:RUNNER_TEST_MODE = 'string-zero-counts'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'must be an integer matching'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-path') | Should -BeFalse
  }

  It 'rejects arbitrary, legacy-uncompressed, or mismatched HTML report content before publication' -ForEach @(
    @{ Mode = 'arbitrary-html'; Pattern = 'missing a unique embedded maester-report-data' }
    @{ Mode = 'legacy-uncompressed-html'; Pattern = 'missing a unique embedded maester-report-data' }
    @{ Mode = 'mismatched-html'; Pattern = 'HTML rows disagree with the returned result' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match $Pattern
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') | Should -BeFalse
  }

  It 'rejects arbitrary, mismatched, or reused JUnit XML before publication' -ForEach @(
    @{ Mode = 'arbitrary-junit'; Pattern = 'testcase count .* disagrees' }
    @{ Mode = 'mismatched-junit'; Pattern = 'outcome counts disagree' }
    @{ Mode = 'reused-junit'; Pattern = 'missing a distinct matching testcase' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match $Pattern
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') | Should -BeFalse
  }

  It 'rejects an Active Directory row (AD-CFG-01), unknown ID, spoofed Custom Source/Suite, or null Format from satisfying the Entra workload gate' -ForEach @(
    @{ Mode = 'ad-only-row' }
    @{ Mode = 'unknown-entra-block' }
    @{ Mode = 'spoofed-custom-source' }
    @{ Mode = 'spoofed-null-format' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match "Enabled workload 'Entra' completed zero assessment rows"
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') | Should -BeFalse
  }

  It 'blocks <Mode> before archive, latest, or a success receipt' -ForEach @(
    @{ Mode = 'no-engine'; ErrorId = 'assessment.engineEvidenceInvalid' }
    @{ Mode = 'mixed-engine'; ErrorId = 'assessment.pesterEngineFailure' }
    @{ Mode = 'pester-provider-error'; ErrorId = 'assessment.unclassifiedFailure' }
    @{ Mode = 'ambiguous-report'; ErrorId = 'assessment.reportOutputInvalid' }
    @{ Mode = 'mixed-dynamic-native'; ErrorId = 'assessment.nativeInventoryUnsupported' }
    @{ Mode = 'engine-count-drift'; ErrorId = 'assessment.pesterEngineCountMismatch' }
    @{ Mode = 'stale-engine'; ErrorId = 'Maester invocation output path already exists.' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $latest = Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-published-bytes.blob'
    Set-Content -LiteralPath $latest -Value 'last good report'
    $priorSha = (Get-FileHash -LiteralPath $latest).Hash
    if ($Mode -eq 'stale-engine') {
      Set-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'pester-engine.xml') -Value '<test-run/>'
    }
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -Match ([regex]::Escape($ErrorId))
    ($output -join "`n") | Should -Not -Match 'RUNNER_SUCCESS|MAESTER_ASSESSMENT_RECEIPT_V1:'
    (Get-FileHash -LiteralPath $latest).Hash | Should -BeExactly $priorSha
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'archive-source-sha256') | Should -BeFalse
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'invoked') | Should -Be ($Mode -ne 'stale-engine')
  }

  It 'preserves genuine policy findings and publishes the exact validated byte snapshot without invocation-time mail' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'finding'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
    @($output) -join "`n" | Should -Match 'Invocation-time MailRecipient is disabled'
    $latestSha = (Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') -Raw).Trim()
    $archiveSha = (Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'archive-source-sha256') -Raw).Trim()
    $latestSha | Should -BeExactly $archiveSha
    $expectedSha = (Get-FileHash -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'maester-report.html') -Algorithm SHA256).Hash.ToLowerInvariant()
    $latestSha | Should -BeExactly $expectedSha
    Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-published-bytes.blob') -Raw | Should -Match 'maester-report-data'
  }

  It 'exits nonzero when publishing the latest report fails' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'upload'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '1'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-source-sha256') | Should -BeTrue
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
  }

  It 'includes x-ms-date on every Blob publication request' {
    $capturedHeaders = $null
    Mock Invoke-RestMethod {
      param($Method, $Uri, $Headers, $InFile, $ContentType)
      $script:capturedBlobHeaders = $Headers
    }
    $sampleFile = Join-Path $TestDrive 'sample.html'
    Set-Content -LiteralPath $sampleFile -Value '<html>ok</html>'
    Set-BlobContent -AccountName 'sttest' -Container 'latest' -BlobName 'latest.html' -SourcePath $sampleFile -StorageToken 'tok' -ContentType 'text/html'
    $script:capturedBlobHeaders['x-ms-date'] | Should -Not -BeNullOrEmpty
    $script:capturedBlobHeaders['x-ms-version'] | Should -BeExactly '2021-12-02'
    $script:capturedBlobHeaders['x-ms-blob-type'] | Should -BeExactly 'BlockBlob'
  }
}
