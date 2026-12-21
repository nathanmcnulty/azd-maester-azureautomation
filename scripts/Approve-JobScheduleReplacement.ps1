#Requires -Version 7.5
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
  [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9-]{0,78}[a-zA-Z0-9]\z')][string]$EnvironmentName,
  [Parameter(Mandatory)][guid]$SubscriptionId,
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9_.()-]{1,90}\z')][string]$ResourceGroupName,
  [Parameter(Mandatory)][string]$EvidencePath,
  [Parameter(Mandatory)][string]$RollbackSourcePath,
  [Parameter(Mandatory)][string]$JournalPath,
  [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}\z')][string]$ApprovedJournalSha256,
  [Parameter(Mandatory)][string]$OriginalReceiptArchivePath,
  [switch]$ApproveExternalAssociationIdReplacement
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
. (Join-Path $PSScriptRoot 'JobScheduleReplacementEvidence.ps1')

function Get-BytesSha256 {
  param([byte[]]$Bytes)
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

if (-not $ApproveExternalAssociationIdReplacement) {
  throw 'Explicitly approve the association ID change after reviewing all external references to the old GUID.'
}
if ($SubscriptionId -eq [guid]::Empty -or $TenantId -eq [guid]::Empty -or $ResourceGroupName.EndsWith('.')) {
  throw 'The exact subscription, tenant and resource group are required.'
}

$journalBytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $JournalPath).ProviderPath)
if ((Get-BytesSha256 $journalBytes) -ine $ApprovedJournalSha256) { throw 'The approval does not match the reviewed journal SHA-256.' }
$journal = [Text.Encoding]::UTF8.GetString($journalBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json -DateKind String
$evidenceBytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $EvidencePath).ProviderPath)
if ((Get-BytesSha256 $evidenceBytes) -cne $journal.evidenceSha256) { throw 'The evidence does not match the approved journal.' }
$evidence = [Text.Encoding]::UTF8.GetString($evidenceBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json -DateKind String
$sourceSha256 = (Get-FileHash -LiteralPath $RollbackSourcePath -Algorithm SHA256).Hash.ToLowerInvariant()
$mapping = Get-MaesterJobScheduleReplacementMapping -Evidence $evidence -SourceSha256 $sourceSha256
foreach ($key in $mapping.Keys) {
  if ($journal.$key -cne $mapping[$key]) { throw "The approved journal differs from the verified evidence at '$key'." }
}

$accountName = "aa-$($EnvironmentName.ToLowerInvariant())"
$accountId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$accountName"
$oldId = $mapping.originalAssociationId
$newId = $mapping.replacementAssociationId
if ($mapping.accountId -ine $accountId -or
    $oldId -notmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -or
    $newId -notmatch '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -or
    [guid]$oldId -eq [guid]::Empty -or [guid]$newId -eq [guid]::Empty -or
    $evidence.originalAccount.identity.tenantId -ine [string]$TenantId) {
  throw 'The approved journal does not identify the exact selected Automation account and tenant.'
}

$ownedKey = 'AUTOMATION_OWNED_JOB_SCHEDULE_ID'
$derivedKey = 'AUTOMATION_JOB_SCHEDULE_ID'
function Assert-LocalAzdState {
  # azd may take remote-state settings from either azure.yaml or its effective
  # user configuration. Inspect both without loading an azd environment.
  $manifestPath = Join-Path (Get-Location).ProviderPath 'azure.yaml'
  $keys = @(foreach ($line in [IO.File]::ReadAllLines($manifestPath, [Text.UTF8Encoding]::new($false, $true))) {
    if ($line -match '[\x00-\x1f\x7f-\x9f\u2028\u2029\uFEFF]') {
      throw 'Cannot prove local-only state from azure.yaml with unsupported whitespace or control characters.'
    }
    if ($line -match '^ *(#|$)' -or $line.StartsWith(' ')) { continue }
    if ($line -cnotmatch '^(?<key>[A-Za-z][A-Za-z0-9_-]*):(?= |$)') {
      throw 'Cannot prove local-only state from azure.yaml. Expected a plain top-level mapping in the azd project root.'
    }
    $Matches.key
  })
  if ($keys -notcontains 'name') { throw 'Run from the azd project root with a plain azure.yaml mapping.' }
  if ($keys -contains 'state') { throw 'Project state configuration in azure.yaml prevents verifying local-only azd state.' }

  $configJson = & azd config show
  if ($LASTEXITCODE -ne 0 -or -not $configJson) { throw 'Could not verify effective azd user configuration.' }
  $config = $configJson | ConvertFrom-Json -AsHashtable -NoEnumerate
  if ($config -isnot [System.Collections.IDictionary]) { throw 'Could not verify effective azd user configuration.' }
  if ($config.Contains('state.remote') -or ($config.Contains('state') -and
      ($config['state'] -isnot [System.Collections.IDictionary] -or $config['state'].Contains('remote')))) {
    throw 'Remote state in the effective azd user configuration prevents local receipt reconciliation.'
  }
}

function Get-LocalSelectedReceipt {
  Assert-LocalAzdState
  Get-MaesterDeploymentValues @target
}

function Get-ReceiptAssociationId {
  param([System.Collections.IDictionary]$Values)

  $ownedId = $Values[$ownedKey]
  if ($ownedId -ine $Values[$derivedKey] -or $ownedId -notin @($oldId, $newId)) {
    throw 'The azd association GUID pair is mixed or unrecognized. Stop for explicit receipt recovery.'
  }
  if ($ownedId -ieq $oldId) { return $oldId }
  return $newId
}

function Assert-SelectedReceipt {
  param([System.Collections.IDictionary]$Values, [string]$AssociationId)

  $expected = @{
    AZURE_TENANT_ID = [string]$TenantId; AZURE_RESOURCE_GROUP = $ResourceGroupName
    automationAccountName = $accountName; automationPrincipalId = $mapping.principalId
    AUTOMATION_OWNED_ACCOUNT_ID = $accountId; AUTOMATION_OWNED_PRINCIPAL_ID = $mapping.principalId
    $ownedKey = $AssociationId; $derivedKey = $AssociationId
  }
  foreach ($key in $expected.Keys) {
    if ($Values[$key] -ine $expected[$key]) { throw "The selected azd environment does not match '$key'." }
  }
  foreach ($key in @('AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID', 'AZURE_RESOURCE_GROUP')) {
    $ambient = [Environment]::GetEnvironmentVariable($key)
    if ($ambient -and $ambient -ine $Values[$key]) { throw "The process target differs from the selected azd environment at '$key'." }
  }
  foreach ($key in @('AUTOMATION_ADOPT_ACCOUNT_ID', 'AUTOMATION_ADOPT_PRINCIPAL_ID', 'AUTOMATION_ADOPT_JOB_SCHEDULE_ID')) {
    if ($Values[$key] -or [Environment]::GetEnvironmentVariable($key)) {
      throw 'Replacement approval requires a complete ownership receipt and no ownership adoption overrides.'
    }
  }

  $explicitTag = Resolve-MaesterUpgradeControlValue -EnvironmentValues $Values -Name 'AUTOMATION_ADOPT_SOLUTION_TAG'
  if ($explicitTag -and ($Values['AUTOMATION_ADOPT_SOLUTION_TAG'] -cne $explicitTag -or
      $Values['AUTOMATION_UPGRADE_PRESERVE_ACCESS'] -ine 'true')) {
    throw 'Custom solution tag and preservation mode must both be explicit in the selected azd environment.'
  }
  return Resolve-MaesterPreservationSolutionTag -EnvironmentValues $Values @target
}

$target = @{ EnvironmentName = $EnvironmentName; SubscriptionId = [string]$SubscriptionId; ResourceGroupName = $ResourceGroupName }
$initialValues = Get-LocalSelectedReceipt
$initialId = Get-ReceiptAssociationId $initialValues
$solutionTag = Assert-SelectedReceipt $initialValues $initialId
$solutionTagComparer = if ($initialValues['AUTOMATION_ADOPT_SOLUTION_TAG']) { [StringComparer]::Ordinal } else { [StringComparer]::OrdinalIgnoreCase }
foreach ($capturedAccount in @($evidence.originalAccount, $evidence.currentAccount)) {
  if (-not $solutionTagComparer.Equals([string]$capturedAccount.tags.solution, $solutionTag)) {
    throw 'The reviewed account does not match the selected deployment solution tag.'
  }
}
# Deterministic bytes let the same approved operation authenticate an existing
# archive in either receipt state, including after an interrupted write.
$archive = [ordered]@{
  environmentName = $EnvironmentName; tenantId = [string]$TenantId; subscriptionId = [string]$SubscriptionId
  resourceGroupName = $ResourceGroupName; approvedJournalSha256 = $ApprovedJournalSha256.ToLowerInvariant()
  projectPath = (Get-Location).ProviderPath; solutionTag = $solutionTag
  originalReceipt = [ordered]@{
    AUTOMATION_OWNED_ACCOUNT_ID = $mapping.accountId
    AUTOMATION_OWNED_PRINCIPAL_ID = $mapping.principalId
    AUTOMATION_OWNED_JOB_SCHEDULE_ID = $oldId
    AUTOMATION_JOB_SCHEDULE_ID = $oldId
  }
  approvedReplacementAssociationId = $newId
}
$bytes = [Text.Encoding]::UTF8.GetBytes(($archive | ConvertTo-Json -Compress) + "`n")
$archiveSha256 = Get-BytesSha256 $bytes
$archivePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OriginalReceiptArchivePath)
function Assert-ReceiptArchive {
  if (-not [IO.File]::Exists($archivePath) -or
      (Get-BytesSha256 ([IO.File]::ReadAllBytes($archivePath))) -cne $archiveSha256) {
    throw 'The original receipt archive is missing or differs from the exact approved operation. Stop for explicit receipt recovery.'
  }
}

