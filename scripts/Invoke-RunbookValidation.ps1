#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [Parameter(Mandatory = $true)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $true)]
  [string]$AutomationAccountName,

  [string]$RunbookName = 'maester-runbook',

  [int]$TimeoutMinutes = 20,

  [switch]$RuntimeValidationOnly,

  [switch]$ManualMaester300Trial,

  [switch]$RequireNoMail,
  [switch]$ExpectWebApp,
  [switch]$ExpectExchangeImport,
  [switch]$ExpectTeamsImport,

  [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$trialRunbookName = 'maester-300-manual-trial'
if ($ManualMaester300Trial) {
  if ($PSBoundParameters.ContainsKey('RunbookName') -or $RequireNoMail -or $ExpectWebApp -or
      $ExpectExchangeImport -or $ExpectTeamsImport) {
    throw 'trial.conflictingOptions: the manual trial uses its dedicated non-publishing runbook.'
  }
  $explicitTenant = [guid]::Empty
  if (-not [guid]::TryParse($TenantId, [ref]$explicitTenant) -or $explicitTenant -eq [guid]::Empty) {
    throw 'trial.explicitTenantRequired'
  }
  $RunbookName = $trialRunbookName
  Import-Module (Join-Path $PSScriptRoot 'Maester.Automation300Evidence.psm1') -Force
}
elseif ([string]::Equals($RunbookName, $trialRunbookName, [StringComparison]::OrdinalIgnoreCase)) {
  throw 'trial.explicitManualOptInRequired'
}

function Get-AutomationRawTextResponse {
  param(
    [Parameter(Mandatory)][string]$Uri,
    [Parameter(Mandatory)][hashtable]$Headers,
    [switch]$AllowJsonStringUnwrap
  )

  $response = Invoke-WebRequest -Method GET -Uri $Uri -Headers $Headers -MaximumRedirection 0 -TimeoutSec 30
  $raw = if ($null -eq $response -or $null -eq $response.Content) {
    ''
  }
  elseif ($response.Content -is [byte[]]) {
    [Text.Encoding]::UTF8.GetString($response.Content)
  }
  else {
    [string]$response.Content
  }

  if ($AllowJsonStringUnwrap -and $response -and $response.Headers) {
    $contentTypeValues = $response.Headers['Content-Type']
    $contentType = if ($contentTypeValues) { (@($contentTypeValues) -join ';') } else { '' }
    $trimmed = $raw.Trim()
    if ($contentType -match '(?i)application/json' -and $trimmed.Length -ge 2 -and $trimmed.StartsWith('"') -and $trimmed.EndsWith('"')) {
      $decoded = ConvertFrom-Json -InputObject $trimmed -ErrorAction Stop
      if ($decoded -is [string]) {
        return $decoded
      }
    }
  }

  return $raw
}

if ($RuntimeValidationOnly -and $RequireNoMail) {
  throw 'RuntimeValidationOnly cannot include assessment qualification.'
}
if (-not $RequireNoMail -and ($ExpectWebApp -or $ExpectExchangeImport -or $ExpectTeamsImport)) {
  throw 'Assessment qualification with publication or optional-import expectations requires RequireNoMail.'
}
if ($RequireNoMail) {
  Import-Module (Join-Path $PSScriptRoot 'Maester.AutomationEvidence.psm1') -Force
}


Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-SetupHelpers.psm1') -Force

if (-not $TenantId -and $env:AZURE_TENANT_ID) { $TenantId = $env:AZURE_TENANT_ID }
if ([string]::IsNullOrWhiteSpace($TenantId)) {
  throw 'TenantId is required. Pass -TenantId or set AZURE_TENANT_ID to the expected tenant.'
}

$azAccount = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
if ($ManualMaester300Trial) {
  $resolvedTenant = [guid]::Empty
  if (-not [guid]::TryParse([string]$azAccount.tenantId, [ref]$resolvedTenant) -or $resolvedTenant -ne $explicitTenant) {
    throw 'trial.subscriptionTenantMismatch'
  }
}
$TenantId = $azAccount.tenantId
$armToken = Get-AzCliAccessToken -SubscriptionId $SubscriptionId -TenantId $TenantId -Resource 'https://management.azure.com/'
if ([string]::IsNullOrWhiteSpace($armToken)) { throw 'ARM token acquisition failed for the validated target.' }
$armHeaders = @{ Authorization = "Bearer $armToken" }

$apiVersion = '2023-11-01'
$jobId = [guid]::NewGuid().ToString()
$basePath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName"

$jobParameters = @{}
if ($ManualMaester300Trial) {
  $jobParameters.ManualMaester300Trial = 'true'
  $jobParameters.ValidationJobId = ($jobId | ConvertTo-Json -Compress)
  $jobParameters.ExpectedTenantId = ($explicitTenant.ToString('D') | ConvertTo-Json -Compress)
}
if ($RequireNoMail) {
  $jobParameters.ValidationJobId = ($jobId | ConvertTo-Json -Compress)
  $jobParameters.RequireNoMail = 'true'
}
if ($RuntimeValidationOnly) {
  # ARM job parameter values are strings containing JSON-serialized values.
  # The service deserializes this to the runbook's Boolean, not string truthiness.
  $jobParameters.RuntimeValidationOnly = ($true | ConvertTo-Json -Compress)
}

$jobBody = @{
  properties = @{
    runbook = @{
      name = $RunbookName
    }
    parameters = $jobParameters
  }
} | ConvertTo-Json -Depth 10 -Compress

if ($RuntimeValidationOnly -or $RequireNoMail -or $ManualMaester300Trial) {
  # Only the reviewed maintained runbook is known to honor qualification switches.
  $sourceFile = if ($ManualMaester300Trial) { 'Invoke-Maester300TrialRunbook.ps1' } else { 'Invoke-MaesterAutomationRunbook.ps1' }
  $expectedContent = (Get-Content -LiteralPath (Join-Path $PSScriptRoot $sourceFile) -Raw).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $runbookPath = "$basePath/runbooks/$([uri]::EscapeDataString($RunbookName))"
  try {
    $publishedRunbook = Invoke-RestMethod -Method GET -Uri "https://management.azure.com${runbookPath}?api-version=2024-10-23" -Headers $armHeaders -MaximumRedirection 0 -TimeoutSec 30
    $contentUri = "https://management.azure.com${runbookPath}/content?api-version=2024-10-23"
    $publishedContent = if ($ManualMaester300Trial) {
      Get-AutomationRawTextResponse -Uri $contentUri -Headers $armHeaders -AllowJsonStringUnwrap
    }
    else {
      Invoke-RestMethod -Method GET -Uri $contentUri -Headers $armHeaders -MaximumRedirection 0 -TimeoutSec 30
    }
  }
  catch { throw 'validation.publishedContentUnavailable: cannot verify published source before qualified submission.' }
  if ($publishedRunbook -is [array] -or $publishedRunbook -isnot [pscustomobject] -or
      $publishedRunbook.id -isnot [string] -or -not [string]::Equals($publishedRunbook.id, "$basePath/runbooks/$RunbookName", [StringComparison]::OrdinalIgnoreCase) -or
      $publishedRunbook.type -isnot [string] -or -not [string]::Equals($publishedRunbook.type, 'Microsoft.Automation/automationAccounts/runbooks', [StringComparison]::OrdinalIgnoreCase) -or
      $publishedRunbook.properties.state -isnot [string] -or -not [string]::Equals($publishedRunbook.properties.state, 'Published', [StringComparison]::Ordinal) -or
      $publishedRunbook.properties.runbookType -isnot [string] -or -not [string]::Equals($publishedRunbook.properties.runbookType, 'PowerShell', [StringComparison]::Ordinal)) {
    throw 'validation.publishedRunbookInvalid: expected the exact published PowerShell runbook.'
  }
  if ($ManualMaester300Trial -and
      ($publishedRunbook.properties.PSObject.Properties['runtimeEnvironment']?.Value -isnot [string] -or
       -not [string]::Equals($publishedRunbook.properties.runtimeEnvironment, 'PowerShell-76-Maester-300', [StringComparison]::OrdinalIgnoreCase))) {
    throw 'trial.runtimeBindingMismatch'
  }
  if ($publishedContent -isnot [string] -or $publishedContent.Length -gt 1048576 -or
      -not [string]::Equals($publishedContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n"), $expectedContent, [StringComparison]::Ordinal)) {
    throw 'validation.publishedContentMismatch: published source differs from the maintained runbook.'
  }
}

$startedAt = [datetimeoffset]::UtcNow
$submitAccount = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
if ($ManualMaester300Trial) {
  $submitTenant = [guid]::Empty
  if (-not [guid]::TryParse([string]$submitAccount.tenantId, [ref]$submitTenant) -or $submitTenant -ne $explicitTenant) {
    throw 'trial.subscriptionTenantMismatch'
  }
}
Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$basePath/jobs/${jobId}?api-version=$apiVersion" -Headers $armHeaders -Body $jobBody -ContentType 'application/json' | Out-Null
Write-Host "Started runbook job: $jobId"

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$status = 'New'
do {
  Start-Sleep -Seconds 15
  $job = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}?api-version=$apiVersion" -Headers $armHeaders
  if ($ManualMaester300Trial -and
      ($job -isnot [pscustomobject] -or $job.PSObject.Properties['id']?.Value -isnot [string] -or
       -not [string]::Equals($job.id, "$basePath/jobs/$jobId", [StringComparison]::OrdinalIgnoreCase))) {
    throw 'trial.jobReadbackMismatch'
  }
  $status = $job.properties.status
  Write-Host "Job status: $status"
} while ($status -in @('New', 'Activating', 'Running', 'Queued') -and (Get-Date) -lt $deadline)

if ($ManualMaester300Trial) {
  if ($status -isnot [string] -or -not [string]::Equals($status, 'Completed', [StringComparison]::Ordinal)) {
    throw 'validation.jobNotCompleted: the manual trial job did not report Completed.'
  }
  try {
    $output = Get-AutomationRawTextResponse -Uri "https://management.azure.com$basePath/jobs/${jobId}/output?api-version=$apiVersion" -Headers $armHeaders
    $jobContent = Get-AutomationRawTextResponse -Uri "https://management.azure.com$basePath/jobs/${jobId}/runbookContent?api-version=$apiVersion" -Headers $armHeaders -AllowJsonStringUnwrap
  }
  catch { throw 'validation.jobEvidenceUnavailable: cannot read output and source bound to the manual trial.' }
  $evidence = Read-AutomationJobEvidence -Output $output -JobContent $jobContent -ExpectedContent $expectedContent `
    -JobId $jobId -NotBefore $startedAt -RuntimeValidationOnly:$RuntimeValidationOnly -ExpectedAssessmentSelection Default
  if (-not $RuntimeValidationOnly -and ($evidence.Scope -cne 'MinimalEntra' -or
      $evidence.Receipt.Publication.Archive -cne 'Disabled' -or
      $evidence.Receipt.Publication.Latest -cne 'Disabled' -or
      $evidence.Receipt.Publication.WebApp -cne 'Disabled' -or
      $evidence.Receipt.Publication.Mail -cne 'Disabled')) {
    throw 'trial.unexpectedPublicationOrScope'
  }
  Write-Host "Manual Maester 3.0 trial evidence verified. Scope: $($evidence.Scope)."
}
elseif ($RequireNoMail) {
  if ($status -isnot [string] -or -not [string]::Equals($status, 'Completed', [StringComparison]::Ordinal)) {
    throw 'validation.jobNotCompleted: the assessment job did not report Completed.'
  }
  try {
    $output = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}/output?api-version=$apiVersion" -Headers $armHeaders -MaximumRedirection 0 -TimeoutSec 30
    $jobContent = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}/runbookContent?api-version=$apiVersion" -Headers $armHeaders -MaximumRedirection 0 -TimeoutSec 30
  }
  catch { throw 'validation.jobEvidenceUnavailable: cannot read output and source bound to the assessment job.' }
  $evidence = Read-AutomationJobEvidence -Output $output -JobContent $jobContent -ExpectedContent $expectedContent `
    -JobId $jobId -NotBefore $startedAt -ExpectWebApp:$ExpectWebApp `
    -ExpectExchangeImport:$ExpectExchangeImport -ExpectTeamsImport:$ExpectTeamsImport
  Write-Host "Runbook evidence verified. Scope: $($evidence.Scope)."
}
else {
  $streams = @()
  $streamsPath = "$basePath/jobs/${jobId}/streams"
  $armOrigin = [uri]'https://management.azure.com'
  $streamsUrl = [uri]::new($armOrigin, "${streamsPath}?api-version=$apiVersion")
  $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  do {
    if (-not $visited.Add($streamsUrl.AbsoluteUri)) { throw 'validation.streamContinuationInvalid' }
    $streamsPayload = Invoke-RestMethod -Method GET -Uri $streamsUrl.AbsoluteUri -Headers $armHeaders -MaximumRedirection 0
    $nextLink = $null
    if ($streamsPayload -is [array]) {
      $streams += $streamsPayload
    }
    elseif ($null -ne $streamsPayload) {
      $value = $streamsPayload.PSObject.Properties['value']
      if ($value -and $null -ne $value.Value) { $streams += $value.Value }
      $nextLink = $streamsPayload.PSObject.Properties['nextLink']?.Value
    }

    if ($null -ne $nextLink -and -not ($nextLink -is [string] -and $nextLink.Length -eq 0)) {
      $nextUri = $null
      if ($nextLink -isnot [string] -or [string]::IsNullOrWhiteSpace($nextLink) -or
          -not [uri]::TryCreate($armOrigin, $nextLink, [ref]$nextUri) -or
          -not [string]::Equals($nextUri.Scheme, $armOrigin.Scheme, [StringComparison]::Ordinal) -or
          -not [string]::Equals($nextUri.Authority, $armOrigin.Authority, [StringComparison]::OrdinalIgnoreCase) -or
          $nextUri.UserInfo -or $nextUri.Fragment -or
          -not [string]::Equals($nextUri.AbsolutePath, $streamsPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'validation.streamContinuationInvalid'
      }
      $streamsUrl = $nextUri
    }
  } while ($nextLink)

  foreach ($stream in $streams) {
    if ($stream -isnot [pscustomobject] -or $stream.PSObject.Properties['id']?.Value -isnot [string]) {
      throw 'validation.streamListIdentityInvalid'
    }
    $streamId = $stream.properties.PSObject.Properties['jobStreamId']?.Value
    if ($null -eq $streamId) { $streamId = ($stream.id -split '/')[-1] }
    if ($streamId -isnot [string] -or $streamId -cnotmatch '\A[A-Za-z0-9_.-]{1,256}\z' -or $streamId -cin '.', '..') {
      throw 'validation.streamIdInvalid'
    }
    $streamPath = "$streamsPath/$streamId"
    if (-not [string]::Equals($stream.id, $streamPath, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'validation.streamListIdentityInvalid'
    }
    $detail = Invoke-RestMethod -Method GET -Uri "https://management.azure.com${streamPath}?api-version=$apiVersion" -Headers $armHeaders -MaximumRedirection 0
    if ($detail -isnot [pscustomobject] -or $detail.PSObject.Properties['id']?.Value -isnot [string] -or
        -not [string]::Equals($detail.id, $streamPath, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'validation.streamDetailIdentityInvalid'
    }
    $detailStreamId = $detail.properties.PSObject.Properties['jobStreamId']?.Value
    if ($null -ne $detailStreamId -and ($detailStreamId -isnot [string] -or
        -not [string]::Equals($detailStreamId, $streamId, [StringComparison]::OrdinalIgnoreCase))) {
      throw 'validation.streamDetailIdentityInvalid'
    }
    Write-Host "[$($stream.properties.streamType)] $($detail.properties.summary)"
  }

  if ($status -ne 'Completed') {
    $job = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}?api-version=$apiVersion" -Headers $armHeaders
    $exception = $job.properties.exception
    if ($exception) {
      throw "Runbook job did not complete successfully. Final status: $status. Exception: $exception"
    }
    throw "Runbook job did not complete successfully. Final status: $status"
  }
}

if ($RuntimeValidationOnly -and -not $ManualMaester300Trial) {
  # Read the source bound to this job, independent of subsequent publication.
  try {
    $jobContent = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}/runbookContent?api-version=$apiVersion" -Headers $armHeaders -MaximumRedirection 0 -TimeoutSec 30
  }
  catch { throw 'validation.jobContentUnavailable: cannot verify the source bound to the runtime-only job.' }
  if ($jobContent -isnot [string] -or $jobContent.Length -gt 1048576 -or
      -not [string]::Equals($jobContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n"), $expectedContent, [StringComparison]::Ordinal)) {
    throw 'validation.jobContentMismatch: runtime-only job source differs from the reviewed runbook.'
  }
}

Write-Host 'Runbook validation completed successfully.'

$result = [pscustomobject]@{
  ValidationPassed      = $true
  JobId                 = $jobId
  FinalStatus           = $status
  SubscriptionId        = $SubscriptionId
  ResourceGroupName     = $ResourceGroupName
  AutomationAccountName = $AutomationAccountName
  RunbookName           = $RunbookName
  CompletedAt           = (Get-Date).ToString('o')
}

if ($RequireNoMail -or $ManualMaester300Trial) {
  $result | Add-Member -NotePropertyName ValidationScope -NotePropertyValue $evidence.Scope
  $result | Add-Member -NotePropertyName Evidence -NotePropertyValue $evidence
}

if ($PassThru) {
  return $result
}
