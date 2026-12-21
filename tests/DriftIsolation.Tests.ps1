#Requires -Version 7.6
BeforeAll {
    $script:runner = Get-Content (Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
    $start = $script:runner.IndexOf('$previousDriftRoot =')
    $end = $script:runner.IndexOf('  $enabledWorkloads =', $start)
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
    function Invoke-Maester {
        [CmdletBinding()]
        param()
        $script:observedDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
        if ($script:throwDuringRun) { throw 'controlled Maester failure' }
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
    It 'excludes the locked native drift family from the production invocation' {
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput($script:runner, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $arguments = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left.Extent.Text -ceq '$maesterInvokeParameters'
        }, $true)
        $arguments.Right.Extent.Text | Should -Match "ExcludeTestId\s*=\s*@\('MT\.1060'\)"
    }
}