$hasArchive = Test-Path -LiteralPath $archivePath
if ($hasArchive -or $initialId -ieq $newId) { Assert-ReceiptArchive }
$operation = if ($initialId -ieq $newId) { "Verify already-persisted local receipt GUID $newId" }
else { "Replace local receipt GUID $oldId with $newId" }
if (-not $PSCmdlet.ShouldProcess("$EnvironmentName / $accountId", $operation)) { return }

$tokenJson = & az account get-access-token --subscription $SubscriptionId --resource https://management.azure.com/ --output json
if ($LASTEXITCODE -ne 0) { throw 'Could not obtain an ARM read token for the selected subscription.' }
$token = $tokenJson | ConvertFrom-Json
if (-not $token.accessToken -or $token.subscription -ine [string]$SubscriptionId -or $token.tenant -ine [string]$TenantId) {
  throw 'The ARM token response does not match the approved subscription and tenant.'
}
# Two independent passes detect observed drift. Operators must exclude
# concurrent Azure and azd writers during reconciliation.
$headers = @{ Authorization = "Bearer $($token.accessToken)"; 'Cache-Control' = 'no-cache' }

function Read-Arm {
  param([string]$Id, [string]$ApiVersion = '2023-11-01', [int]$ExpectedStatus = 200)
  $response = Invoke-WebRequest -Method GET -Uri "https://management.azure.com${Id}?api-version=$ApiVersion" `
    -Headers $headers -MaximumRedirection 0 -TimeoutSec 30 -SkipHttpErrorCheck
  if ($response.StatusCode -ne $ExpectedStatus) {
    throw "Expected HTTP $ExpectedStatus for '$Id'. Received HTTP $($response.StatusCode)."
  }
  return $response
}

function Get-FreshReplacementSnapshot {
  $account = (Read-Arm $accountId).Content | ConvertFrom-Json -DateKind String
  if ($account.name -ine $accountName -or $account.type -ine 'Microsoft.Automation/automationAccounts' -or
      $account.identity.tenantId -ine [string]$TenantId -or
      $account.identity.type -notmatch '(^|,\s*)SystemAssigned($|\s*,)' -or
      $account.tags.workload -ine 'maester' -or -not $solutionTagComparer.Equals([string]$account.tags.solution, $solutionTag) -or
      $account.tags.environment -ine $EnvironmentName -or $account.tags.managedBy -ine 'azd') {
    throw 'The exact Automation account does not match the selected target, tags, and managed identity.'
  }
  $replacement = (Read-Arm "$accountId/jobSchedules/$newId").Content | ConvertFrom-Json -DateKind String
  $inventory = (Read-Arm "$accountId/jobSchedules").Content | ConvertFrom-Json -DateKind String
  $schedule = (Read-Arm $mapping.scheduleId).Content | ConvertFrom-Json -DateKind String
  $runbook = (Read-Arm $mapping.runbookId '2024-10-23').Content | ConvertFrom-Json -DateKind String
  $content = Read-Arm "$($mapping.runbookId)/content" '2024-10-23'
  $oldResourceId = "$accountId/jobSchedules/$oldId"
  $oldLookup = Read-Arm $oldResourceId -ExpectedStatus 404

  $freshEvidence = @{
    accountId = $accountId; principalId = $mapping.principalId
    originalAccount = $evidence.originalAccount; currentAccount = $account
    originalAssociation = $evidence.originalAssociation; replacementAssociation = $replacement
    originalLookup = @{ resourceId = $oldResourceId; status = [int]$oldLookup.StatusCode }
    currentAssociationInventory = $inventory
    originalSchedule = $evidence.originalSchedule; currentSchedule = $schedule
    originalRunbook = $evidence.originalRunbook; currentRunbook = $runbook
    originalPublishedSha256 = $evidence.originalPublishedSha256
    currentPublishedSha256 = Get-BytesSha256 $content.RawContentStream.ToArray()
  }
  Get-MaesterJobScheduleReplacementMapping -Evidence $freshEvidence -SourceSha256 $sourceSha256 | Out-Null
  foreach ($association in @($evidence.originalAssociation, $replacement) + @($inventory.value | Where-Object {
    $_.properties.jobScheduleId -ieq $newId
  })) {
    $properties = $association.properties
    if (-not $properties.PSObject.Properties['runOn'] -or ($null -ne $properties.runOn -and $properties.runOn -isnot [string]) -or
        -not $properties.PSObject.Properties['parameters']) {
      throw 'Expected explicit worker and parameter properties in the captured and fresh association records.'
    }
  }
  $ids = @($inventory.value | ForEach-Object {
    if ($_.properties.runbook.name -isnot [string] -or -not $_.properties.runbook.name -or
        $_.properties.schedule.name -isnot [string] -or -not $_.properties.schedule.name) {
      throw 'The fresh association inventory contains an unreadable endpoint.'
    }
    [string]$_.properties.jobScheduleId
  })
  if (@($ids | Sort-Object -Unique).Count -ne $ids.Count) { throw 'The fresh association inventory contains duplicate GUIDs.' }

  ConvertTo-MaesterCanonicalJson @{
    account = $account; runbook = $runbook; replacement = $replacement
    scheduleConfiguration = Get-MaesterReplacementScheduleConfiguration $schedule
    inventory = @($inventory.value | Sort-Object id)
    publishedSha256 = $freshEvidence.currentPublishedSha256
  }
}

$first = Get-FreshReplacementSnapshot
$second = Get-FreshReplacementSnapshot
if ($first -cne $second) { throw 'The fresh ARM reads differ. Stop and review the current provider state.' }
$verifiedValues = Get-LocalSelectedReceipt
if ((Get-ReceiptAssociationId $verifiedValues) -ine $initialId -or
    (Assert-SelectedReceipt $verifiedValues $initialId) -cne $solutionTag) {
  throw 'The selected deployment receipt or solution tag changed during verification.'
}

if ($hasArchive) {
  Assert-ReceiptArchive
} else {
  $stream = [IO.File]::Open($archivePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try { $stream.Write($bytes); $stream.Flush($true) }
  finally { $stream.Dispose() }
}
if ($initialId -ieq $oldId) {
  Assert-LocalAzdState
  & azd env set -e $EnvironmentName "$ownedKey=$newId" "$derivedKey=$newId" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'The azd receipt write did not complete. Retry the same approved operation with the same archive.' }
  $persistedValues = Get-LocalSelectedReceipt
  if ((Get-ReceiptAssociationId $persistedValues) -ine $newId -or
      (Assert-SelectedReceipt $persistedValues $newId) -cne $solutionTag) {
    throw 'The selected deployment receipt or solution tag changed during persistence.'
  }
  Assert-ReceiptArchive
}
[pscustomobject]$archive
