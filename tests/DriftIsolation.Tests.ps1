#Requires -Version 7.6
BeforeAll {
    $script:runner = Get-Content (Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
    $start = $script:runner.IndexOf('Write-Output "Running Invoke-Maester')
    $end = $script:runner.IndexOf("Write-Output 'Invoke-Maester execution completed.'", $start)
    if ($start -lt 0 -or $end -lt $start) { throw 'Production invocation block was not found.' }
    $script:invokeBlock = [scriptblock]::Create($script:runner.Substring($start, $end - $start))
    $script:originalDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    $script:originalMarker = [Environment]::GetEnvironmentVariable('DRIFT_TEST_MARKER', 'Process')
    function Restore-ProcessEnvironmentVariable {
        param([Parameter(Mandatory)][string]$Name, [AllowNull()][string]$Value)
        $valueToRestore = if ($null -eq $Value) {
            [System.Management.Automation.Language.NullString]::Value
        } else {
            $Value
        }
        [Environment]::SetEnvironmentVariable($Name, $valueToRestore, 'Process')
    }
    function Copy-MaesterRecommendationSuite { param($SourcePath, $StageRoot); $SourcePath }
    function Assert-Maester22EntitlementReads { param($TestsPath,$MaesterModuleBase,$InvocationErrors) }
    function Invoke-Maester {
        param($Path, $OutputFolder, $OutputFolderFileName, [switch]$NonInteractive, [switch]$DisableTelemetry, [switch]$PassThru, $PesterConfiguration)
        $script:observedDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
        if ($script:throwDuringRun) { throw 'controlled Maester failure' }
        $reportPath = Join-Path $OutputFolder "$OutputFolderFileName.html"
        Set-Content -LiteralPath $reportPath '<html>complete assessment</html>'
        Set-Content -LiteralPath $PesterConfiguration.TestResult.OutputPath.Value '<testsuites tests="1" errors="0" failures="0" disabled="0" />'
        [pscustomobject]@{
            EndOfJson = 'EndOfJson'
            CurrentVersion = [version]'2.2.0'
            TotalCount = 1
            PassedCount = 1
            FailedCount = 0
            ErrorCount = 0
            InvestigateCount = 0
            SkippedCount = 0
            NotRunCount = 0
            OutputFiles = [pscustomobject]@{ OutputHtmlFile = $reportPath }
            Tests = @([pscustomobject]@{ Result = 'Passed'; ErrorRecord = @() })
        }
    }
}
Describe 'Default-disabled drift isolation' {
    AfterEach {
        Restore-ProcessEnvironmentVariable -Name 'MAESTER_FOLDER_DRIFT' -Value $script:originalDriftRoot
        Restore-ProcessEnvironmentVariable -Name 'DRIFT_TEST_MARKER' -Value $script:originalMarker
    }
    It 'isolates and restores an inherited root when failure is <fails>' -ForEach @(@{fails=$false}, @{fails=$true}) {
        $maesterInvokeParameters = @{}; $testsPath = 'fixture-tests'
        $tempRoot = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
        $script:throwDuringRun = $fails
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'unapproved-inherited-folder', 'Process')
        if ($fails) { { & $script:invokeBlock } | Should -Throw '*controlled Maester failure*' }
        else { & $script:invokeBlock | Out-Null }
        $script:observedDriftRoot | Should -BeNullOrEmpty
        [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') | Should -BeExactly 'unapproved-inherited-folder'
    }
    It 'preserves an unset root after the run when failure is <fails>' -ForEach @(@{fails=$false}, @{fails=$true}) {
        $maesterInvokeParameters = @{}; $testsPath = 'fixture-tests'; $script:throwDuringRun = $false
        $tempRoot = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [System.Management.Automation.Language.NullString]::Value, 'Process')
        $script:throwDuringRun = $fails
        if ($fails) { { & $script:invokeBlock } | Should -Throw '*controlled Maester failure*' }
        else { & $script:invokeBlock | Out-Null }
        $script:observedDriftRoot | Should -BeNullOrEmpty
        [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') | Should -Be $null
    }
    It 'excludes the upstream drift file before Pester discovery while ordinary tests run' {
        $testsPath = Join-Path $TestDrive 'suite'
        $drift = Join-Path $testsPath 'Maester/Drift'; $null = New-Item -ItemType Directory -Path $drift
        @'
Describe 'Ordinary assessment fixture' { It 'runs' { 1 | Should -Be 1 } }
'@ | Set-Content (Join-Path $testsPath 'Ordinary.Tests.ps1')
        @'
BeforeDiscovery {
    [IO.File]::WriteAllText($env:DRIFT_TEST_MARKER, 'unapproved discovery')
    throw 'Drift discovery must not run in the default assessment.'
}
Describe 'Drift' { It 'must not run' { $false | Should -BeTrue } }
'@ | Set-Content (Join-Path $drift 'MT1060Drift.tests.ps1')
        $configStart = $script:runner.IndexOf('$pesterConfig = [PesterConfiguration]@{')
        $configEnd = $script:runner.IndexOf('$maesterInvokeParameters =', $configStart)
        if ($configStart -lt 0 -or $configEnd -lt $configStart) { throw 'Production Pester configuration was not found.' }
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:runner, [ref]$null, [ref]$null)
        $excludeDrift = $ast.Find({
            param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -ceq '$pesterConfig.Run.ExcludePath'
        }, $true)
        $configuration = $script:runner.Substring($configStart, $configEnd - $configStart) + $excludeDrift.Extent.Text
        $harness = @'
param([string]$TestsPath)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 6.2.0 -Force
$junitPath = Join-Path (Split-Path $TestsPath -Parent) 'discovery-results.xml'
'@ + "`n" + $configuration + @'

$pesterConfig.Run.Path = $TestsPath
$pesterConfig.Run.PassThru = $true
$pesterConfig.Output.Verbosity = 'None'
$result = Invoke-Pester -Configuration $pesterConfig
if ($result.TotalCount -ne 1 -or $result.PassedCount -ne 1 -or $result.FailedContainers.Count -ne 0) { exit 1 }
'@
        $path = Join-Path $TestDrive 'discovery-harness.ps1'; $harness | Set-Content $path
        $env:DRIFT_TEST_MARKER = Join-Path $TestDrive 'discovery-marker'
        $exe = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
        $output = & $exe -NoProfile -File $path -TestsPath $testsPath 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        Test-Path $env:DRIFT_TEST_MARKER | Should -BeFalse
    }
}
