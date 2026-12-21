Describe 'Maester runner result boundary' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_MODE', 'RUNNER_TEST_STORAGE', 'RUNNER_TEST_FAIL_UPLOAD',
                       'RUNNER_TEST_MAIL_PARAMETER', 'RUNNER_TEST_MAIL_VARIABLE', 'RUNNER_TEST_MAIL_TRANSPORT',
                       'RUNNER_TEST_MAIL_JOB_ID', 'RUNNER_TEST_CLAIM_ROOT', 'RUNNER_TEST_CLAIM_FAILURE', 'RUNNER_TEST_DASHBOARD_CONTAINER') {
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
    $runBlock = $source.Substring($start, $end - $start)
    $mailStart = $source.IndexOf('if (-not $MailRecipient) {')
    $mailEnd = $source.IndexOf('$tempRoot =', $mailStart)
    if ($mailStart -lt 0 -or $mailEnd -le $mailStart) { throw 'Could not isolate the production mail fallback.' }
    $mailFallback = $source.Substring($mailStart, $mailEnd - $mailStart)
    $claimStart = $source.IndexOf('function New-MaesterMailClaim {')
    $claimEnd = $source.IndexOf('function Set-BlobContent {', $claimStart)
    if ($claimStart -lt 0 -or $claimEnd -le $claimStart) { throw 'Could not isolate the production mail claim.' }
    $mailClaim = $source.Substring($claimStart, $claimEnd - $claimStart)
    $harness = @'
Import-Module Pester -RequiredVersion 6.2.0
$ErrorActionPreference = 'Continue'
$maesterInvokeParameters = @{}
$tempRoot = $env:RUNNER_TEST_TEMP_ROOT
$testsPath = $tempRoot
$StorageAccountName = $env:RUNNER_TEST_STORAGE
$ExportContainer = 'archive'
$DashboardContainer = if ($env:RUNNER_TEST_DASHBOARD_CONTAINER) { $env:RUNNER_TEST_DASHBOARD_CONTAINER } else { 'latest' }
$MailRecipient = $env:RUNNER_TEST_MAIL_PARAMETER
if ($env:RUNNER_TEST_MAIL_JOB_ID) {
  $PSPrivateMetadata = @{ JobId = [pscustomobject]@{ Guid = $env:RUNNER_TEST_MAIL_JOB_ID } }
}
$latestPath = Join-Path $tempRoot 'latest.blob'
Set-Content -LiteralPath $latestPath -Value '<html>last good assessment</html>'
if ($env:RUNNER_TEST_MODE -eq 'stale-junit') {
  Set-Content -LiteralPath (Join-Path $tempRoot 'pester-junit.xml') '<testsuites tests="2" errors="0" failures="1" disabled="0" />'
}
function Write-Step { param([string] $Message) }
function Get-AutomationVariable {
  param([string]$Name)
  if ($Name -cne 'MailRecipient') { throw 'Unexpected Automation variable.' }
  $env:RUNNER_TEST_MAIL_VARIABLE
}
Import-Module (New-Module -Name Maester -ScriptBlock {
  function Send-MtMail {
    [CmdletBinding()]
    param($MaesterResults, [string[]]$Recipient, [string]$UserId, [string]$TestResultsUri)
    [ordered]@{
      Recipient = $Recipient
      UserId = $UserId
      UriWasBound = $PSBoundParameters.ContainsKey('TestResultsUri')
      FailedCount = $MaesterResults.FailedCount
    } | ConvertTo-Json -Compress | Add-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'mail-attempts')
    if ($env:RUNNER_TEST_MAIL_TRANSPORT -ceq 'error') { Write-Error 'private mail transport fault' }
    if ($env:RUNNER_TEST_MAIL_TRANSPORT -ceq 'unknown') { throw 'private response loss after dispatch' }
  }
  Export-ModuleMember -Function Send-MtMail
})
function Invoke-Maester {
  [CmdletBinding()]
  param($Path,$OutputFolder,$OutputFolderFileName,[switch]$NonInteractive,[switch]$DisableTelemetry,[switch]$PassThru,$PesterConfiguration,
        $MailRecipient,$MailUserId)
  if ($PSBoundParameters.ContainsKey('MailRecipient') -or $PSBoundParameters.ContainsKey('MailUserId')) {
    throw 'Inline mail arguments reached the assessment.'
  }
  if ($DisableTelemetry) {
    New-Item -Path (Join-Path $tempRoot 'telemetry-disabled') -ItemType File | Out-Null
  }
  if ($env:RUNNER_TEST_MODE -eq 'throw') { throw 'simulated execution failure' }
  if ($env:RUNNER_TEST_MODE -eq 'result') {
    try { Write-Error -ErrorAction Stop 'Handled assertion diagnostic inside Maester.' }
    catch {}
  }
  if ($env:RUNNER_TEST_MODE -eq 'graph-stream-error') { Write-Error 'Graph entitlement management request forbidden (403).' }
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
  if ($PassThru) {
    $engineErrors = [int]($env:RUNNER_TEST_MODE -eq 'mixed-discovery-error')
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
        [pscustomobject]@{ Result = $outcome; ErrorRecord = @([pscustomobject]@{ FullyQualifiedErrorId = $reason }) }
      )
    }
  }
}
function Get-PlainToken { 'test-token' }
function Invoke-WebRequest {
  [CmdletBinding()]
  param($Method,$Uri,$Headers,$ContentType,$Body,[switch]$SkipHttpErrorCheck,$MaximumRedirection,$MaximumRetryCount,$TimeoutSec)
  if ($Uri -cnotmatch '^https://testaccount\.blob\.core\.windows\.net/latest/mail-claims/azure-automation/(?<Job>[0-9a-f-]+)\.json$' -or
      $Headers.Authorization -cne 'Bearer test-token' -or $MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0) {
    throw 'Unexpected claim transport.'
  }
  $claimRoot = if ($env:RUNNER_TEST_CLAIM_ROOT) { $env:RUNNER_TEST_CLAIM_ROOT } else { $env:RUNNER_TEST_TEMP_ROOT }
  $path = Join-Path $claimRoot "$($Matches.Job).claim"
  if ($Method -ceq 'Head') {
    if (-not (Test-Path -LiteralPath $path)) { return @{ StatusCode = 404; Headers = @{} } }
    switch ($env:RUNNER_TEST_CLAIM_FAILURE) {
      'duplicate-marker' { return @{ StatusCode = 200; Headers = @{ 'x-ms-meta-maesterclaim' = @('v1', 'v2') } } }
      'string-head-status' { return @{ StatusCode = '200'; Headers = @{ 'x-ms-meta-maesterclaim' = 'v1' } } }
    }
    return @{ StatusCode = 200; Headers = @{ 'x-ms-meta-maesterclaim' = 'v1' } }
  }
  if ($Method -cne 'Put' -or $Headers['If-None-Match'] -cne '*' -or $Headers['x-ms-meta-maesterclaim'] -cne 'v1') {
    throw 'Expected a create-only claim.'
  }
  if ($env:RUNNER_TEST_CLAIM_FAILURE -ceq 'denied') { return @{ StatusCode = 403; Headers = @{} } }
  if ($env:RUNNER_TEST_CLAIM_FAILURE -ceq 'missing-claim-container') { return @{ StatusCode = 404; Headers = @{ 'x-ms-error-code' = 'ContainerNotFound' } } }
  try { $created = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write) }
  catch [IO.IOException] {
    if (-not (Test-Path -LiteralPath $path)) { throw }
    switch ($env:RUNNER_TEST_CLAIM_FAILURE) {
      'blob-already-exists' { return @{ StatusCode = 409; Headers = @{ 'x-ms-error-code' = @('BlobAlreadyExists') } } }
      'wrong-code-for-status' { return @{ StatusCode = 409; Headers = @{ 'x-ms-error-code' = 'ConditionNotMet' } } }
      'ambiguous-code' { return @{ StatusCode = 409; Headers = @{ 'x-ms-error-code' = @('BlobAlreadyExists', 'LeaseIdMissing') } } }
    }
    return @{ StatusCode = 412; Headers = @{ 'x-ms-error-code' = 'ConditionNotMet' } }
  }
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
    $created.Write($bytes, 0, $bytes.Length)
  }
  finally { $created.Dispose() }
  switch ($env:RUNNER_TEST_CLAIM_FAILURE) {
    'unknown' { throw 'mocked claim response lost' }
    'string-create-status' { return @{ StatusCode = '201'; Headers = @{} } }
    'create-with-error' { return @{ StatusCode = 201; Headers = @{ 'x-ms-error-code' = 'LeaseIdMissing' } } }
  }
  return @{ StatusCode = 201; Headers = @{} }
}
function Compress-GzipFile { param($InputPath, $OutputPath) }
function Set-BlobContent {
  param($AccountName, $Container, $BlobName, $SourcePath, $StorageToken, $ContentType, $AccessTier, $ContentEncoding)
  if ($BlobName -eq 'latest.html') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'latest-attempted') -Value $Container
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated upload failure' }
    Copy-Item -LiteralPath $SourcePath -Destination $latestPath
  }
}
'@ + "`n" + $mailClaim + "`n" + $mailFallback + "`n" + $runBlock + "`nWrite-Output 'RUNNER_SUCCESS'`n"
    $harnessPath = Join-Path $TestDrive 'runner-harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness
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

  It 'preserves genuine test findings as a successful runner result' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'finding'
    $env:RUNNER_TEST_MODE = 'result'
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

  It 'keeps optional mail out of the assessment and makes one sender call for <Name>' -ForEach @(
    @{ Name = 'explicit recipient'; Explicit = 'explicit@example.invalid'; Fallback = 'fallback@example.invalid'; Expected = 'explicit@example.invalid' },
    @{ Name = 'Automation variable recipient'; Explicit = ''; Fallback = 'fallback@example.invalid'; Expected = 'fallback@example.invalid' },
    @{ Name = 'unset recipient'; Explicit = ''; Fallback = ''; Expected = '' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ([guid]::NewGuid().ToString())
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'testaccount'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $env:RUNNER_TEST_MAIL_PARAMETER = $Explicit
    $env:RUNNER_TEST_MAIL_VARIABLE = $Fallback
    $env:RUNNER_TEST_MAIL_TRANSPORT = ''
    $env:RUNNER_TEST_MAIL_JOB_ID = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'
    try {
      New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
      $attempts = Join-Path $env:RUNNER_TEST_TEMP_ROOT 'mail-attempts'
      if ($Expected) {
        $lines = @(Get-Content -LiteralPath $attempts)
        $lines.Count | Should -Be 1
        $attempt = ConvertFrom-Json $lines[0]
        $attempt.Recipient | Should -Be @($Expected)
        $attempt.UserId | Should -BeExactly $Expected
        $attempt.UriWasBound | Should -BeFalse
        $attempt.FailedCount | Should -Be 1
        ($output -join "`n") | Should -Match 'Delivery remains unverified'
      }
      else {
        Test-Path -LiteralPath $attempts | Should -BeFalse
        @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Filter '*.claim').Count | Should -Be 0
      }
      ($output -join "`n") | Should -Not -Match '@example\.invalid'
    }
    finally {
      $env:RUNNER_TEST_MAIL_PARAMETER = $null
      $env:RUNNER_TEST_MAIL_VARIABLE = $null
      $env:RUNNER_TEST_MAIL_TRANSPORT = $null
      $env:RUNNER_TEST_MAIL_JOB_ID = $null
    }
  }

  It 'does not claim or send mail when the assessment fails with <Mode>' -ForEach @(
    @{ Mode = 'graph-report-error'; Expected = 'assessment.maesterErrors' },
    @{ Mode = 'mixed-discovery-error'; Expected = 'assessment.junitErrors' },
    @{ Mode = 'ambiguous-report'; Expected = 'assessment.reportOutputInvalid' },
    @{ Mode = 'stale-junit'; Expected = 'assessment.outputAlreadyExists' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive "mail-assessment-$Mode"
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'testaccount'
    $env:RUNNER_TEST_MAIL_PARAMETER = 'test@example.invalid'
    $env:RUNNER_TEST_MAIL_JOB_ID = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'
    try {
      New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 1
      ($output -join "`n") | Should -Match ([regex]::Escape($Expected))
      Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'mail-attempts') | Should -BeFalse
      @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Filter '*.claim').Count | Should -Be 0
    }
    finally {
      $env:RUNNER_TEST_MAIL_PARAMETER = $null
      $env:RUNNER_TEST_MAIL_JOB_ID = $null
    }
  }

  It 'does not retry the exported mail command after <Transport> dispatch' -ForEach @(
    @{ Transport = 'error'; Failure = 'assessment.mailDispatchErrors' },
    @{ Transport = 'unknown'; Failure = 'assessment.mailDispatchFailed' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive "mail-$Transport"
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'testaccount'
    $env:RUNNER_TEST_MAIL_PARAMETER = 'test@example.invalid'
    $env:RUNNER_TEST_MAIL_TRANSPORT = $Transport
    $env:RUNNER_TEST_MAIL_JOB_ID = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'
    try {
      New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 1
      ($output -join "`n") | Should -Match ([regex]::Escape($Failure))
      ($output -join "`n") | Should -Not -Match 'Delivery remains unverified|private mail transport|private response loss'
      @(Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'mail-attempts')).Count | Should -Be 1
      Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted') | Should -BeFalse
    }
    finally {
      $env:RUNNER_TEST_MAIL_PARAMETER = $null
      $env:RUNNER_TEST_MAIL_TRANSPORT = $null
      $env:RUNNER_TEST_MAIL_JOB_ID = $null
    }
  }

  It 'checks <Mode> when a fresh process replays the same Automation job ID' -ForEach @(
    @{ Mode = 'verified-precondition'; Suppressed = $true }
    @{ Mode = 'blob-already-exists'; Suppressed = $true }
    @{ Mode = 'archive-dashboard'; Suppressed = $true }
    @{ Mode = 'wrong-code-for-status'; Suppressed = $false }
    @{ Mode = 'ambiguous-code'; Suppressed = $false }
    @{ Mode = 'duplicate-marker'; Suppressed = $false }
    @{ Mode = 'string-head-status'; Suppressed = $false }
  ) {
    $caseRoot = Join-Path $TestDrive "replay-$Mode"
    $env:RUNNER_TEST_CLAIM_ROOT = Join-Path $caseRoot 'shared-claims'
    $first = Join-Path $caseRoot 'first-send'
    $replay = Join-Path $caseRoot 'same-job-replay'
    $different = Join-Path $caseRoot 'different-schedule-job'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_CLAIM_ROOT,$first,$replay,$different | Out-Null
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'testaccount'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $env:RUNNER_TEST_MAIL_PARAMETER = 'test@example.invalid'
    try {
      $env:RUNNER_TEST_MAIL_JOB_ID = '11fa93fa-c7f2-4a2f-8446-84af362a60b9'
      $env:RUNNER_TEST_TEMP_ROOT = $first
      $env:RUNNER_TEST_MAIL_TRANSPORT = 'unknown'
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 1
      ($output -join "`n") | Should -Match 'assessment.mailDispatchFailed'
      @(Get-Content -LiteralPath (Join-Path $first 'mail-attempts')).Count | Should -Be 1

      $env:RUNNER_TEST_TEMP_ROOT = $replay
      $env:RUNNER_TEST_MAIL_TRANSPORT = ''
      $env:RUNNER_TEST_CLAIM_FAILURE = $Mode
      if ($Mode -eq 'archive-dashboard') { $env:RUNNER_TEST_DASHBOARD_CONTAINER = 'archive' }
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      if ($Suppressed) {
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        ($output -join "`n") | Should -Match 'claim already exists. Delivery remains unverified'
      }
      else {
        $LASTEXITCODE | Should -Be 1
        ($output -join "`n") | Should -Match 'assessment.mailClaimUnverified'
      }
      Test-Path -LiteralPath (Join-Path $replay 'mail-attempts') | Should -BeFalse
      if ($Mode -eq 'archive-dashboard') {
        Get-Content -LiteralPath (Join-Path $replay 'latest-attempted') | Should -BeExactly 'archive'
      }

      $env:RUNNER_TEST_CLAIM_FAILURE = $null
      $env:RUNNER_TEST_MAIL_JOB_ID = '22ae9e46-ef1d-4493-a2b7-b871476e43ed'
      $env:RUNNER_TEST_TEMP_ROOT = $different
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
      @(Get-Content -LiteralPath (Join-Path $different 'mail-attempts')).Count | Should -Be 1
      @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_CLAIM_ROOT -Filter '*.claim').Count | Should -Be 2
    }
    finally {
      $env:RUNNER_TEST_MAIL_PARAMETER = $null
      $env:RUNNER_TEST_MAIL_TRANSPORT = $null
      $env:RUNNER_TEST_MAIL_JOB_ID = $null
      $env:RUNNER_TEST_DASHBOARD_CONTAINER = $null
      $env:RUNNER_TEST_CLAIM_FAILURE = $null
      $env:RUNNER_TEST_CLAIM_ROOT = $null
    }
  }

  It 'does not send when the mail claim is <Mode>' -ForEach @(
    @{ Mode = 'denied'; JobId = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'; Storage = 'testaccount'; Expected = 'assessment.mailClaimUnverified'; ClaimCount = 0 },
    @{ Mode = 'unknown'; JobId = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'; Storage = 'testaccount'; Expected = 'assessment.mailClaimUnverified'; ClaimCount = 1 },
    @{ Mode = 'string-create-status'; JobId = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'; Storage = 'testaccount'; Expected = 'assessment.mailClaimUnverified'; ClaimCount = 1 },
    @{ Mode = 'create-with-error'; JobId = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'; Storage = 'testaccount'; Expected = 'assessment.mailClaimUnverified'; ClaimCount = 1 },
    @{ Mode = 'missing-claim-container'; JobId = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'; Storage = 'testaccount'; Expected = 'assessment.mailClaimUnverified'; ClaimCount = 0 },
    @{ Mode = 'without-job-id'; JobId = ''; Storage = 'testaccount'; Expected = 'assessment.mailJobIdUnavailable'; ClaimCount = 0 },
    @{ Mode = 'without-storage'; JobId = '8284444c-f05c-4ca7-87f8-a8c8b44e6d54'; Storage = ''; Expected = 'assessment.mailClaimStorageUnavailable'; ClaimCount = 0 }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive "claim-$Mode"
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = $Storage
    $env:RUNNER_TEST_MAIL_PARAMETER = 'test@example.invalid'
    $env:RUNNER_TEST_MAIL_JOB_ID = $JobId
    $env:RUNNER_TEST_CLAIM_FAILURE = $Mode
    try {
      New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 1
      ($output -join "`n") | Should -Match ([regex]::Escape($Expected))
      Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'mail-attempts') | Should -BeFalse
      @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Filter '*.claim').Count | Should -Be $ClaimCount
      if ($Mode -eq 'unknown') {
        $env:RUNNER_TEST_CLAIM_ROOT = $env:RUNNER_TEST_TEMP_ROOT
        $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'unknown-claim-replay'
        $env:RUNNER_TEST_CLAIM_FAILURE = $null
        New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
        $output = & pwsh -NoProfile -File $harnessPath 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        ($output -join "`n") | Should -Match 'claim already exists. Delivery remains unverified'
        Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'mail-attempts') | Should -BeFalse
        @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_CLAIM_ROOT -Filter '*.claim').Count | Should -Be 1
      }
    }
    finally {
      $env:RUNNER_TEST_MAIL_PARAMETER = $null
      $env:RUNNER_TEST_MAIL_JOB_ID = $null
      $env:RUNNER_TEST_CLAIM_FAILURE = $null
      $env:RUNNER_TEST_CLAIM_ROOT = $null
    }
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
