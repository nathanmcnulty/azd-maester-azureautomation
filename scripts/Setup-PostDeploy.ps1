#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$EnvironmentName,

  [Parameter(Mandatory = $false)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupObjectId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupDisplayName,

  [Parameter(Mandatory = $false)]
  [ValidateSet('Minimal', 'Extended')]
  [string]$PermissionProfile = 'Extended',

  [Parameter(Mandatory = $false)]
  [switch]$IncludeExchange,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeTeams,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeAzure,

  [Parameter(Mandatory = $false)]
  [string[]]$AzureScopes,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeMailSend,

  [Parameter(Mandatory = $false)]
  [switch]$PlanOnly,

  [Parameter(Mandatory = $false)]
  [string]$ApprovedGraphPlanHash
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $projectRoot

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-SetupHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-Helpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Maester-GraphConsent.psm1') -Force


# ──────────────────────────────────────────────
# Resolve parameters from environment
# ──────────────────────────────────────────────

if (-not $SubscriptionId) {
  $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID
}
if (-not $SubscriptionId) {
  throw 'SubscriptionId is required. Pass -SubscriptionId or set AZURE_SUBSCRIPTION_ID.'
}

if (-not $TenantId -and $env:AZURE_TENANT_ID) {
  $TenantId = $env:AZURE_TENANT_ID
}

if ([string]::IsNullOrWhiteSpace($TenantId)) {
  throw 'TenantId is required. Pass -TenantId or set AZURE_TENANT_ID to the expected tenant.'
}

$azAccount = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
$TenantId = $azAccount.tenantId
$armToken = Get-AzCliAccessToken -SubscriptionId $SubscriptionId -TenantId $TenantId -Resource 'https://management.azure.com/'
if ([string]::IsNullOrWhiteSpace($armToken)) { throw 'ARM token acquisition failed for the validated target.' }
$armHeaders = @{ Authorization = "Bearer $armToken" }
if (-not $EnvironmentName) {
  $EnvironmentName = if ($env:AZURE_ENV_NAME) { $env:AZURE_ENV_NAME } else { 'dev' }
}
if (-not $PSBoundParameters.ContainsKey('PermissionProfile') -and $env:PERMISSION_PROFILE) {
  $envPermissionProfile = $env:PERMISSION_PROFILE.Trim()
  if ($envPermissionProfile -notin @('Minimal', 'Extended')) {
    throw "PERMISSION_PROFILE must be 'Minimal' or 'Extended'. Current value: '$envPermissionProfile'."
  }
  $PermissionProfile = $envPermissionProfile
}
if (-not $SecurityGroupObjectId) {
  if ($env:SECURITY_GROUP_OBJECT_ID) {
    $SecurityGroupObjectId = $env:SECURITY_GROUP_OBJECT_ID
  }
  elseif ($env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
    $SecurityGroupObjectId = $env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID
  }
}
if (-not $SecurityGroupDisplayName -and $env:SECURITY_GROUP_DISPLAY_NAME) {
  $SecurityGroupDisplayName = $env:SECURITY_GROUP_DISPLAY_NAME
}

if (-not $PSBoundParameters.ContainsKey('IncludeExchange')) {
  $IncludeExchange = ConvertTo-BoolOrDefault -Value $env:INCLUDE_EXCHANGE -Default $false
}
if (-not $PSBoundParameters.ContainsKey('IncludeTeams')) {
  $IncludeTeams = ConvertTo-BoolOrDefault -Value $env:INCLUDE_TEAMS -Default $false
}
if (-not $PSBoundParameters.ContainsKey('IncludeAzure')) {
  $IncludeAzure = ConvertTo-BoolOrDefault -Value $env:INCLUDE_AZURE -Default $false
}
if (-not $PSBoundParameters.ContainsKey('IncludeMailSend')) {
  $IncludeMailSend = ConvertTo-BoolOrDefault -Value $env:INCLUDE_MAIL_SEND -Default $false
}
if (-not $PSBoundParameters.ContainsKey('ApprovedGraphPlanHash') -and $env:MAESTER_APPROVED_GRAPH_PLAN_HASH) {
  $ApprovedGraphPlanHash = $env:MAESTER_APPROVED_GRAPH_PLAN_HASH.Trim()
}

if (-not $PSBoundParameters.ContainsKey('AzureScopes')) {
  if ($env:AZURE_RBAC_SCOPES) {
    $rawScopes = $env:AZURE_RBAC_SCOPES.Trim()
    if ($rawScopes.StartsWith('[')) {
      try {
        $parsed = $rawScopes | ConvertFrom-Json
        if ($parsed -is [string]) {
          $AzureScopes = @($parsed)
        }
        elseif ($parsed) {
          $AzureScopes = @($parsed)
        }
      }
      catch {
        Write-Warning "AZURE_RBAC_SCOPES looked like JSON but could not be parsed. Falling back to ';' splitting. Value: $rawScopes"
        $AzureScopes = @($rawScopes -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      }
    }
    else {
      $AzureScopes = @($rawScopes -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
  }
}

if ($IncludeAzure -and (-not $AzureScopes -or $AzureScopes.Count -eq 0)) {
  $AzureScopes = @("/subscriptions/$SubscriptionId")
}

$securityGroupSource = 'parameter'
if (-not $PSBoundParameters.ContainsKey('SecurityGroupObjectId') -and -not $PSBoundParameters.ContainsKey('SecurityGroupDisplayName')) {
  if ($env:SECURITY_GROUP_OBJECT_ID -or $env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
    $securityGroupSource = 'environment'
  }
}

$resolvedResourceGroupName = if ($ResourceGroupName) { $ResourceGroupName } elseif ($env:AZURE_RESOURCE_GROUP) { $env:AZURE_RESOURCE_GROUP } else { "rg-$EnvironmentName" }

. (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
. (Join-Path $PSScriptRoot 'JobScheduleOwnership.ps1')
$deploymentValues = Get-MaesterDeploymentValues -EnvironmentName $EnvironmentName -SubscriptionId $SubscriptionId -ResourceGroupName $resolvedResourceGroupName
$targets = Resolve-MaesterDeploymentTargets -EnvironmentValues $deploymentValues -SubscriptionId $SubscriptionId -ResourceGroupName $resolvedResourceGroupName -EnvironmentName $EnvironmentName -SolutionName 'automation-account' -GetResource {
  param($path)
  Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders
}
$storageAccount = $targets.StorageAccount
$webApp = $targets.WebApp
$automationAccount = Resolve-MaesterMainDeploymentTarget -EnvironmentValues $deploymentValues `
  -NameOutput 'automationAccountName' -PrincipalOutput 'automationPrincipalId' `
  -ProviderType 'Microsoft.Automation/automationAccounts' -ApiVersion '2023-11-01' `
  -SubscriptionId $SubscriptionId -ResourceGroupName $resolvedResourceGroupName `
  -EnvironmentName $EnvironmentName -SolutionName 'automation-account' -GetResource {
    param($path)
    Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders
  }
$automationAccountName = [string]$automationAccount.name
$expectedAutomationAccountId = [string]$automationAccount.id
$principalId = [string]$automationAccount.identity.principalId

# Strict, local upgrade controls are separate from the shared setup wizard.
if ($null -ne $env:AUTOMATION_UPGRADE_PRESERVE_ACCESS -and
    $deploymentValues.ContainsKey('AUTOMATION_UPGRADE_PRESERVE_ACCESS') -and
    $env:AUTOMATION_UPGRADE_PRESERVE_ACCESS -ine [string]$deploymentValues['AUTOMATION_UPGRADE_PRESERVE_ACCESS']) {
  throw 'The process AUTOMATION_UPGRADE_PRESERVE_ACCESS differs from the selected azd environment.'
}
$preserveAccessValue = if ($deploymentValues.ContainsKey('AUTOMATION_UPGRADE_PRESERVE_ACCESS')) {
  [string]$deploymentValues['AUTOMATION_UPGRADE_PRESERVE_ACCESS']
} elseif ($null -ne $env:AUTOMATION_UPGRADE_PRESERVE_ACCESS) {
  $env:AUTOMATION_UPGRADE_PRESERVE_ACCESS
} else { 'false' }
if ($preserveAccessValue -notin @('true', 'false')) {
  throw 'AUTOMATION_UPGRADE_PRESERVE_ACCESS must be true or false.'
}
$preserveExistingAccess = $preserveAccessValue -eq 'true'
if ($null -ne $env:AUTOMATION_EXISTING_RESOURCES -and
    $deploymentValues.ContainsKey('AUTOMATION_EXISTING_RESOURCES') -and
    $env:AUTOMATION_EXISTING_RESOURCES -ine [string]$deploymentValues['AUTOMATION_EXISTING_RESOURCES']) {
  throw 'The process AUTOMATION_EXISTING_RESOURCES differs from the selected azd environment.'
}
$existingResourcesValue = if ($deploymentValues.ContainsKey('AUTOMATION_EXISTING_RESOURCES')) {
  [string]$deploymentValues['AUTOMATION_EXISTING_RESOURCES']
} elseif ($null -ne $env:AUTOMATION_EXISTING_RESOURCES) {
  $env:AUTOMATION_EXISTING_RESOURCES
} else { $null }
if ($null -ne $existingResourcesValue -and $existingResourcesValue -notin @('true', 'false')) {
  throw 'AUTOMATION_EXISTING_RESOURCES must be true or false.'
}

$jobScheduleId = [string]$deploymentValues['AUTOMATION_JOB_SCHEDULE_ID']
if (-not (Test-MaesterGuid -Value $jobScheduleId)) {
  throw 'AUTOMATION_JOB_SCHEDULE_ID must be a GUID before changing the Automation deployment.'
}
$ownershipParameters = @{
  ReceiptAccountId = [string]$deploymentValues['AUTOMATION_OWNED_ACCOUNT_ID']
  ReceiptPrincipalId = [string]$deploymentValues['AUTOMATION_OWNED_PRINCIPAL_ID']
  ReceiptJobScheduleId = [string]$deploymentValues['AUTOMATION_OWNED_JOB_SCHEDULE_ID']
  AdoptAccountId = [string]$deploymentValues['AUTOMATION_ADOPT_ACCOUNT_ID']
  AdoptPrincipalId = [string]$deploymentValues['AUTOMATION_ADOPT_PRINCIPAL_ID']
  AdoptJobScheduleId = [string]$deploymentValues['AUTOMATION_ADOPT_JOB_SCHEDULE_ID']
}

$runbookName = 'maester-runbook'
function Get-MaesterPostDeployAutomationState {
  # Never interpret an unreadable, malformed, or truncated inventory as absence.
  $account = Resolve-MaesterMainDeploymentTarget -EnvironmentValues $deploymentValues `
    -NameOutput 'automationAccountName' -PrincipalOutput 'automationPrincipalId' `
    -ProviderType 'Microsoft.Automation/automationAccounts' -ApiVersion '2023-11-01' `
    -SubscriptionId $SubscriptionId -ResourceGroupName $resolvedResourceGroupName `
    -EnvironmentName $EnvironmentName -SolutionName 'automation-account' -GetResource {
      param($path)
      Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders
    }
  $inventories = @{}
  foreach ($childType in @('jobSchedules', 'schedules', 'runbooks')) {
    $response = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$expectedAutomationAccountId/$childType`?api-version=2023-11-01" -Headers $armHeaders
    Assert-MaesterCompleteInventory -Response $response -Name $childType
    $inventories[$childType] = @($response.value)
  }
  Assert-MaesterJobScheduleWriteTarget -ExpectedAccountId $expectedAutomationAccountId -ExpectedPrincipalId $principalId `
    -JobScheduleId $jobScheduleId -Account $account -JobSchedules $inventories['jobSchedules'] @ownershipParameters
  $ownership = [pscustomobject]@{ JobScheduleId = $jobScheduleId; OwnedJobScheduleId = '' }
  if (@($inventories['jobSchedules'] | Where-Object {
      [string]$_.properties.schedule.name -ieq 'maester-weekly-sunday' -and
      [string]$_.properties.runbook.name -ieq 'maester-runbook'
    }).Count -gt 0) {
    $ownership = Resolve-MaesterJobScheduleOwnership -ExpectedAccountId $expectedAutomationAccountId `
      -Account $account -JobSchedules $inventories['jobSchedules'] @ownershipParameters
  }
  $resources = Assert-MaesterExistingAutomationResources -ExpectedAccountId $expectedAutomationAccountId `
    -Account $account -JobSchedules $inventories['jobSchedules'] -Schedules $inventories['schedules'] `
    -Runbooks $inventories['runbooks'] -Ownership $ownership -RequireExisting:$preserveExistingAccess
  return [pscustomobject]@{
    Account = $account
    Resources = $resources
    RunbookIsScheduled = @($inventories['jobSchedules'] | Where-Object { $_.properties.runbook.name -ieq $runbookName }).Count -gt 0
  }
}

# Complete all exact-target, ownership, and live-child checks before any write.
$initialAutomationState = Get-MaesterPostDeployAutomationState
$existingAutomationResources = [bool]$initialAutomationState.Resources.Existing
$originalAssociationProperties = if ($existingAutomationResources) {
  ConvertTo-MaesterJobSchedulePropertiesJson $initialAutomationState.Resources.JobSchedule.properties
} else { $null }
$originalScheduleProperties = if ($existingAutomationResources) {
  ConvertTo-MaesterCanonicalJson $initialAutomationState.Resources.Schedule.properties
} else { $null }
if ($null -ne $existingResourcesValue -and
    (($existingResourcesValue -eq 'true') -ne $existingAutomationResources)) {
  throw 'The live Automation resources differ from the verified preprovision state.'
}
$jobScheduleUri = "$expectedAutomationAccountId/jobSchedules/$($jobScheduleId)?api-version=2023-11-01"
function Get-MaesterExactAssociation {
  param($Account)
  $association = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$jobScheduleUri" -Headers $armHeaders
  Assert-MaesterOwnershipReceiptTarget -ExpectedAccountId $expectedAutomationAccountId -ExpectedPrincipalId $principalId `
    -ExpectedJobScheduleId $jobScheduleId -Account $Account -JobSchedule $association
  return $association
}

$originalExactAssociationProperties = if ($existingAutomationResources) {
  $association = Get-MaesterExactAssociation -Account $initialAutomationState.Account
  $exactProperties = ConvertTo-MaesterJobSchedulePropertiesJson $association.properties
  $listedProperties = $initialAutomationState.Resources.JobSchedule.properties
  # The list may project saved parameters as null. Preserve the exact GET
  # separately and require all fields other than projected parameters to agree.
  $projectedProperties = if ($listedProperties.PSObject.Properties['parameters'] -and $null -eq $listedProperties.parameters) {
    ConvertTo-MaesterJobSchedulePropertiesJson $association.properties -OmitParameterValues
  } else { $exactProperties }
  if ($projectedProperties -cne $originalAssociationProperties) {
    throw 'The existing Automation association properties changed or disagree with the inventory.'
  }
  $exactProperties
} else { $null }

$runbookContent = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MaesterAutomationRunbook.ps1') -Raw
$armApiVersion = '2024-10-23'
$expectedRunbookContent = $runbookContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
$contentUri = "$expectedAutomationAccountId/runbooks/$runbookName/content?api-version=$armApiVersion"

# Verify source before consent, storage role assignments, or setup receipts.
# A disabled schedule still has an association and publication can rotate its ID.
$publishLocalContent = -not $initialAutomationState.RunbookIsScheduled
if (-not $publishLocalContent) {
  $originalContent = [string](Invoke-RestMethod -Method GET -Uri "https://management.azure.com$contentUri" -Headers $armHeaders)
  $normalizedOriginalContent = $originalContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $originalHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($normalizedOriginalContent)))
  $localHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expectedRunbookContent)))
  Write-Host "Published/local normalized runbook SHA-256: $originalHash / $localHash"
  if ($normalizedOriginalContent -cne $expectedRunbookContent) {
    $publicationBlocker = Get-MaesterScheduledPublicationBlocker
    if ($PlanOnly) {
      Write-Warning "Apply is blocked. $publicationBlocker"
    }
    elseif ($preserveExistingAccess) {
      throw "Runtime-only preservation requires matching published/local runbook content. SHA-256 mismatch: published $originalHash; local $localHash. $publicationBlocker"
    }
    else {
      throw $publicationBlocker
    }
  }
}

if ($PlanOnly) {
  $graphInventory = Get-MaesterGraphRoleInventory -TenantId $TenantId -PrincipalObjectId $principalId -InvokeRequest {
    param($method, $uri, $tenant)
    Invoke-GraphRestRequest -Method $method -Uri $uri -TenantId $tenant
  }
  $consentPlan = New-MaesterGraphConsentPlan `
    -TenantId $TenantId `
    -PrincipalObjectId $principalId `
    -PermissionProfile $PermissionProfile `
    -IncludeMailSend:$IncludeMailSend `
    -ExistingRoleValues $graphInventory.PreExistingRoleValues `
    -ResourceServicePrincipalId $graphInventory.ResourceServicePrincipalId `
    -ExistingAssignments @($graphInventory.PreExistingAssignments)
  Write-Host ($consentPlan | ConvertTo-Json -Depth 10)
  if ($preserveExistingAccess) {
    Write-Host "Graph consent plan generated in preservation mode (planHash: $($consentPlan.planHash)). PlanOnly mode stops before any write (including runtime PATCH and runbook publish)."
  }
  else {
    Write-Host "Graph consent plan generated (planHash: $($consentPlan.planHash)). PlanOnly mode stops before any write."
  }
  return $consentPlan
}
elseif ($preserveExistingAccess) {
  Write-Host 'Verified existing Automation deployment; preserving all permissions, setup receipts, and Easy Auth settings.'
}
else {
  # ──────────────────────────────────────────────
  # Compute and verify Graph consent plan BEFORE any write
  # ──────────────────────────────────────────────

  # Never infer Mail.Send from MAIL_RECIPIENT; require explicit IncludeMailSend opt-in.
  $graphInventory = Get-MaesterGraphRoleInventory -TenantId $TenantId -PrincipalObjectId $principalId -InvokeRequest {
    param($method, $uri, $tenant)
    Invoke-GraphRestRequest -Method $method -Uri $uri -TenantId $tenant
  }
  $consentPlan = New-MaesterGraphConsentPlan `
    -TenantId $TenantId `
    -PrincipalObjectId $principalId `
    -PermissionProfile $PermissionProfile `
    -IncludeMailSend:$IncludeMailSend `
    -ExistingRoleValues $graphInventory.PreExistingRoleValues `
    -ResourceServicePrincipalId $graphInventory.ResourceServicePrincipalId `
    -ExistingAssignments @($graphInventory.PreExistingAssignments)
  if (@($consentPlan.missing).Count -gt 0) {
    Write-Host ($consentPlan | ConvertTo-Json -Depth 10)
  }
  Assert-MaesterGraphConsentApproval -Plan $consentPlan -ApprovedPlanHash $ApprovedGraphPlanHash

  $rawPendingIntent = ([string]$deploymentValues['GRAPH_PENDING_APPROLE_INTENT']).Trim()
  $pendingResponseId = ''
  if ($rawPendingIntent) {
    try {
      $pendingIntent = ConvertFrom-Json -InputObject $rawPendingIntent -AsHashtable -ErrorAction Stop
    }
    catch {
      throw 'Graph ownership reconciliation blocked: GRAPH_PENDING_APPROLE_INTENT is malformed and must be inspected before retrying.'
    }
    if ($pendingIntent -isnot [System.Collections.IDictionary] -or
        [string]$pendingIntent['tenantId'] -ine $TenantId -or
        [string]$pendingIntent['principalObjectId'] -ine $principalId -or
        [string]$pendingIntent['resourceServicePrincipalId'] -ine $graphInventory.ResourceServicePrincipalId -or
        [string]::IsNullOrWhiteSpace([string]$pendingIntent['appRoleId'])) {
      throw 'Graph ownership reconciliation blocked: GRAPH_PENDING_APPROLE_INTENT does not match the current tenant, principal, Graph resource, or role.'
    }
    $pendingResponseId = $pendingIntent['responseAssignmentId']
    if ($pendingResponseId -isnot [string] -or $pendingResponseId -cnotmatch '^[^;|\s]+\z') {
      throw 'Graph ownership reconciliation blocked: GRAPH_PENDING_APPROLE_INTENT has no durable POST response assignment ID. Inspect the original attempt before retrying.'
    }
    # Graph inventory is already filtered to this principal and resource. Require the
    # exact response ID and role to be visible before clearing the intent.
    $responseMatches = @($graphInventory.PreExistingAssignments | Where-Object {
      [string]$_.id -ceq $pendingResponseId -and [string]$_.appRoleId -ceq [string]$pendingIntent['appRoleId']
    })
    if ($responseMatches.Count -ne 1) {
      throw "Graph ownership reconciliation blocked: GRAPH_PENDING_APPROLE_INTENT response ID '$pendingResponseId' did not match exactly one live assignment for the recorded role. Retry after confirming the exact assignment."
    }
  }

  # ──────────────────────────────────────────────
  # Storage Blob Data Reader for signed-in user
  # ──────────────────────────────────────────────

  $storageBlobDataReaderRoleId = "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/2a2b9908-6ea1-4ae2-8e65-a410df84e7d1"

  $signedInUser = $null
  try {
    $signedInUser = Invoke-GraphRestRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,userPrincipalName,displayName' -TenantId $TenantId
  }
  catch {
    Write-Warning ("Could not resolve signed-in user from Azure CLI for Storage Blob Data Reader assignment. Error: {0}" -f $_.Exception.Message)
  }

  if ($signedInUser -and $signedInUser.id) {
    $existingReaderAssignmentsPath = "$($storageAccount.id)/providers/Microsoft.Authorization/roleAssignments?`$filter=atScope()&api-version=2022-04-01"
    $existingReaderAssignments = (Invoke-RestMethod -Method GET -Uri "https://management.azure.com$existingReaderAssignmentsPath" -Headers $armHeaders).value
    $existingReaderAssignment = @($existingReaderAssignments | Where-Object {
        $_.properties.principalId -eq $signedInUser.id -and $_.properties.roleDefinitionId -eq $storageBlobDataReaderRoleId
      }) | Select-Object -First 1

    $userLabel = if ($signedInUser.userPrincipalName) { $signedInUser.userPrincipalName } else { $signedInUser.id }
    if (-not $existingReaderAssignment) {
      $readerAssignmentName = [guid]::NewGuid().ToString()
      $readerAssignmentPath = "$($storageAccount.id)/providers/Microsoft.Authorization/roleAssignments/${readerAssignmentName}?api-version=2022-04-01"
      $readerAssignmentBody = @{
        properties = @{
          roleDefinitionId = $storageBlobDataReaderRoleId
          principalId = $signedInUser.id
          principalType = 'User'
        }
      } | ConvertTo-Json -Depth 10 -Compress

      Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$readerAssignmentPath" -Headers $armHeaders -Body $readerAssignmentBody -ContentType 'application/json' | Out-Null
      Write-Host "Granted Storage Blob Data Reader on '$($storageAccount.name)' to signed-in user '$userLabel'."
    }
    else {
      Write-Host "Storage Blob Data Reader on '$($storageAccount.name)' is already assigned to '$userLabel'."
    }
  }
  else {
    Write-Warning 'Signed-in user object id was not available. Storage Blob Data Reader assignment for user was skipped.'
  }

  # ──────────────────────────────────────────────
  # Persist verified Automation managed identity principal
  # ──────────────────────────────────────────────

  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_MI_PRINCIPAL_ID' -Value $principalId

  # ──────────────────────────────────────────────
  # Grant Graph API permissions (exact approved delta only via local adapter)
  # Preserve tracked created assignment ownership across retries and no-op reruns
  # for the same tenant, principal, and Microsoft Graph resource SP.
  # ──────────────────────────────────────────────

  $priorCreatedIds = @()
  $storedOwnerTenant = [string]$deploymentValues['GRAPH_OWNERSHIP_TENANT_ID']
  $storedOwnerPrincipal = [string]$deploymentValues['GRAPH_OWNERSHIP_PRINCIPAL_ID']
  $storedOwnerResource = [string]$deploymentValues['GRAPH_OWNERSHIP_RESOURCE_SP_ID']
  $sameOwnershipScope = (
    ($storedOwnerTenant -ieq $TenantId) -and
    ($storedOwnerPrincipal -ieq $principalId) -and
    ($storedOwnerResource -ieq $graphInventory.ResourceServicePrincipalId)
  )
  if (-not $sameOwnershipScope -and
      [string]::IsNullOrWhiteSpace($storedOwnerTenant) -and
      [string]::IsNullOrWhiteSpace($storedOwnerPrincipal) -and
      [string]::IsNullOrWhiteSpace($storedOwnerResource) -and
      ([string]$deploymentValues['AUTOMATION_MI_PRINCIPAL_ID'] -ieq $principalId) -and
      ([string]$deploymentValues['AZURE_TENANT_ID'] -ieq $TenantId)) {
    $sameOwnershipScope = $true
  }

  $rawPriorCreated = ([string]$deploymentValues['GRAPH_CREATED_APPROLE_ASSIGNMENT_IDS']).Trim()
  if ($sameOwnershipScope -and -not [string]::IsNullOrWhiteSpace($rawPriorCreated)) {
    if ($rawPriorCreated.StartsWith('[')) {
      try {
        $parsedPrior = ConvertFrom-Json -InputObject $rawPriorCreated -ErrorAction Stop
        $priorCreatedIds = @($parsedPrior | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
      }
      catch {
        $priorCreatedIds = @()
      }
    }
    else {
      $priorCreatedIds = @($rawPriorCreated -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    }
  }

  $liveAssignmentIds = @($graphInventory.PreExistingAssignmentIds)
  # Keep prior ownership when Graph temporarily omits a tracked assignment.
  $carriedCreatedAssignmentIds = @($priorCreatedIds + $pendingResponseId | Where-Object { $_ } | Sort-Object -Unique)
  $graphPreExistingAssignmentIds = @($liveAssignmentIds | Where-Object { $_ -notin $carriedCreatedAssignmentIds } | Sort-Object -Unique)
  $graphCreatedAssignmentIds = @($carriedCreatedAssignmentIds)

  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'GRAPH_OWNERSHIP_TENANT_ID' -Value $TenantId
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'GRAPH_OWNERSHIP_PRINCIPAL_ID' -Value $principalId
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'GRAPH_OWNERSHIP_RESOURCE_SP_ID' -Value $graphInventory.ResourceServicePrincipalId
  Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'GRAPH_PREEXISTING_APPROLE_ASSIGNMENT_IDS' -Values @($graphPreExistingAssignmentIds)
  Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'GRAPH_CREATED_APPROLE_ASSIGNMENT_IDS' -Values @($graphCreatedAssignmentIds)
  if ($pendingResponseId) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'GRAPH_PENDING_APPROLE_INTENT' -Value ''
  }

  if (@($consentPlan.missing).Count -gt 0) {
    $grantResult = Invoke-MaesterApprovedGraphGrants `
      -TenantId $TenantId `
      -PrincipalObjectId $principalId `
      -Plan $consentPlan `
      -ApprovedPlanHash $ApprovedGraphPlanHash `
      -RequireApproval `
      -ExpectedPreExistingAssignments @($graphInventory.PreExistingAssignments) `
      -InvokeRequest {
        param($method, $uri, $tenant, $body)
        if ($method -eq 'POST') {
          Invoke-GraphRestRequest -Method POST -Uri $uri -TenantId $tenant -Body $body
        }
        else {
          Invoke-GraphRestRequest -Method $method -Uri $uri -TenantId $tenant
        }
      } `
      -OnBeforeAssignmentPost {
        param($intent)
        Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'GRAPH_PENDING_APPROLE_INTENT' -Value ($intent | ConvertTo-Json -Depth 5 -Compress)
      } `
      -OnAssignmentCreated {
        param($createdIdsSoFar, $responseReceipt)
        Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'GRAPH_PENDING_APPROLE_INTENT' -Value ($responseReceipt | ConvertTo-Json -Depth 5 -Compress)
        $combined = @($carriedCreatedAssignmentIds + @($createdIdsSoFar) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
        Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'GRAPH_CREATED_APPROLE_ASSIGNMENT_IDS' -Values @($combined)
        Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'GRAPH_PENDING_APPROLE_INTENT' -Value ''
      }
    if ($null -ne $grantResult -and $grantResult.PSObject.Properties['CreatedAssignmentIds']) {
      $graphCreatedAssignmentIds = @($carriedCreatedAssignmentIds + @($grantResult.CreatedAssignmentIds) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    }
  }
  else {
    Write-Host 'All reviewed Microsoft Graph permissions are already assigned; no Graph app role assignments were created.'
  }

  Write-Host "Automation account '$automationAccountName' managed identity is configured for Maester Graph permissions."

  # ──────────────────────────────────────────────
  # Advanced workload setup (Exchange, Teams, Azure)
  # ──────────────────────────────────────────────

  $exchangeSetupStatus = if ($IncludeExchange) { 'pending' } else { 'disabled' }
  $teamsSetupStatus = if ($IncludeTeams) { 'pending' } else { 'disabled' }
  $azureSetupStatus = if ($IncludeAzure) { 'pending' } else { 'disabled' }

  $exoAppRoleAssignmentIds = @()
  $teamsRoleAssignmentIds = @()
  $azureRoleAssignmentIds = @()
  $exoServicePrincipalDisplayName = $null

  if ($IncludeExchange -or $IncludeTeams) {
    try {
      $scopes = @(
        'Application.Read.All',
        'AppRoleAssignment.ReadWrite.All',
        'Directory.Read.All',
        'Directory.AccessAsUser.All',
        'RoleManagement.ReadWrite.Directory'
      )
      Connect-MgGraphSilent -TenantId $TenantId -Scopes $scopes
    }
    catch {
      $action = Resolve-StepFailureAction -StepName 'Microsoft Graph connection for advanced setup' -Message $_.Exception.Message
      if ($action -eq 'Stop') {
        throw
      }
      $exchangeSetupStatus = if ($IncludeExchange) { 'skipped' } else { $exchangeSetupStatus }
      $teamsSetupStatus = if ($IncludeTeams) { 'skipped' } else { $teamsSetupStatus }
    }
  }

  if ($IncludeExchange -and $exchangeSetupStatus -eq 'pending') {
    $exchangeAppRoleOk = $false
    $exchangeRbacOk = $false

    try {
      $exchangeResourceAppId = '00000002-0000-0ff1-ce00-000000000000'
      $exchangeManageAsAppRoleId = [Guid]'dc50a0fb-09a3-484d-be87-e023b12c6440'

      $newAssignmentId = Grant-ServicePrincipalAppRoleAssignment -PrincipalObjectId $principalId -ResourceAppId $exchangeResourceAppId -AppRoleId $exchangeManageAsAppRoleId
      if ($newAssignmentId) {
        $exoAppRoleAssignmentIds += $newAssignmentId
        Write-Host 'Assigned Exchange.ManageAsApp to the Automation Account managed identity.'
      }
      else {
        Write-Host 'Exchange.ManageAsApp is already assigned to the Automation Account managed identity.'
      }
      $exchangeAppRoleOk = $true
    }
    catch {
      $action = Resolve-StepFailureAction -StepName 'Exchange app role assignment (Exchange.ManageAsApp)' -Message $_.Exception.Message
      if ($action -eq 'Stop') {
        throw
      }
    }

    try {
      $miSp = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/${principalId}?`$select=id,appId,displayName"
      if (-not $miSp -or -not $miSp.appId) {
        throw 'Could not resolve managed identity service principal appId for Exchange setup.'
      }

      $exoServicePrincipalDisplayName = $miSp.displayName

      $installMsg = "Exchange Online PowerShell is required to grant the managed identity the Exchange RBAC role 'View-Only Configuration'."
      if (-not (Maester-SetupHelpers\Test-ModuleAvailable -ModuleName 'ExchangeOnlineManagement' -InstallMessage $installMsg)) {
        throw 'ExchangeOnlineManagement module is not available. Install it and rerun setup with -IncludeExchange.'
      }

      # Resolve tenant initial domain for Exchange AccessToken connection
      $exoOrganization = $null
      try {
        $orgResponse = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/organization?$select=verifiedDomains'
        if ($orgResponse.value -and $orgResponse.value.Count -gt 0) {
          $initialDomain = @($orgResponse.value[0].verifiedDomains | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
          if ($initialDomain) {
            $exoOrganization = $initialDomain.name
          }
        }
      }
      catch {
        Write-Verbose "Could not resolve tenant initial domain: $($_.Exception.Message)"
      }

      Connect-ExchangeOnlineSilent -Organization $exoOrganization -TenantId $TenantId

      try {
        New-ServicePrincipal -AppId $miSp.appId -ObjectId $principalId -DisplayName $miSp.displayName | Out-Null
        Write-Host "Created/linked Exchange service principal for '$($miSp.displayName)'."
      }
      catch {
        Write-Verbose ("New-ServicePrincipal returned an error (often safe to ignore if it already exists): {0}" -f $_.Exception.Message)
      }

      try {
        $roleAssignment = New-ManagementRoleAssignment -Role 'View-Only Configuration' -App $miSp.displayName -ErrorAction Stop
        if ($roleAssignment -and $roleAssignment.Identity) {
          Write-Host "Assigned Exchange RBAC role 'View-Only Configuration' to '$($miSp.displayName)'."
        }
        else {
          Write-Host "Ensured Exchange RBAC role 'View-Only Configuration' is assigned to '$($miSp.displayName)'."
        }
        $exchangeRbacOk = $true
      }
      catch {
        $message = $_.Exception.Message
        if ($message -match 'already exists') {
          Write-Host "Exchange RBAC role 'View-Only Configuration' is already assigned to '$($miSp.displayName)'."
          $exchangeRbacOk = $true
        }
        else {
          throw
        }
      }
    }
    catch {
      $action = Resolve-StepFailureAction -StepName 'Exchange RBAC assignment (View-Only Configuration)' -Message $_.Exception.Message
      if ($action -eq 'Stop') {
        throw
      }
    }

    if ($exchangeAppRoleOk -and $exchangeRbacOk) {
      $exchangeSetupStatus = 'configured'
    }
    else {
      $exchangeSetupStatus = 'skipped'
    }
  }

  if ($IncludeTeams -and $teamsSetupStatus -eq 'pending') {
    try {
      $newTeamsRoleAssignmentId = Test-DirectoryRoleAssignment -PrincipalObjectId $principalId -RoleDisplayName 'Teams Reader'
      if ($newTeamsRoleAssignmentId) {
        $teamsRoleAssignmentIds += $newTeamsRoleAssignmentId
        Write-Host "Assigned Entra directory role 'Teams Reader' to the Automation Account managed identity."
      }
      else {
        Write-Host "Entra directory role 'Teams Reader' is already assigned to the Automation Account managed identity."
      }

      $teamsSetupStatus = 'configured'
    }
    catch {
      $action = Resolve-StepFailureAction -StepName "Teams Reader role assignment" -Message $_.Exception.Message
      if ($action -eq 'Stop') {
        throw
      }
      $teamsSetupStatus = 'skipped'
    }
  }

  if ($IncludeAzure -and $azureSetupStatus -eq 'pending') {
    $succeededScopes = 0
    foreach ($scope in @($AzureScopes)) {
      if ([string]::IsNullOrWhiteSpace($scope)) {
        continue
      }

      try {
        $newAzureAssignmentId = Test-AzureReaderRoleAssignment -Scope $scope -PrincipalObjectId $principalId -SubscriptionId $SubscriptionId
        if ($newAzureAssignmentId) {
          $azureRoleAssignmentIds += $newAzureAssignmentId
          Write-Host "Granted Azure RBAC Reader to Automation managed identity at scope: $scope"
        }
        else {
          Write-Host "Azure RBAC Reader already exists or was already satisfied at scope: $scope"
        }
        $succeededScopes++
      }
      catch {
        $action = Resolve-StepFailureAction -StepName "Azure RBAC Reader assignment at scope $scope" -Message $_.Exception.Message
        if ($action -eq 'Stop') {
          throw
        }
        continue
      }
    }

    $azureSetupStatus = if ($succeededScopes -gt 0) { 'configured' } else { 'skipped' }
  }

  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_EXCHANGE_STATUS' -Value $exchangeSetupStatus
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_TEAMS_STATUS' -Value $teamsSetupStatus
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_AZURE_STATUS' -Value $azureSetupStatus

  Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'EXO_APPROLE_ASSIGNMENT_IDS' -Values @($exoAppRoleAssignmentIds)
  Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'TEAMS_READER_ROLE_ASSIGNMENT_IDS' -Values @($teamsRoleAssignmentIds)
  Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'AZURE_ROLE_ASSIGNMENT_IDS' -Values @($azureRoleAssignmentIds)

  if ($exoServicePrincipalDisplayName) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EXO_SERVICE_PRINCIPAL_DISPLAY_NAME' -Value $exoServicePrincipalDisplayName
  }

}

# ──────────────────────────────────────────────
# Publish runbook to Automation Account
# ──────────────────────────────────────────────

function Assert-MaesterPublicationTargetUnscheduled {
  param([string]$Operation)

  $uri = "https://management.azure.com$expectedAutomationAccountId/jobSchedules?api-version=2023-11-01"
  try {
    $inventory = Invoke-RestMethod -Method GET -Uri $uri -Headers $armHeaders
    Assert-MaesterCompleteInventory -Response $inventory -Name 'jobSchedules'
    foreach ($association in $inventory.value) {
      Assert-MaesterJobScheduleIdentity -ExpectedAccountId $expectedAutomationAccountId `
        -ExpectedJobScheduleId $association.properties.jobScheduleId -JobSchedule $association
      $linkedRunbook = $association.properties.runbook.name
      if ($linkedRunbook -isnot [string] -or [string]::IsNullOrWhiteSpace($linkedRunbook)) {
        throw 'The association inventory contains an unreadable runbook link.'
      }
      if ($linkedRunbook -ieq $runbookName) {
        throw "Runbook '$runbookName' has an existing jobSchedule association."
      }
    }
  }
  catch {
    throw "Cannot verify that publication target '$runbookName' is unscheduled before ${Operation}: $($_.Exception.Message)"
  }
}

# ARM inventory reads and runbook writes do not share a transaction. Operators
# must exclude concurrent scheduling writers throughout publication.
if ($publishLocalContent) {
  $draftUri = "/subscriptions/$SubscriptionId/resourceGroups/$resolvedResourceGroupName/providers/Microsoft.Automation/automationAccounts/$automationAccountName/runbooks/$runbookName/draft/content?api-version=$armApiVersion"
  Assert-MaesterPublicationTargetUnscheduled -Operation 'draft upload'
  Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$draftUri" -Headers $armHeaders -Body $runbookContent -ContentType 'text/powershell' | Out-Null
  Write-Host "Uploaded draft content for runbook '$runbookName'."
  $publishUri = "/subscriptions/$SubscriptionId/resourceGroups/$resolvedResourceGroupName/providers/Microsoft.Automation/automationAccounts/$automationAccountName/runbooks/$runbookName/publish?api-version=$armApiVersion"
  Assert-MaesterPublicationTargetUnscheduled -Operation 'publish'
  Invoke-RestMethod -Method POST -Uri "https://management.azure.com$publishUri" -Headers $armHeaders -Body '{}' -ContentType 'application/json' | Out-Null
  Write-Host "Published runbook '$runbookName' with local script content."
}
else {
  Write-Host "Published runbook '$runbookName' already matches the local script; publication was skipped."
}

# ──────────────────────────────────────────────
# Easy Auth on optional Web App
# ──────────────────────────────────────────────

if ($webApp -and -not $preserveExistingAccess) {
  if (-not $SecurityGroupObjectId -and -not [string]::IsNullOrWhiteSpace($SecurityGroupDisplayName)) {
    Connect-MgGraphSilent -TenantId $TenantId -Scopes 'Group.Read.All','Directory.Read.All'

    $escapedDisplayName = [System.Uri]::EscapeDataString("'$SecurityGroupDisplayName'")
    $groupsResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq $escapedDisplayName&`$select=id,displayName,description&`$top=25"
    $groupMatches = @($groupsResponse.value)

    if ($groupMatches.Count -eq 0) {
      throw "No Entra security groups found with display name '$SecurityGroupDisplayName'."
    }

    if ($groupMatches.Count -eq 1) {
      $SecurityGroupObjectId = $groupMatches[0].id
      Write-Host "Resolved security group '$SecurityGroupDisplayName' to object ID '$SecurityGroupObjectId'."
    }
    else {
      $canPrompt = $false
      try {
        $null = $Host.UI.RawUI
        $canPrompt = $true
      }
      catch {
        $canPrompt = $false
      }

      if (-not $canPrompt) {
        throw "Multiple Entra security groups matched '$SecurityGroupDisplayName'. Provide SecurityGroupObjectId to avoid ambiguity."
      }

      Write-Host "Multiple groups matched '$SecurityGroupDisplayName'. Select one:"
      for ($index = 0; $index -lt $groupMatches.Count; $index++) {
        $item = $groupMatches[$index]
        $description = if ($item.description) { $item.description } else { 'n/a' }
        Write-Host ("[{0}] {1} ({2})" -f ($index + 1), $item.displayName, $description)
      }

      $selection = Read-Host 'Enter selection number'
      $selectionValue = 0
      if (-not [int]::TryParse($selection, [ref]$selectionValue)) {
        throw 'Selection was not a valid number.'
      }

      $selectionIndex = $selectionValue - 1
      if ($selectionIndex -lt 0 -or $selectionIndex -ge $groupMatches.Count) {
        throw 'Selection is out of range.'
      }

      $SecurityGroupObjectId = $groupMatches[$selectionIndex].id
      Write-Host "Selected security group object ID: $SecurityGroupObjectId"
    }
  }

  if (-not $SecurityGroupObjectId) {
    $canPrompt = $false
    try {
      $null = $Host.UI.RawUI
      $canPrompt = $true
    }
    catch {
      $canPrompt = $false
    }

    if ($canPrompt) {
      $SecurityGroupObjectId = Read-Host "Optional Web App detected. Enter Entra security group object ID to allow access via Easy Auth"
      $securityGroupSource = 'interactive-prompt'
    }
  }

  if (-not $SecurityGroupObjectId) {
    throw 'SecurityGroupObjectId is required to configure Easy Auth when includeWebApp=true. Provide -SecurityGroupObjectId, set SECURITY_GROUP_OBJECT_ID, or set EASY_AUTH_SECURITY_GROUP_OBJECT_ID.'
  }

  Connect-MgGraphSilent -TenantId $TenantId -Scopes 'Application.ReadWrite.All','Directory.Read.All','DelegatedPermissionGrant.ReadWrite.All'

  $webAppName = $webApp.name
  $webAppHostName = $webApp.properties.defaultHostName
  $redirectUri = "https://$webAppHostName/.auth/login/aad/callback"
  $easyAuthDisplayName = "maester-easyauth-$webAppName"

  $encodedDisplayName = [System.Uri]::EscapeDataString("'$easyAuthDisplayName'")
  $existingAppResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=displayName eq $encodedDisplayName"
  $desiredRedirectUris = @($redirectUri)
  $aadApp = if ($existingAppResponse.value -and $existingAppResponse.value.Count -gt 0) {
    $existingApp = $existingAppResponse.value[0]

    $existingRedirectUris = @()
    if ($existingApp.web -and $existingApp.web.redirectUris) {
      $existingRedirectUris = @($existingApp.web.redirectUris)
    }

    $mergedRedirectUris = @($existingRedirectUris + $desiredRedirectUris | Sort-Object -Unique)
    $updateAppBody = @{
      groupMembershipClaims = 'SecurityGroup'
      web = @{
        redirectUris = $mergedRedirectUris
        implicitGrantSettings = @{
          enableIdTokenIssuance = $true
          enableAccessTokenIssuance = $false
        }
      }
    } | ConvertTo-Json -Depth 10

    Invoke-MgGraphRequest -Method PATCH -Uri "https://graph.microsoft.com/v1.0/applications/$($existingApp.id)" -Body $updateAppBody -ContentType 'application/json' | Out-Null
    Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/applications/$($existingApp.id)?`$select=id,appId,displayName,groupMembershipClaims,web"
  }
  else {
    $createAppBody = @{
      displayName = $easyAuthDisplayName
      signInAudience = 'AzureADMyOrg'
      groupMembershipClaims = 'SecurityGroup'
      web = @{
        redirectUris = $desiredRedirectUris
        implicitGrantSettings = @{
          enableIdTokenIssuance = $true
          enableAccessTokenIssuance = $false
        }
      }
    } | ConvertTo-Json -Depth 10
    Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/applications' -Body $createAppBody -ContentType 'application/json'
  }

  Write-Host "Persisting Easy Auth Entra app identifiers to azd environment variables..."
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_OBJECT_ID' -Value $aadApp.id
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_CLIENT_ID' -Value $aadApp.appId
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_DISPLAY_NAME' -Value $aadApp.displayName

  $servicePrincipalResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$($aadApp.appId)'"
  $easyAuthServicePrincipal = $null
  if (-not $servicePrincipalResponse.value -or $servicePrincipalResponse.value.Count -eq 0) {
    $spBody = @{ appId = $aadApp.appId } | ConvertTo-Json
    $easyAuthServicePrincipal = Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/servicePrincipals' -Body $spBody -ContentType 'application/json'
  }
  else {
    $easyAuthServicePrincipal = $servicePrincipalResponse.value[0]
  }

  $graphSpResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id"
  if (-not $graphSpResponse.value -or $graphSpResponse.value.Count -eq 0) {
    throw 'Microsoft Graph service principal was not found while configuring Easy Auth admin consent.'
  }

  $graphSpId = $graphSpResponse.value[0].id
  $consentScope = 'openid profile email User.Read'
  $existingGrantResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants?`$filter=clientId eq '$($easyAuthServicePrincipal.id)' and resourceId eq '$graphSpId' and consentType eq 'AllPrincipals'"
  if ($existingGrantResponse.value -and $existingGrantResponse.value.Count -gt 0) {
    $existingGrant = $existingGrantResponse.value[0]
    $currentScopes = @()
    if ($existingGrant.scope) {
      $currentScopes = @($existingGrant.scope -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }

    $requiredScopes = @($consentScope -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $mergedScopes = @($currentScopes + $requiredScopes | Sort-Object -Unique)
    $mergedScopeString = $mergedScopes -join ' '

    if ($mergedScopeString -ne $existingGrant.scope) {
      $patchGrantBody = @{ scope = $mergedScopeString } | ConvertTo-Json
      Invoke-MgGraphRequest -Method PATCH -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants/$($existingGrant.id)" -Body $patchGrantBody -ContentType 'application/json' | Out-Null
    }
  }
  else {
    $grantBody = @{
      clientId = $easyAuthServicePrincipal.id
      consentType = 'AllPrincipals'
      resourceId = $graphSpId
      scope = $consentScope
    } | ConvertTo-Json

    Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/oauth2PermissionGrants' -Body $grantBody -ContentType 'application/json' | Out-Null
  }

  $authPayload = @{
    properties = @{
      platform = @{
        enabled = $true
      }
      globalValidation = @{
        requireAuthentication = $true
        unauthenticatedClientAction = 'RedirectToLoginPage'
      }
      httpSettings = @{
        requireHttps = $true
      }
      identityProviders = @{
        azureActiveDirectory = @{
          enabled = $true
          registration = @{
            clientId = $aadApp.appId
            openIdIssuer = "https://login.microsoftonline.com/$TenantId/v2.0"
          }
          validation = @{
            allowedAudiences = @("https://$webAppHostName")
            defaultAuthorizationPolicy = @{
              allowedPrincipals = @{
                groups = @($SecurityGroupObjectId)
              }
            }
          }
        }
      }
      login = @{
        routes = @{}
      }
    }
  } | ConvertTo-Json -Depth 15 -Compress

  $authPath = "/subscriptions/$SubscriptionId/resourceGroups/$resolvedResourceGroupName/providers/Microsoft.Web/sites/$webAppName/config/authsettingsV2?api-version=2023-12-01"
  Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$authPath" -Headers $armHeaders -Body $authPayload -ContentType 'application/json' | Out-Null

  Write-Host "Configured Easy Auth for Web App '$webAppName'."
  Write-Host "Easy Auth Entra app display name: $easyAuthDisplayName"
  Write-Host "Easy Auth Entra app objectId: $($aadApp.id)"
  Write-Host "Easy Auth Entra app clientId: $($aadApp.appId)"
  Write-Host "Easy Auth issuer: https://login.microsoftonline.com/$TenantId/v2.0"
  Write-Host "Easy Auth groupMembershipClaims: $($aadApp.groupMembershipClaims)"
  if ($aadApp.web -and $aadApp.web.implicitGrantSettings) {
    Write-Host "Easy Auth implicit id_token enabled: $($aadApp.web.implicitGrantSettings.enableIdTokenIssuance)"
  }
  Write-Host "Easy Auth admin consent scopes: $consentScope"
  Write-Host "Easy Auth security group: $SecurityGroupObjectId (source: $securityGroupSource)"
}

# The infrastructure creates the weekly schedule without an association. Attach it
# only after the locally maintained runbook has replaced the pinned seed content.
$publishedLocalRunbook = $false
$runbookResourceUri = "/subscriptions/$SubscriptionId/resourceGroups/$resolvedResourceGroupName/providers/Microsoft.Automation/automationAccounts/$automationAccountName/runbooks/$runbookName`?api-version=$armApiVersion"
for ($attempt = 0; $attempt -lt 30; $attempt++) {
  $runbookResource = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$runbookResourceUri" -Headers $armHeaders
  if ($runbookResource.properties.state -eq 'Published') {
    $publishedContent = [string](Invoke-RestMethod -Method GET -Uri "https://management.azure.com$contentUri" -Headers $armHeaders)
    if ($publishedContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n") -ceq $expectedRunbookContent) {
      $publishedLocalRunbook = $true
      break
    }
  }
  Start-Sleep -Seconds 2
}
if (-not $publishedLocalRunbook) { throw 'Local Maester runbook publication was not confirmed; weekly schedule was not attached.' }

# Existing runbooks are deliberately absent from ARM: a PUT can create an Edit
# draft even without content. Rebind only through the documented direct PATCH,
# after fresh exact ownership/linkage and published/local content verification.
if ($existingAutomationResources) {
  try { $beforeRuntimeState = Get-MaesterPostDeployAutomationState }
  catch { throw "Automation preservation before the runtime PATCH: $($_.Exception.Message)" }
  if (-not $beforeRuntimeState.Resources.Existing -or
      (ConvertTo-MaesterJobSchedulePropertiesJson $beforeRuntimeState.Resources.JobSchedule.properties) -cne $originalAssociationProperties -or
      (ConvertTo-MaesterCanonicalJson $beforeRuntimeState.Resources.Schedule.properties) -cne $originalScheduleProperties) {
    throw 'The existing Automation association or schedule changed before the runtime PATCH.'
  }
  $beforeRuntimeAssociation = Get-MaesterExactAssociation -Account $beforeRuntimeState.Account
  if ((ConvertTo-MaesterJobSchedulePropertiesJson $beforeRuntimeAssociation.properties) -cne $originalExactAssociationProperties) {
    throw 'The existing Automation association properties changed before the runtime PATCH.'
  }
  Update-MaesterExistingRunbookRuntime -ExpectedAccountId $expectedAutomationAccountId `
    -ExpectedRuntimeName $deploymentValues['automationRuntimeEnvironmentName'] `
    -ExpectedRuntimeVersion $deploymentValues['automationRuntimeEnvironmentVersion'] `
    -ExpectedContent $runbookContent -GetResource {
      param($path)
      Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders
    } -GetContent {
      param($path)
      Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders
    } -PatchResource {
      param($path, $body)
      Invoke-RestMethod -Method PATCH -Uri "https://management.azure.com$path" -Headers $armHeaders -Body $body -ContentType 'application/json'
    } | Out-Null
}

# Re-read all children after publication, before touching any association. Existing
# associations are read back only, retaining custom parameters, runOn, and IDs.
try { $finalAutomationState = Get-MaesterPostDeployAutomationState }
catch { throw "Automation preservation after the runtime binding step: $($_.Exception.Message)" }
if ([bool]$finalAutomationState.Resources.Existing -ne $existingAutomationResources) {
  throw 'The Automation association changed during postdeployment; refusing to recreate or overwrite it.'
}
if ($existingAutomationResources) {
  # The legacy inventory API verifies ownership/state but omits runtimeEnvironment.
  # Read the exact target again through the runtime-capable API; never infer it.
  $finalRunbook = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$runbookResourceUri" -Headers $armHeaders
  $finalRunbookRecord = $finalRunbook | ConvertTo-Json -Depth 100 | ConvertFrom-Json -AsHashtable -ErrorAction Stop
  Get-MaesterRunbookPreservationMetadata -ExpectedAccountId $expectedAutomationAccountId -Runbook $finalRunbookRecord | Out-Null
  $finalRuntime = $finalRunbookRecord['properties']['runtimeEnvironment']
  if ($finalRuntime -isnot [string] -or $finalRuntime -ine $deploymentValues['automationRuntimeEnvironmentName']) {
    throw 'The existing runbook runtime binding changed during final postdeployment readback.'
  }
}
if ($existingAutomationResources -and
    (ConvertTo-MaesterCanonicalJson $finalAutomationState.Resources.Schedule.properties) -cne $originalScheduleProperties) {
  throw 'The existing Automation schedule properties changed during postdeployment.'
}
if ($existingAutomationResources -and
    (ConvertTo-MaesterJobSchedulePropertiesJson $finalAutomationState.Resources.JobSchedule.properties) -cne $originalAssociationProperties) {
  throw 'The existing Automation association properties changed during final inventory readback.'
}
$liveAccount = $finalAutomationState.Account
if (-not $existingAutomationResources) {
  $jobScheduleBody = @{ properties = @{ schedule = @{ name = 'maester-weekly-sunday' }; runbook = @{ name = $runbookName } } } | ConvertTo-Json -Depth 5
  Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$jobScheduleUri" -Headers $armHeaders -Body $jobScheduleBody -ContentType 'application/json' | Out-Null
}
$verifiedSchedule = Get-MaesterExactAssociation -Account $liveAccount
if ($existingAutomationResources -and
    (ConvertTo-MaesterJobSchedulePropertiesJson $verifiedSchedule.properties) -cne $originalExactAssociationProperties) {
  throw 'The existing Automation association properties changed during postdeployment.'
}
# Preserve existing receipts exactly; explicit adoption records a receipt only
# after the live association has been verified without rewriting it.
if (-not $preserveExistingAccess -or [string]::IsNullOrWhiteSpace($ownershipParameters.ReceiptAccountId)) {
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_OWNED_ACCOUNT_ID' -Value $expectedAutomationAccountId
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_OWNED_PRINCIPAL_ID' -Value $principalId
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_OWNED_JOB_SCHEDULE_ID' -Value $jobScheduleId
}
if ($existingAutomationResources) {
  Write-Host "Verified existing weekly association for local runbook '$runbookName'; its properties were retained."
}
else {
  # The successful first association is now an existing deployment, including
  # when a caller retries this script directly after a later summary failure.
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_EXISTING_RESOURCES' -Value 'true'
  $env:AUTOMATION_EXISTING_RESOURCES = 'true'
  Write-Host "Attached verified local runbook '$runbookName' to the weekly schedule."
}
