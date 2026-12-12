. (Join-Path $PSScriptRoot 'JobScheduleOwnership.ps1')

function Get-MaesterReplacementAssociationSemantics {
  param($Association)
  $properties = $Association.properties
  $copy = [ordered]@{ parameters = @{} }
  foreach ($property in $properties.PSObject.Properties) {
    if ($property.Name -ine 'jobScheduleId') { $copy[$property.Name] = $property.Value }
  }
  ConvertTo-MaesterJobSchedulePropertiesJson $copy
}

function Get-MaesterReplacementScheduleConfiguration {
  param($Schedule)
  $configuration = [ordered]@{}
  foreach ($property in $Schedule.properties.PSObject.Properties) {
    if ($property.Name -notmatch '^(lastModifiedTime|nextRun|nextRunOffsetMinutes)$') {
      $configuration[$property.Name] = $property.Value
    }
  }
  ConvertTo-MaesterCanonicalJson $configuration
}

function Get-MaesterJobScheduleReplacementMapping {
  param(
    [Parameter(Mandatory)]$Evidence,
    [Parameter(Mandatory)][string]$SourceSha256
  )

  $accountId = [string]$evidence.accountId
  $principalId = [string]$evidence.principalId
  $oldId = [string]$evidence.originalAssociation.properties.jobScheduleId
  $newId = [string]$evidence.replacementAssociation.properties.jobScheduleId
  if (-not (Test-MaesterGuid $principalId) -or $oldId -ieq $newId -or
      ($evidence.originalLookup.status -isnot [long] -and $evidence.originalLookup.status -isnot [int]) -or
      $evidence.originalLookup.status -ne 404 -or
      $evidence.originalLookup.resourceId -ine "$accountId/jobSchedules/$oldId") {
    throw 'Expected an exact HTTP 404 for the original receipt-bound association and a different replacement GUID.'
  }
  Assert-MaesterOwnershipReceiptTarget -ExpectedAccountId $accountId -ExpectedPrincipalId $principalId `
    -ExpectedJobScheduleId $oldId -Account $evidence.originalAccount -JobSchedule $evidence.originalAssociation
  Assert-MaesterOwnershipReceiptTarget -ExpectedAccountId $accountId -ExpectedPrincipalId $principalId `
    -ExpectedJobScheduleId $newId -Account $evidence.currentAccount -JobSchedule $evidence.replacementAssociation
  if ((ConvertTo-MaesterCanonicalJson $evidence.originalAccount.identity) -cne (ConvertTo-MaesterCanonicalJson $evidence.currentAccount.identity)) {
    throw 'The Automation account identity configuration differs from the captured baseline.'
  }

  Assert-MaesterCompleteInventory -Response $evidence.currentAssociationInventory -Name 'jobSchedules'
  $inventory = @($evidence.currentAssociationInventory.value)
  foreach ($association in $inventory) {
    Assert-MaesterJobScheduleIdentity -ExpectedAccountId $accountId `
      -ExpectedJobScheduleId ([string]$association.properties.jobScheduleId) -JobSchedule $association
  }
  # Either endpoint appearing in a second association is a conflict. Check the
  # entire inventory, including entries that are not a full semantic match.
  $related = @($inventory | Where-Object {
    $_.properties.schedule.name -ieq 'maester-weekly-sunday' -or
    $_.properties.runbook.name -ieq 'maester-runbook' -or
    $_.properties.jobScheduleId -ieq $oldId -or $_.properties.jobScheduleId -ieq $newId
  })
  if ($related.Count -ne 1 -or $related[0].properties.jobScheduleId -ine $newId) {
    throw 'Expected exactly one replacement association and no other association using either endpoint.'
  }

  $originalSemantics = Get-MaesterReplacementAssociationSemantics $evidence.originalAssociation
  if ((Get-MaesterReplacementAssociationSemantics $evidence.replacementAssociation) -cne $originalSemantics -or
      (Get-MaesterReplacementAssociationSemantics $related[0]) -cne $originalSemantics) {
    throw 'The replacement exact read or inventory differs in linkage, worker, parameters, or other association properties.'
  }

  foreach ($snapshot in @(
      @{ Account = $evidence.originalAccount; Schedule = $evidence.originalSchedule; Runbook = $evidence.originalRunbook; Association = $evidence.originalAssociation; Id = $oldId },
      @{ Account = $evidence.currentAccount; Schedule = $evidence.currentSchedule; Runbook = $evidence.currentRunbook; Association = $evidence.replacementAssociation; Id = $newId }
    )) {
    Assert-MaesterExistingAutomationResources -ExpectedAccountId $accountId -Account $snapshot.Account `
      -JobSchedules @($snapshot.Association) -Schedules @($snapshot.Schedule) -Runbooks @($snapshot.Runbook) `
      -Ownership @{ OwnedJobScheduleId = $snapshot.Id; JobScheduleId = $snapshot.Id } -RequireExisting | Out-Null
  }
  if ((Get-MaesterReplacementScheduleConfiguration $evidence.originalSchedule) -cne (Get-MaesterReplacementScheduleConfiguration $evidence.currentSchedule)) {
    throw 'The schedule configuration or enabled state differs from the captured baseline.'
  }
  $runtime = [string]$evidence.originalRunbook.properties.runtimeEnvironment
  if (-not $runtime -or $evidence.currentRunbook.properties.runtimeEnvironment -cne $runtime -or
      $sourceSha256 -cne $evidence.originalPublishedSha256 -or
      $sourceSha256 -cne $evidence.currentPublishedSha256) {
    throw 'The captured rollback artifact and restored published source/runtime do not match.'
  }

  return [ordered]@{
    disposition = 'OperatorReviewRequired'
    accountId = $accountId
    principalId = $principalId
    runbookId = $evidence.currentRunbook.id
    scheduleId = $evidence.currentSchedule.id
    originalAssociationId = $oldId
    replacementAssociationId = $newId
    rollbackSourceSha256 = $sourceSha256
    rollbackRuntime = $runtime
  }
}
