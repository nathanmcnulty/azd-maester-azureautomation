function New-TestAutomationReceipt {
  param([string]$JobId = '11111111-1111-4111-8111-111111111111')
  [ordered]@{
    SchemaVersion = 1; Kind = 'MaesterAutomationAssessment'; RequestedJobId = $JobId
    StartedAt = [datetimeoffset]::UtcNow.ToString('o'); CompletedAt = [datetimeoffset]::UtcNow.ToString('o')
    Runtime = @{ PowerShell = '7.6.9'; DotNet = '10.0.14'; Edition = 'Core'; Modules = @{ 'PackageManagement' = '1.4.8.1'; 'PowerShellGet' = '2.2.6'; 'Az.Accounts' = '5.5.5'; 'Microsoft.Graph.Authentication' = '2.42.0'; Pester = '6.3.0'; Maester = '3.0.0' } }
    Assessment = @{ Outcome = 'Completed'; Counts = @{ TotalCount = 6; PassedCount = 2; FailedCount = 1; ErrorCount = 0; InvestigateCount = 0; SkippedCount = 1; NotRunCount = 2 }; CoreCases = @{ 'MT.1068' = 'Passed'; 'MT.1069' = 'Failed' }; JunitErrors = 0; JunitTests = 4; ReportSha256 = 'a' * 64; JunitSha256 = 'b' * 64 }
    Publication = @{ Archive = 'Published'; Latest = 'Published'; WebApp = 'Disabled'; Mail = 'Disabled' }
  }
}
