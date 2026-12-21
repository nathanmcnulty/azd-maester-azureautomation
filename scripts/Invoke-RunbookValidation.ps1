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

  [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
  [string[]]$TestId,

  [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
  [string[]]$Tag,

  [ValidateSet('Default', 'Full')]
  [string]$AssessmentSelection = 'Default',

  [switch]$ExpectStorage,

  [switch]$VerifyStorageReadback,

  [string]$StorageAccountName = '',

  [string]$ExportContainer = 'archive',

  [string]$DashboardContainer = 'latest',

  [switch]$ExpectWebApp,

  [switch]$ExpectExchangeImport,

  [switch]$ExpectTeamsImport,

  [switch]$ExpectAzure,

  [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-SetupHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Maester.AutomationEvidence.psm1') -Force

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

if (-not $TenantId -and $env:AZURE_TENANT_ID) { $TenantId = $env:AZURE_TENANT_ID }
if ([string]::IsNullOrWhiteSpace($TenantId)) {
  throw 'TenantId is required. Pass -TenantId or set AZURE_TENANT_ID to the expected tenant.'
}

$azAccount = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
$TenantId = $azAccount.tenantId
$armToken = Get-AzCliAccessToken -SubscriptionId $SubscriptionId -TenantId $TenantId -Resource 'https://management.azure.com/'
if ([string]::IsNullOrWhiteSpace($armToken)) { throw 'ARM token acquisition failed for the validated target.' }
$armHeaders = @{ Authorization = "Bearer $armToken" }

$apiVersion = '2023-11-01'
$jobId = [guid]::NewGuid().ToString()
$basePath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName"

# Verify exact published runbook state and normalized bytes before starting any job.
$expectedContent = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MaesterAutomationRunbook.ps1') -Raw
$runbookPath = "$basePath/runbooks/$([uri]::EscapeDataString($RunbookName))"
try {
  $publishedRunbook = Invoke-RestMethod -Method GET -Uri "https://management.azure.com${runbookPath}?api-version=2024-10-23" -Headers $armHeaders -MaximumRedirection 0 -TimeoutSec 30
  $publishedContent = Get-AutomationRawTextResponse -Uri "https://management.azure.com${runbookPath}/content?api-version=2024-10-23" -Headers $armHeaders -AllowJsonStringUnwrap
}
catch {
  throw 'validation.publishedContentUnavailable: cannot verify the exact published runbook before starting a job.'
}
if ([string]$publishedRunbook.id -ine "$basePath/runbooks/$RunbookName" -or
    [string]$publishedRunbook.type -ine 'Microsoft.Automation/automationAccounts/runbooks' -or
    [string]$publishedRunbook.properties.state -cne 'Published' -or
    [string]$publishedRunbook.properties.runbookType -cne 'PowerShell') {
  throw 'validation.publishedRunbookInvalid: expected the exact published PowerShell runbook before starting a job.'
}
if ($publishedContent -isnot [string] -or [string]::IsNullOrWhiteSpace($publishedContent) -or
    (Get-AutomationEvidenceSource -Content $publishedContent) -cne (Get-AutomationEvidenceSource -Content $expectedContent)) {
  throw 'validation.publishedContentMismatch: publish and verify the reviewed workflow before starting a validation job; runtime-only flags cannot constrain a different payload.'
}

$jobParameters = @{}
if ($RuntimeValidationOnly) {
  $jobParameters.RuntimeValidationOnly = 'true'
}
else {
  $jobParameters.ValidationJobId = ($jobId | ConvertTo-Json -Compress)
  if ($AssessmentSelection -eq 'Full') {
    $jobParameters.AssessmentSelection = ($AssessmentSelection | ConvertTo-Json -Compress)
  }
  if ($TestId -and $TestId.Count -gt 0) {
    $jobParameters.TestId = ($TestId | ConvertTo-Json -Compress)
  }
  if ($Tag -and $Tag.Count -gt 0) {
    $jobParameters.Tag = ($Tag | ConvertTo-Json -Compress)
  }
}

$jobBody = @{
  properties = @{
    runbook = @{
      name = $RunbookName
    }
    parameters = $jobParameters
  }
} | ConvertTo-Json -Depth 10 -Compress

$startedAt = [datetimeoffset]::UtcNow
$null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$basePath/jobs/${jobId}?api-version=$apiVersion" -Headers $armHeaders -Body $jobBody -ContentType 'application/json' | Out-Null
Write-Host "Started runbook job: $jobId"

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$status = 'New'
do {
  Start-Sleep -Seconds 15
  $job = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}?api-version=$apiVersion" -Headers $armHeaders
  $status = $job.properties.status
  Write-Host "Job status: $status"
} while ($status -in @('New', 'Activating', 'Running', 'Queued') -and (Get-Date) -lt $deadline)

$streams = @()
$streamsUrl = "https://management.azure.com$basePath/jobs/${jobId}/streams?api-version=$apiVersion"
do {
  $streamsPayload = Invoke-RestMethod -Method GET -Uri $streamsUrl -Headers $armHeaders
  $hasValueProperty = $false
  $hasNextLinkProperty = $false
  if ($streamsPayload -and $streamsPayload.PSObject) {
    $hasValueProperty = $streamsPayload.PSObject.Properties.Match('value').Count -gt 0
    $hasNextLinkProperty = $streamsPayload.PSObject.Properties.Match('nextLink').Count -gt 0
  }

  if ($streamsPayload -is [System.Array]) {
    $streams += $streamsPayload
    $nextLink = $null
  }
  elseif ($hasValueProperty -and $streamsPayload.value) {
    $streams += $streamsPayload.value
    $nextLink = if ($hasNextLinkProperty) { $streamsPayload.nextLink } else { $null }
  }
  else {
    $nextLink = $null
  }
  if ($nextLink) {
    $streamsUrl = if ($nextLink -like 'https://*') {
      $nextLink
    }
    else {
      "https://management.azure.com$nextLink"
    }
  }
} while ($nextLink)

foreach ($stream in $streams) {
  $streamType = $stream.properties.streamType
  $streamId = if ($stream.properties.jobStreamId) { $stream.properties.jobStreamId } else { ($stream.id -split '/')[-1] }
  $detail = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}/streams/${streamId}?api-version=$apiVersion" -Headers $armHeaders
  Write-Host "[$streamType] $($detail.properties.summary)"
}

if ($status -ne 'Completed') {
  $job = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$basePath/jobs/${jobId}?api-version=$apiVersion" -Headers $armHeaders
  $exception = $job.properties.exception
  if ($exception) {
    throw "Runbook job did not complete successfully. Final status: $status. Exception: $exception"
  }
  throw "Runbook job did not complete successfully. Final status: $status"
}

try {
  $jobRunbookContent = Get-AutomationRawTextResponse -Uri "https://management.azure.com$basePath/jobs/${jobId}/runbookContent?api-version=$apiVersion" -Headers $armHeaders -AllowJsonStringUnwrap
}
catch {
  throw 'validation.jobContentUnavailable: cannot verify the exact job-specific runbook content executed by Azure Automation.'
}
if ([string]::IsNullOrWhiteSpace($jobRunbookContent)) {
  throw 'validation.jobContentUnavailable: job-specific runbook content was empty.'
}

try {
  $jobOutput = Get-AutomationRawTextResponse -Uri "https://management.azure.com$basePath/jobs/${jobId}/output?api-version=$apiVersion" -Headers $armHeaders
}
catch {
  throw "validation.jobOutputUnavailable: cannot read raw job output: $($_.Exception.Message)"
}
$evidence = Read-AutomationJobEvidence `
  -Output $jobOutput `
  -JobContent $jobRunbookContent `
  -ExpectedContent $expectedContent `
  -JobId $jobId `
  -NotBefore $startedAt `
  -RuntimeValidationOnly:$RuntimeValidationOnly `
  -ExpectStorage:$ExpectStorage `
  -ExpectWebApp:$ExpectWebApp `
  -ExpectExchangeImport:$ExpectExchangeImport `
  -ExpectTeamsImport:$ExpectTeamsImport `
  -ExpectAzure:$ExpectAzure `
  -ExpectedTestIds $TestId -ExpectedTags $Tag -ExpectedAssessmentSelection $AssessmentSelection

$storageReadback = $null
if ($VerifyStorageReadback) {
  if ($RuntimeValidationOnly) {
    throw 'validation.storageReadbackRequiresAssessment: -VerifyStorageReadback cannot be used with -RuntimeValidationOnly.'
  }
  if ([string]::IsNullOrWhiteSpace($StorageAccountName)) {
    throw 'validation.storageReadbackRequiresAccount: -StorageAccountName is required when -VerifyStorageReadback is specified.'
  }
  $storageTokenArgs = @('account', 'get-access-token', '--resource', 'https://storage.azure.com/', '--query', 'accessToken', '-o', 'tsv')
  if (-not [string]::IsNullOrWhiteSpace($TenantId)) { $storageTokenArgs += @('--tenant', $TenantId) }
  $storageAccessToken = (& az @storageTokenArgs).Trim()
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($storageAccessToken)) {
    throw 'validation.storageTokenUnavailable: Could not acquire an authenticated Azure Storage access token for blob readback.'
  }
  $storageReadback = Test-AutomationStorageReadback `
    -StorageAccountName $StorageAccountName `
    -ArchiveBlobName $evidence.Receipt.Publication.ArchiveBlobName `
    -ExpectedReportSha256 $evidence.Receipt.Assessment.ReportSha256 `
    -ExportContainer $ExportContainer `
    -DashboardContainer $DashboardContainer `
    -StorageToken $storageAccessToken
  Write-Host "Authenticated private storage readback verified for latest.html and $($storageReadback.ArchiveBlobName)."
}

Write-Host 'Runbook validation completed successfully with verified job-bound evidence.'

$result = [pscustomobject]@{
  ValidationPassed      = $true
  JobId                 = $jobId
  FinalStatus           = $status
  SubscriptionId        = $SubscriptionId
  ResourceGroupName     = $ResourceGroupName
  AutomationAccountName = $AutomationAccountName
  RunbookName           = $RunbookName
  Evidence              = $evidence
  StorageReadback       = $storageReadback
  CompletedAt           = (Get-Date).ToString('o')
}

if ($PassThru) {
  return $result
}
