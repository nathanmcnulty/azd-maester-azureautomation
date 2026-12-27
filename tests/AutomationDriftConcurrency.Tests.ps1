#Requires -Version 7.6
Describe 'Shared Automation process state' {
    BeforeAll {
        $source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw
        $prefix = $source.IndexOf('$runtimeGateKey = [string]::Intern(')
        $body = $source.IndexOf("$([char]36)ErrorActionPreference = 'Stop'")
        $suffix = $source.LastIndexOf("}`nfinally {`n  try {")
        if ($prefix -lt 0 -or $body -le $prefix -or $suffix -le $body) { throw 'Cannot locate the maintained gate.' }
        $gatePrefix = $source.Substring($prefix, $body - $prefix)
        $gateSuffix = $source.Substring($suffix)
        $pipeline = @'
param($Mode, $Attempted, $Entered, $Release)
$Attempted.Set()
'@ + "`n" + $gatePrefix + @'
    $before = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    try {
        $env:PSModulePath = "$Mode-fixture-modules"
        if ($Mode -eq 'ordinary') { $env:MAESTER_FOLDER_DRIFT = $null }
        else { $env:MAESTER_FOLDER_DRIFT = "$Mode-fixture-input" }
        $Entered.Set()
        if (-not $Release.Wait(10000)) { throw 'Fixture timed out while inside the gate.' }
        [pscustomobject]@{ Before=$before; During=$env:MAESTER_FOLDER_DRIFT; Modules=$env:PSModulePath }
    }
    finally {
        $restore = if ($null -eq $before) { [Management.Automation.Language.NullString]::Value } else { $before }
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restore, 'Process')
    }
'@ + "`n" + $gateSuffix
    }

    It 'keeps approved snapshots isolated when overlapping with <firstMode>' -ForEach @(
        @{firstMode='ordinary'}, @{firstMode='approved-first'}
    ) {
        $baseDrift = $env:MAESTER_FOLDER_DRIFT
        $baseModulePath = $env:PSModulePath
        $firstAttempt = [Threading.ManualResetEventSlim]::new()
        $secondAttempt = [Threading.ManualResetEventSlim]::new()
        $firstEntered = [Threading.ManualResetEventSlim]::new()
        $secondEntered = [Threading.ManualResetEventSlim]::new()
        $firstRelease = [Threading.ManualResetEventSlim]::new()
        $secondRelease = [Threading.ManualResetEventSlim]::new($true)
        $first = [PowerShell]::Create()
        $second = [PowerShell]::Create()
        try {
            # Runspace initialization itself can rewrite the module path.
            # Warm both peer runspaces before checking work inside the gate.
            foreach ($peer in @($first,$second)) {
                $null = $peer.AddScript('$null').Invoke()
                $peer.Commands.Clear()
            }
            $baselineModules = $env:PSModulePath
            $null = $first.AddScript($pipeline).AddArgument($firstMode).AddArgument($firstAttempt).AddArgument($firstEntered).AddArgument($firstRelease)
            $firstHandle = $first.BeginInvoke()
            $firstEntered.Wait(5000) | Should -BeTrue
            $null = $second.AddScript($pipeline).AddArgument('approved-second').AddArgument($secondAttempt).AddArgument($secondEntered).AddArgument($secondRelease)
            $secondHandle = $second.BeginInvoke()
            $secondAttempt.Wait(5000) | Should -BeTrue
            $secondEntered.Wait(200) | Should -BeFalse
            $firstRelease.Set()
            $firstResult = @($first.EndInvoke($firstHandle))[0]
            $secondResult = @($second.EndInvoke($secondHandle))[0]
            $first.HadErrors | Should -BeFalse
            $second.HadErrors | Should -BeFalse
            $firstResult.Modules | Should -BeExactly "$firstMode-fixture-modules"
            $secondResult.Modules | Should -BeExactly 'approved-second-fixture-modules'
            $secondResult.Before | Should -BeExactly $baseDrift
            $secondResult.During | Should -BeExactly 'approved-second-fixture-input'
            $env:PSModulePath | Should -BeExactly $baselineModules
            $env:MAESTER_FOLDER_DRIFT | Should -BeExactly $baseDrift
        }
        finally {
            $firstRelease.Set()
            $first.Dispose(); $second.Dispose()
            $env:PSModulePath = $baseModulePath
            foreach ($event in @($firstAttempt,$secondAttempt,$firstEntered,$secondEntered,$firstRelease,$secondRelease)) { $event.Dispose() }
        }
    }
}
