Describe 'Assessment evidence through the complete maintained Automation runbook' {
  BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    # Keep the legacy execution and publication regressions on their original
    # engine. Native assessment coverage uses the shipped Maester 3.0 adapter.
    $runbookPath = Join-Path $TestDrive 'legacy-runbook.ps1'
    $runbookText = (Get-Content (Join-Path $repoRoot 'scripts/Invoke-MaesterAutomationRunbook.ps1') -Raw).
      Replace("'Maester' = @{ Version = '3.0.0'; Sha256 = '56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10' }",
              "'Maester' = @{ Version = '2.2.0'; Sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C' }")
    Set-Content -LiteralPath $runbookPath -Value $runbookText
    Import-Module (Join-Path $repoRoot 'scripts/Maester.AutomationEvidence.psm1') -Force
    $locks = @{}
    foreach ($match in [regex]::Matches($runbookText, "'(?<Name>[A-Za-z0-9.]+)' = @\{ Version = '(?<Version>[0-9.]+)'; Sha256 = '(?<Hash>[A-F0-9]{64})' \}")) {
      $locks[$match.Groups['Name'].Value] = @{ Version=$match.Groups['Version'].Value; Hash=$match.Groups['Hash'].Value }
    }
    $fixtures = Join-Path $TestDrive 'fixtures'
    New-Item -ItemType Directory $fixtures | Out-Null
    foreach ($name in $locks.Keys) {
      $source = Join-Path $fixtures $name
      New-Item -ItemType Directory $source | Out-Null
      $version = $locks[$name].Version
      Set-Content (Join-Path $source "$name.psd1") "@{RootModule='$name.psm1'; ModuleVersion='$version'; GUID='$([guid]::NewGuid())'; FunctionsToExport=@(); CmdletsToExport=@(); AliasesToExport=@()}"
      Set-Content (Join-Path $source "$name.psm1") 'Export-ModuleMember -Function @() -Cmdlet @() -Alias @()'
      if ($name -eq 'Maester') {
        New-Item -ItemType Directory (Join-Path $source 'maester-tests') | Out-Null
        $recommendation = Join-Path $source 'maester-tests/Maester/Entra/Test-EntraRecommendations.Tests.ps1'
        $null = New-Item -ItemType Directory (Split-Path $recommendation -Parent)
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/Maester220Recommendations.ps1') -Destination $recommendation
        $mdi = Join-Path $source 'maester-tests/Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1'
        $null = New-Item -ItemType Directory -Path (Split-Path $mdi)
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/Maester220MdiHealthIssues.ps1') -Destination $mdi
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/Maester220WhatIfDiscovery.ps1') -Destination (Join-Path (Join-Path $source 'maester-tests') 'Maester/Entra/Test-ConditionalAccessWhatIf.Tests.ps1')
      }
      [IO.Compression.ZipFile]::CreateFromDirectory($source, (Join-Path $fixtures "$name.$version.nupkg"))
    }
    $locks | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $fixtures 'locks.json')
    function Invoke-OfflineAssessment {
      param([string]$Mode='policy',[switch]$RequireNoMail,[switch]$RuntimeOnly,[switch]$NoCorrelation)
      $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
      $null = New-Item -ItemType Directory $caseRoot
      $resultPath = Join-Path $caseRoot 'result.json'
      $start = [Diagnostics.ProcessStartInfo]::new()
      $start.FileName = (Get-Process -Id $PID).Path; $start.UseShellExecute=$false
      $start.RedirectStandardOutput=$true; $start.RedirectStandardError=$true
      foreach ($name in 'TMPDIR','TEMP','TMP') { $start.Environment[$name]=$caseRoot }
      foreach ($argument in @('-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $PSScriptRoot 'fixtures/Invoke-OfflineAssessment.ps1'),'-RunbookPath',$runbookPath,'-Fixtures',$fixtures,'-ResultPath',$resultPath,'-Mode',$Mode)) { $start.ArgumentList.Add($argument) }
      foreach ($flag in 'RequireNoMail','RuntimeOnly','NoCorrelation') { if ($PSBoundParameters[$flag]) { $start.ArgumentList.Add("-$flag") } }
      $process = [Diagnostics.Process]::Start($start)
      try {
        $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) { $process.Kill($true); throw 'Offline assessment timed out.' }
        if (-not (Test-Path $resultPath)) { throw "Harness failed: $($stdout.Result) $($stderr.Result)" }
        $r = Get-Content $resultPath -Raw | ConvertFrom-Json
        $r | Add-Member ExitCode $process.ExitCode
        $r | Add-Member Console ($stdout.Result + $stderr.Result)
        $r
      }
      finally { $process.Dispose() }
    }
    function Get-OfflineReceipt($Result) {
      $lines = @($Result.Output | Where-Object { $_ -like 'MAESTER_ASSESSMENT_RECEIPT_V1:*' })
      $lines.Count | Should -Be 1
      $lines[0].Substring('MAESTER_ASSESSMENT_RECEIPT_V1:'.Length) | ConvertFrom-Json -AsHashtable -DateKind String
    }
  }
  It 'accepts legitimate policy failures and publishes a sanitized job-correlated receipt' {
    $r = Invoke-OfflineAssessment -RequireNoMail
    $r.ExitCode | Should -Be 0 -Because "$($r.Error) $($r.ErrorDetails)"
    $r.Invokes | Should -Be 1
    $r.TelemetryDisabled | Should -BeTrue
    $r.Auth | Should -Be 2
    $r.Uploads.Count | Should -Be 2
    $r.Latest.Trim() | Should -BeExactly '<html>private policy findings</html>'
    $receipt = Get-OfflineReceipt $r
    $receipt.Assessment.Counts.FailedCount | Should -Be 1
    $receipt.Publication.Mail | Should -BeExactly 'Disabled'
    $receipt.Runtime.Modules.Count | Should -Be 6
    $r.Drift | Should -BeNullOrEmpty
    $r.RestoredDrift | Should -BeExactly 'unapproved-inherited-drift'
    $e = Read-AutomationJobEvidence -Output ($r.Output -join "`n") -JobContent $runbookText -ExpectedContent $runbookText -JobId $receipt.RequestedJobId -NotBefore ([datetimeoffset]::UtcNow.AddMinutes(-1))
    $e.Scope | Should -BeExactly 'NoMailAssessmentHealthAndPublication'
    ($receipt | ConvertTo-Json -Depth 8) | Should -Not -Match 'private|offline-token|DIAGNOSTIC|ScriptBlock|ErrorRecord'
  }
  It 'keeps the last good report when Graph failures are present in <Mode>' -ForEach @(
    @{ Mode = 'maester-error'; Expected = 'assessment.maesterErrors' },
    @{ Mode = 'engine-error'; Expected = 'assessment.junitErrors' },
    @{ Mode = 'ambiguous-report'; Expected = 'assessment.reportOutputInvalid' },
    @{ Mode = 'graph-incomplete'; Expected = 'assessment.unverifiedPolicyFinding' },
    @{ Mode = 'graph-nonterminating'; Expected = 'assessment.invocationErrors' }
  ) {
    $r = Invoke-OfflineAssessment -Mode $Mode -RequireNoMail
    $r.ExitCode | Should -Be 1
    $r.Error | Should -BeExactly $Expected
    $r.Invokes | Should -Be 1
    $r.Latest | Should -BeExactly '<html>last good assessment</html>'
    $r.Uploads.Count | Should -Be 0
    ($r.Output -join "`n") | Should -Not -Match 'MAESTER_ASSESSMENT_RECEIPT_V1:|assessment health verified'
  }
  It 'fails closed for <_> before report publication or assessment receipt' -ForEach @('throw','nonterminating','stale-html-only','duplicate-result','zero','no-report','wrong-report','no-junit','maester-error','runtime-error','engine-error','core-missing') {
    $r = Invoke-OfflineAssessment -Mode $_ -RequireNoMail
    $r.ExitCode | Should -Be 1
    $r.Error | Should -Match '^assessment\.|Invoke-Maester failed'
    $r.Invokes | Should -Be 1
    $r.Uploads.Count | Should -Be 0
    ($r.Output -join "`n") | Should -Not -Match 'MAESTER_ASSESSMENT_RECEIPT_V1:'
    $r.RestoredDrift | Should -BeExactly 'unapproved-inherited-drift'
  }
  It 'preserves scheduled ordinary execution without validation metadata' {
    $r = Invoke-OfflineAssessment
    $r.MailCalls | Should -Be 0
    $r.ExitCode | Should -Be 0 -Because $r.Error
    ($r.Output -join "`n") | Should -Not -Match 'MAESTER_ASSESSMENT_RECEIPT_V1:'
  }
  It 'dispatches verified ordinary mail once with <_> configuration' -ForEach @('mail','explicit-mail') {
    $r = Invoke-OfflineAssessment -Mode $_
    $r.ExitCode | Should -Be 0 -Because $r.Error
    $r.Mail | Should -BeExactly 'private-recipient@example.invalid'
    $r.MailUser | Should -BeExactly $r.Mail
    $r.MailCalls | Should -Be 1
    $r.InlineMail | Should -BeFalse
    $r.Uploads.Count | Should -Be 2
    ($r.Output -join "`n") | Should -Not -Match 'MAESTER_ASSESSMENT_RECEIPT_V1:'
  }
  It 'rejects <_> mail before invoking Maester in qualification mode' -ForEach @('mail','explicit-mail') {
    $r = Invoke-OfflineAssessment -Mode $_ -RequireNoMail
    $r.ExitCode | Should -Be 1
    $r.Error | Should -BeExactly 'assessment.mailMustBeDisabled'
    $r.Invokes | Should -Be 0
    $r.Uploads.Count | Should -Be 0
  }
  It 'suppresses mail on an unhealthy assessment with mail configured' {
    $r = Invoke-OfflineAssessment -Mode mail-runtime-error
    $r.Error | Should -BeExactly 'assessment.unclassifiedFailure'
    $r.MailCalls | Should -Be 0
    $r.InlineMail | Should -BeFalse
    $r.Uploads.Count | Should -Be 0
  }
  It 'does not call the sender again after <_>' -ForEach @('mail-send-failure','mail-emitted-error') {
    $r = Invoke-OfflineAssessment -Mode $_
    $r.Error | Should -BeExactly 'assessment.mailDispatchFailed'
    $r.MailCalls | Should -Be 1
    $r.Uploads.Count | Should -Be 0
    $r.Latest | Should -BeExactly '<html>last good assessment</html>'
  }
  It 'rejects qualification without job correlation before importing' {
    $r = Invoke-OfflineAssessment -RequireNoMail -NoCorrelation
    $r.ExitCode | Should -Be 1
    $r.Error | Should -BeExactly 'assessment.validationCorrelationInvalid'
    $r.Imports.Count | Should -Be 0
  }
  It 'records optional locked imports and successful Web App publication' {
    $r = Invoke-OfflineAssessment -Mode optional -RequireNoMail
    $r.ExitCode | Should -Be 0 -Because $r.Error
    $receipt = Get-OfflineReceipt $r
    $receipt.Runtime.Modules.ExchangeOnlineManagement | Should -BeExactly '3.11.1'
    $receipt.Runtime.Modules.MicrosoftTeams | Should -BeExactly '8.1.0'
    $r = Invoke-OfflineAssessment -Mode webapp -RequireNoMail
    $r.ExitCode | Should -Be 0 -Because $r.Error
    (Get-OfflineReceipt $r).Publication.WebApp | Should -BeExactly 'Published'
    $r.Uploads.Count | Should -Be 3
  }
  It 'does not qualify incomplete publication <_>' -ForEach @('archive-failure','no-storage','webapp-incomplete') {
    $r = Invoke-OfflineAssessment -Mode $_ -RequireNoMail
    $r.ExitCode | Should -Be 0 -Because $r.Error
    $receipt = Get-OfflineReceipt $r
    { Read-AutomationJobEvidence -Output ($r.Output -join "`n") -JobContent $runbookText -ExpectedContent $runbookText -JobId $receipt.RequestedJobId -NotBefore ([datetimeoffset]::UtcNow.AddMinutes(-1)) } | Should -Throw '*jobEvidenceInvalidOrMismatched*'
  }
  It 'fails publication <_> without a receipt' -ForEach @('latest-failure','webapp-failure') {
    $r = Invoke-OfflineAssessment -Mode $_ -RequireNoMail
    $r.ExitCode | Should -Be 1
    $r.Error | Should -Match 'Latest report upload failed|PRIVATE_UPLOAD_DIAGNOSTIC'
    ($r.Output -join "`n") | Should -Not -Match 'MAESTER_ASSESSMENT_RECEIPT_V1:'
  }
  It 'keeps runtime-only before authentication, mail configuration, and assessment' {
    $r = Invoke-OfflineAssessment -Mode mail -RuntimeOnly
    $r.ExitCode | Should -Be 0 -Because $r.Error
    $r.Auth | Should -Be 0
    $r.Invokes | Should -Be 0
    $r.Uploads.Count | Should -Be 0
    ($r.Output -join "`n") | Should -Match 'Maester.RuntimeValidation'
    ($r.Output -join "`n") | Should -Not -Match 'MAESTER_ASSESSMENT_RECEIPT_V1:'
  }
}
