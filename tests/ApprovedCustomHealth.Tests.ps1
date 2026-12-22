BeforeDiscovery {
  Import-Module (Join-Path $PSScriptRoot '../scripts/Maester.CustomTests.psm1') -Force
}

Describe 'Approved custom report health' {
  InModuleScope Maester.CustomTests {
    BeforeEach {
      $output = Join-Path $TestDrive 'assessment.html'
      $junit = Join-Path $TestDrive 'pester.xml'
      Set-Content -LiteralPath $output '<html>policy finding</html>'
      $result = [pscustomobject]@{
        EndOfJson = 'EndOfJson'; CurrentVersion = '2.2.0'; TotalCount = 3; ErrorCount = 0
        PassedCount = 1; FailedCount = 1; SkippedCount = 1; NotRunCount = 0; InvestigateCount = 0
        Tests = @(
          [pscustomobject]@{ Result = 'Passed'; ErrorRecord = @() }
          [pscustomobject]@{ Result = 'Failed'; ErrorRecord = @([pscustomobject]@{ FullyQualifiedErrorId = 'PesterAssertionFailed' }) }
          [pscustomobject]@{ Result = 'Skipped'; ErrorRecord = @() }
        )
        OutputFiles = [pscustomobject]@{ OutputHtmlFile = $output }
      }
      Set-Content -LiteralPath $junit '<testsuites tests="3" errors="0" failures="1" disabled="1" />'
    }
    It 'accepts a report with an accounted policy assertion and skip' {
      (Assert-AutomationCustomAssessment @($result) $junit $TestDrive).FailedCount | Should -Be 1
    }
    It 'rejects missing or contradictory engine accounting <attributes>' -ForEach @(
      @{ attributes = 'tests="3" errors="0" disabled="1"' }
      @{ attributes = 'tests="3" errors="0" failures="1"' }
      @{ attributes = 'tests="3" errors="0" failures="0" disabled="1"' }
      @{ attributes = 'tests="3" errors="0" failures="1" disabled="0"' }
      @{ attributes = 'tests="3" errors="0" failures="1" disabled="2"' }
    ) {
      Set-Content -LiteralPath $junit "<testsuites $attributes />"
      { Assert-AutomationCustomAssessment @($result) $junit $TestDrive } | Should -Throw '*custom.assessmentInvalid*'
    }
    It 'rejects a contradictory structured count even with valid JUnit' {
      $result.SkippedCount = 0
      { Assert-AutomationCustomAssessment @($result) $junit $TestDrive } | Should -Throw '*custom.assessmentInvalid*'
    }
  }
}
