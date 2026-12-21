BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '../scripts/MaesterDrift/Maester.DriftRun.psm1') -Force
}

Describe 'Approved drift report health' {
    InModuleScope Maester.DriftRun {
        BeforeAll {
            function script:Invoke-Maester {
                [CmdletBinding()]
                param($DriftRoot, $PassThru, $OutputFolder, $OutputFolderFileName, $PesterConfiguration)
                Set-Content -LiteralPath $PesterConfiguration.TestResult.OutputPath.Value $script:driftFixture.Junit
                foreach ($name in 'approved-drift.html','approved-drift.json','approved-drift.md','approved-drift-summary.md') {
                    Set-Content -LiteralPath (Join-Path $OutputFolder $name) 'offline report'
                }
                if ($script:driftFixture.Emit) { Write-Error 'offline operational failure' -ErrorAction Continue }
                $script:driftFixture.Result
            }
        }
        AfterAll { Remove-Item -LiteralPath Function:Invoke-Maester }
        BeforeEach {
            $run = New-MaesterDriftRunRoot
            $stageRoot = Join-Path $run.StagingParent ('maester-drift-' + ('a' * 32))
            $null = [IO.Directory]::CreateDirectory($stageRoot)
            $suite = Join-Path $run.Root 'MT1060Drift.tests.ps1'
            $receipt = [pscustomobject]@{ StageRoot = $stageRoot; CaseCount = 1; CaseIds = @('fixture') }
            $script:driftFixture = @{
                Suite = $suite; Junit = '<testsuites tests="4" errors="0" failures="1" disabled="0" />'
                Emit = $false
                Result = [pscustomobject]@{
                    EndOfJson = 'EndOfJson'; CurrentVersion = '2.2.0'; TotalCount = 4; ErrorCount = 0
                    PassedCount = 3; FailedCount = 1; InvestigateCount = 0; SkippedCount = 0; NotRunCount = 0
                    Tests = @(foreach ($n in 1..4) {
                        [pscustomobject]@{
                            Id = "MT1060.fixture.$n"; ScriptBlockFile = $suite; ResultDetail = @{ TestResult = 'expected policy finding' }
                            Result = $(if ($n -eq 4) { 'Failed' } else { 'Passed' })
                            ErrorRecord = @(if ($n -eq 4) { [pscustomobject]@{ FullyQualifiedErrorId = 'PesterAssertionFailed' } })
                        }
                    })
                }
            }
            Mock Assert-MaesterDriftSuite { $script:driftFixture.Suite }
            $parameters = @{
                Receipt = $receipt; RunRoot = $run.Root; OutputParent = $run.OutputParent
                TestsPath = $run.Root; SuitePath = $suite
                MaesterInvokeParameters = @{ PesterConfiguration = [PesterConfiguration]::Default }
            }
        }
        AfterEach {
            Remove-DriftOwnedDirectory -Path $run.Root -Parent $run.Parent -LeafPattern ('^' + [regex]::Escape($run.Leaf) + '\z')
            Remove-Variable driftFixture -Scope Script -ErrorAction SilentlyContinue
        }
        It 'accepts an accounted policy assertion and cleans the stage' {
            (Invoke-MaesterApprovedDrift @parameters).Result.FailedCount | Should -Be 1
            Test-Path -LiteralPath $stageRoot | Should -BeFalse
        }
        It 'blocks <fault> despite existing report artifacts and cleans the stage' -ForEach @(
            @{ fault = 'emitted error'; code = 'drift.assessmentExecutionFailed' }
            @{ fault = 'structured error'; code = 'drift.assessmentExecutionFailed' }
            @{ fault = 'missing engine count'; code = 'drift.junitInvalid' }
            @{ fault = 'contradictory engine count'; code = 'drift.junitCountMismatch' }
            @{ fault = 'contradictory summary count'; code = 'drift.resultAccounting' }
        ) {
            switch ($fault) {
                'emitted error' { $script:driftFixture.Emit = $true }
                'structured error' { $script:driftFixture.Result.Tests[3].ErrorRecord[0].FullyQualifiedErrorId = 'System.IO.IOException' }
                'missing engine count' { $script:driftFixture.Junit = $script:driftFixture.Junit.Replace(' failures="1"', '') }
                'contradictory engine count' { $script:driftFixture.Junit = $script:driftFixture.Junit.Replace('failures="1"', 'failures="0"') }
                'contradictory summary count' { $script:driftFixture.Result.FailedCount = 0 }
            }
            $failure = try { Invoke-MaesterApprovedDrift @parameters } catch { $_ }
            $failure.Exception.Message | Should -BeExactly 'drift.runFailed'
            $failure.Exception.Data['InvocationException'].Message | Should -BeExactly $code
            Test-Path -LiteralPath $stageRoot | Should -BeFalse
        }
    }
}
