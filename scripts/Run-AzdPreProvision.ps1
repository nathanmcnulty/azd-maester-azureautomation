#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$TenantId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
. (Join-Path $PSScriptRoot 'JobScheduleOwnership.ps1')
. (Join-Path $PSScriptRoot 'Get-AutomationAccountCount.ps1')

$EnvironmentName = if ($env:AZURE_ENV_NAME) { $env:AZURE_ENV_NAME } else { '' }
if ([string]::IsNullOrWhiteSpace($EnvironmentName)) { throw 'AZURE_ENV_NAME must identify the selected azd environment.' }
$ambientValues = Assert-MaesterAzdEnvironmentContext -EnvironmentName $EnvironmentName
if (($SubscriptionId -and $ambientValues['AZURE_SUBSCRIPTION_ID'] -ine $SubscriptionId) -or
    ($env:AZURE_SUBSCRIPTION_ID -and $ambientValues['AZURE_SUBSCRIPTION_ID'] -ine $env:AZURE_SUBSCRIPTION_ID) -or
    ($TenantId -and $ambientValues['AZURE_TENANT_ID'] -ine $TenantId) -or
    ($env:AZURE_TENANT_ID -and $ambientValues['AZURE_TENANT_ID'] -ine $env:AZURE_TENANT_ID)) {
  throw 'The process Azure target differs from the selected azd environment.'
}

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreProvision.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-Helpers.psm1') -Force

if (-not $SubscriptionId) { $SubscriptionId = [string]$ambientValues['AZURE_SUBSCRIPTION_ID'] }
if (-not $TenantId) { $TenantId = [string]$ambientValues['AZURE_TENANT_ID'] }
if ([string]::IsNullOrWhiteSpace($TenantId)) { throw 'The selected azd environment must specify AZURE_TENANT_ID.' }
Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
$selectedValues = Read-MaesterAzdEnvironmentValues -EnvironmentName $EnvironmentName -AzdArguments @('env', 'get-values', '-e', $EnvironmentName, '--output', 'json') `
  -FailureMessage 'Could not verify the selected azd environment before the preprovision wizard.'
if (-not $SubscriptionId -or $selectedValues['AZURE_SUBSCRIPTION_ID'] -ine $SubscriptionId -or
    $selectedValues['AZURE_TENANT_ID'] -ine $TenantId) {
  throw 'The selected azd environment differs from the verified Azure target.'
}
Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId | Out-Null

$location = $env:AZURE_LOCATION

function Invoke-MaesterSelectedPreprovisionWizard {
  Invoke-MaesterPreProvision -SolutionName 'automation-account' -SubscriptionId $SubscriptionId `
    -TenantId $TenantId -Location $location | Out-Host
  Assert-MaesterAzdEnvironmentContext -EnvironmentName $EnvironmentName | Out-Null
  $values = Read-MaesterAzdEnvironmentValues -EnvironmentName $EnvironmentName -AzdArguments @('env', 'get-values', '-e', $EnvironmentName, '--output', 'json') `
    -FailureMessage 'Could not verify the selected azd environment after the preprovision wizard.'
  if ($values['AZURE_SUBSCRIPTION_ID'] -ine $SubscriptionId -or
      ($env:AZURE_SUBSCRIPTION_ID -and $values['AZURE_SUBSCRIPTION_ID'] -ine $env:AZURE_SUBSCRIPTION_ID) -or
      ($env:AZURE_TENANT_ID -and $values['AZURE_TENANT_ID'] -ine $env:AZURE_TENANT_ID) -or
      ($TenantId -and $values['AZURE_TENANT_ID'] -ine $TenantId)) {
    throw 'The preprovision wizard selected a different Azure target or the selected azd environment could not be verified.'
  }
  return $values
}

$rgName = [string]$selectedValues['AZURE_RESOURCE_GROUP']
if ([string]::IsNullOrWhiteSpace($rgName)) {
  # Match the vendored wizard's Get-LocationOrDefault and resource-group
  # naming rule before invoking its metadata writes. Pass this same location
  # to the wizard, then verify the resulting group before allowing ARM writes.
  if ([string]::IsNullOrWhiteSpace($location)) { $location = 'eastus2' }
  $normalizedLocation = ($location -replace '\s+', '').ToLower()
  $rgName = "rg-$($EnvironmentName.ToLower())-$normalizedLocation"
}
if ([string]::IsNullOrWhiteSpace($location)) { $location = [string]$selectedValues['AZURE_LOCATION'] }
$aaName = "aa-$($EnvironmentName.ToLower())"
$runtimeEnvironmentName = Resolve-MaesterRuntimeEnvironmentName -EnvironmentValues $selectedValues
$expectedSolutionTag = Resolve-MaesterPreservationSolutionTag -EnvironmentValues $selectedValues -SubscriptionId $SubscriptionId `
  -ResourceGroupName $rgName -EnvironmentName $EnvironmentName
$explicitSolutionTag = Resolve-MaesterUpgradeControlValue -EnvironmentValues $selectedValues -Name 'AUTOMATION_ADOPT_SOLUTION_TAG'
$solutionTagComparer = if (-not [string]::IsNullOrEmpty($explicitSolutionTag)) { [StringComparer]::Ordinal } else { [StringComparer]::OrdinalIgnoreCase }

$priorOwnership = @(@('AUTOMATION_OWNED_ACCOUNT_ID', 'AUTOMATION_OWNED_PRINCIPAL_ID', 'AUTOMATION_OWNED_JOB_SCHEDULE_ID',
  'AUTOMATION_ADOPT_ACCOUNT_ID', 'AUTOMATION_ADOPT_PRINCIPAL_ID', 'AUTOMATION_ADOPT_JOB_SCHEDULE_ID') |
  Where-Object { -not [string]::IsNullOrWhiteSpace([string]$selectedValues[$_]) })
$resourceGroupExists = $false
if (-not [string]::IsNullOrWhiteSpace($rgName)) {
  $existsResult = & az group exists --name $rgName --subscription $SubscriptionId -o tsv
  if ($LASTEXITCODE -ne 0 -or [string]$existsResult -notin @('true', 'false')) {
    throw 'Could not verify whether the target resource group exists.'
  }
  $resourceGroupExists = [string]$existsResult -eq 'true'
}
if (-not $resourceGroupExists -and $priorOwnership.Count -gt 0) {
  throw 'An Automation ownership receipt or adoption request exists, but its target resource group is absent.'
}
$expectedAccountId = if ($resourceGroupExists) {
  "/subscriptions/$SubscriptionId/resourceGroups/$rgName/providers/Microsoft.Automation/automationAccounts/$aaName"
} else { '' }

# Read the complete inventory before deciding whether an exact prior association can be reused.
$account = $null
$jobSchedules = @()
if ($resourceGroupExists) {
  $accountListUri = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$rgName/providers/Microsoft.Automation/automationAccounts?api-version=2023-11-01"
  $accountListJson = & az rest --method GET --uri $accountListUri --subscription $SubscriptionId -o json
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($accountListJson)) { throw 'Could not inspect Automation accounts in the target resource group.' }
  $accountList = $accountListJson | ConvertFrom-Json -ErrorAction Stop
  if ($null -eq $accountList.value -or $accountList.value -isnot [System.Collections.IList] -or
      ($accountList.PSObject.Properties['nextLink'] -and $accountList.nextLink)) {
    throw 'Automation account inventory was incomplete.'
  }
  $matchingAccounts = @($accountList.value | Where-Object { $_.name -ieq $aaName })
  if ($matchingAccounts.Count -gt 1) { throw 'Automation account inventory has duplicate target names.' }
}
if ($resourceGroupExists -and $matchingAccounts.Count -eq 1) {
  $accountJson = & az rest --method GET --uri "https://management.azure.com$expectedAccountId`?api-version=2023-11-01" --subscription $SubscriptionId -o json
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($accountJson)) { throw 'Could not inspect the exact Automation account.' }
  $account = $accountJson | ConvertFrom-Json -ErrorAction Stop
  if ($account.id -ine $expectedAccountId -or $account.name -ine $aaName -or
      $account.type -ine 'Microsoft.Automation/automationAccounts' -or
      -not $account.tags -or $account.tags.workload -ine 'maester' -or
      -not $solutionTagComparer.Equals([string]$account.tags.solution, $expectedSolutionTag) -or
      $account.tags.environment -ine $EnvironmentName -or $account.tags.managedBy -ine 'azd') {
    throw 'The exact Automation account does not match the template deployment target.'
  }
  $schedulesUri = "https://management.azure.com$expectedAccountId/jobSchedules?api-version=2023-11-01"
  $schedulesJson = & az rest --method GET --uri $schedulesUri --subscription $SubscriptionId -o json
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($schedulesJson)) { throw 'Could not inspect live Automation jobSchedules.' }
  $schedulesResponse = $schedulesJson | ConvertFrom-Json -ErrorAction Stop
  if ($null -eq $schedulesResponse.value -or $schedulesResponse.value -isnot [System.Collections.IList] -or
      ($schedulesResponse.PSObject.Properties['nextLink'] -and $schedulesResponse.nextLink)) {
    throw 'Automation jobSchedule inventory was incomplete.'
  }
  $jobSchedules = @($schedulesResponse.value)
}

$ownership = if ($resourceGroupExists) {
  Resolve-MaesterJobScheduleOwnership -ExpectedAccountId $expectedAccountId -Account $account -JobSchedules $jobSchedules `
    -ReceiptAccountId ([string]$selectedValues['AUTOMATION_OWNED_ACCOUNT_ID']) `
    -ReceiptPrincipalId ([string]$selectedValues['AUTOMATION_OWNED_PRINCIPAL_ID']) `
    -ReceiptJobScheduleId ([string]$selectedValues['AUTOMATION_OWNED_JOB_SCHEDULE_ID']) `
    -AdoptAccountId ([string]$selectedValues['AUTOMATION_ADOPT_ACCOUNT_ID']) `
    -AdoptPrincipalId ([string]$selectedValues['AUTOMATION_ADOPT_PRINCIPAL_ID']) `
    -AdoptJobScheduleId ([string]$selectedValues['AUTOMATION_ADOPT_JOB_SCHEDULE_ID'])
} else {
  [pscustomobject]@{ JobScheduleId = [guid]::NewGuid().ToString(); OwnedJobScheduleId = '' }
}

# Existing/fresh decisions are refreshed from Azure on every provision. Never trust
# a persisted omission flag after a failed or interrupted deployment.
foreach ($controlName in @('AUTOMATION_UPGRADE_PRESERVE_ACCESS', 'AUTOMATION_EXISTING_RESOURCES', 'AUTOMATION_VALIDATE_RUNBOOK_ON_PROVISION', 'AUTOMATION_MIGRATE_MAESTER_300')) {
  $processValue = [Environment]::GetEnvironmentVariable($controlName)
  $selectedValue = [string]$selectedValues[$controlName]
  if (-not [string]::IsNullOrWhiteSpace($processValue) -and -not [string]::IsNullOrWhiteSpace($selectedValue) -and
      (Get-MaesterUpgradeBoolean -Value $processValue -Name $controlName) -ne (Get-MaesterUpgradeBoolean -Value $selectedValue -Name $controlName)) {
    throw "The process $controlName differs from the selected azd environment."
  }
}
$preserveUpgradeAccess = Get-MaesterUpgradeBoolean -Name 'AUTOMATION_UPGRADE_PRESERVE_ACCESS' `
  -Value $(if ($selectedValues['AUTOMATION_UPGRADE_PRESERVE_ACCESS']) { [string]$selectedValues['AUTOMATION_UPGRADE_PRESERVE_ACCESS'] } else { [string]$env:AUTOMATION_UPGRADE_PRESERVE_ACCESS })
$allowMaester300Migration = Get-MaesterUpgradeBoolean -Name 'AUTOMATION_MIGRATE_MAESTER_300' `
  -Value $(if ($selectedValues['AUTOMATION_MIGRATE_MAESTER_300']) { [string]$selectedValues['AUTOMATION_MIGRATE_MAESTER_300'] } else { [string]$env:AUTOMATION_MIGRATE_MAESTER_300 })
$validationControl = if ($selectedValues['AUTOMATION_VALIDATE_RUNBOOK_ON_PROVISION']) {
  [string]$selectedValues['AUTOMATION_VALIDATE_RUNBOOK_ON_PROVISION']
} else { [string]$env:AUTOMATION_VALIDATE_RUNBOOK_ON_PROVISION }
Get-MaesterUpgradeBoolean -Name 'AUTOMATION_VALIDATE_RUNBOOK_ON_PROVISION' -Value $validationControl -Default $true | Out-Null

$schedules = @()
$runbooks = @()
$variables = @()
$runbooks2024 = @()
$runtimeEnvironments = @()
$targetRuntimePackages = @()
$publishedContent = ''
$publishedHash = ''
$localContent = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MaesterAutomationRunbook.ps1') -Raw
if ($account) {
  if (-not $ownership.OwnedJobScheduleId) {
    throw 'An existing Automation account has no verified live association; reconcile it before provisioning.'
  }
  foreach ($kind in @('schedules', 'runbooks', 'variables')) {
    $inventoryJson = & az rest --method GET --uri "https://management.azure.com$expectedAccountId/$kind`?api-version=2023-11-01" --subscription $SubscriptionId -o json
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($inventoryJson)) { throw "Could not inspect live Automation $kind." }
    $inventory = $inventoryJson | ConvertFrom-Json -ErrorAction Stop
    Assert-MaesterCompleteInventory -Response $inventory -Name $kind
    if ($kind -eq 'schedules') { $schedules = @($inventory.value) }
    elseif ($kind -eq 'runbooks') { $runbooks = @($inventory.value) }
    else { $variables = @($inventory.value) }
  }
}
$verifiedResources = Assert-MaesterExistingAutomationResources -ExpectedAccountId $expectedAccountId `
  -Account $account -JobSchedules $jobSchedules -Schedules $schedules -Runbooks $runbooks `
  -Ownership $ownership -RequireExisting:$preserveUpgradeAccess

if ($account) {
  # Inspect runtime-capable runbooks, runtimeEnvironments, target runtime packages,
  # and raw published runbook bytes before ARM writes in ALL modes (normal and preservation).
  $runbooks2024Json = & az rest --method GET --uri "https://management.azure.com$expectedAccountId/runbooks?api-version=2024-10-23" --subscription $SubscriptionId -o json
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($runbooks2024Json)) { throw 'Could not inspect live Automation runbook runtime bindings.' }
  $runbooks2024Inventory = $runbooks2024Json | ConvertFrom-Json -ErrorAction Stop
  Assert-MaesterCompleteInventory -Response $runbooks2024Inventory -Name 'runbooks'
  $runbooks2024 = @($runbooks2024Inventory.value)

  $runtimesJson = & az rest --method GET --uri "https://management.azure.com$expectedAccountId/runtimeEnvironments?api-version=2024-10-23" --subscription $SubscriptionId -o json
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($runtimesJson)) { throw 'Could not inspect live Automation runtime environments.' }
  $runtimesInventory = $runtimesJson | ConvertFrom-Json -ErrorAction Stop
  Assert-MaesterCompleteInventory -Response $runtimesInventory -Name 'runtimeEnvironments'
  $runtimeEnvironments = @($runtimesInventory.value)

  $targetRuntimeExists = @($runtimeEnvironments | Where-Object {
    $null -ne $_ -and $_.PSObject.Properties['name'] -and [string]$_.name -ieq $runtimeEnvironmentName
  }).Count -gt 0
  if ($targetRuntimeExists) {
    $escapedRuntime = [uri]::EscapeDataString($runtimeEnvironmentName)
    $packagesJson = & az rest --method GET --uri "https://management.azure.com$expectedAccountId/runtimeEnvironments/$escapedRuntime/packages?api-version=2024-10-23" --subscription $SubscriptionId -o json
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($packagesJson)) { throw "Could not inspect packages in target runtime environment '$runtimeEnvironmentName'." }
    $packagesInventory = $packagesJson | ConvertFrom-Json -ErrorAction Stop
    Assert-MaesterCompleteInventory -Response $packagesInventory -Name 'packages'
    $targetRuntimePackages = @($packagesInventory.value)
  }

  $publishedContentPath = [IO.Path]::GetTempFileName()
  try {
    & az rest --method GET --uri "https://management.azure.com$expectedAccountId/runbooks/maester-runbook/content?api-version=2024-10-23" --subscription $SubscriptionId --output-file $publishedContentPath -o none
    if ($LASTEXITCODE -ne 0 -or (Get-Item -LiteralPath $publishedContentPath).Length -eq 0) {
      throw 'Could not verify the existing published runbook content before upgrade.'
    }
    $publishedContent = Get-Content -LiteralPath $publishedContentPath -Raw -Encoding utf8
    $normalizedPublished = $publishedContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
    $normalizedLocal = $localContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
    $publishedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($normalizedPublished)))
    $localHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($normalizedLocal)))
    Write-Host "Published/local normalized runbook SHA-256 before upgrade: $publishedHash / $localHash"
    if ($normalizedPublished -cne $normalizedLocal) {
      $publicationBlocker = Get-MaesterScheduledPublicationBlocker
      if ($preserveUpgradeAccess) {
        throw "Runtime-only upgrade requires matching published/local runbook content. $publicationBlocker"
      }
      # An existing account reaches this point only with a verified jobSchedule.
      throw $publicationBlocker
    }
  }
  finally { Remove-Item -LiteralPath $publishedContentPath -Force -ErrorAction SilentlyContinue }
}

$wizardValues = Invoke-MaesterSelectedPreprovisionWizard
if ($wizardValues['AZURE_RESOURCE_GROUP'] -ine $rgName -or
    ($selectedValues['AZURE_TENANT_ID'] -and $wizardValues['AZURE_TENANT_ID'] -ine $selectedValues['AZURE_TENANT_ID'])) {
  throw 'The preprovision wizard changed the verified deployment target.'
}
$selectedValues = $wizardValues
if (-not $location) { $location = [string]$selectedValues['AZURE_LOCATION'] }

Assert-Maester300UpgradeCompatibility `
  -EnvironmentValues $selectedValues `
  -RuntimeEnvironmentName $runtimeEnvironmentName `
  -HasExistingAccount:($null -ne $account) `
  -PreserveUpgradeAccess:$preserveUpgradeAccess `
  -AllowMaester300Migration:$allowMaester300Migration `
  -JobSchedules $jobSchedules `
  -Variables $variables `
  -Runbooks $runbooks2024 `
  -RuntimeEnvironments $runtimeEnvironments `
  -TargetRuntimePackages $targetRuntimePackages `
  -PublishedContent $publishedContent `
  -LocalContent $localContent `
  -Stage 'preprovision'

if ($preserveUpgradeAccess) {
  # The bounded mode leaves non-runtime infrastructure untouched. Its existing
  # outputs must still resolve to the exact deployed resources before ARM runs.
  $getExactResource = {
    param($path)
    $json = & az rest --method GET --uri "https://management.azure.com$path" --subscription $SubscriptionId -o json
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($json)) { throw 'Could not verify an existing deployment target for runtime-only upgrade.' }
    $json | ConvertFrom-Json -ErrorAction Stop
  }
  Resolve-MaesterDeploymentTargets -EnvironmentValues $selectedValues -SubscriptionId $SubscriptionId `
    -ResourceGroupName $rgName -EnvironmentName $EnvironmentName -SolutionName 'automation-account' -GetResource $getExactResource | Out-Null
  $verifiedAccount = Resolve-MaesterMainDeploymentTarget -EnvironmentValues $selectedValues `
    -NameOutput 'automationAccountName' -PrincipalOutput 'automationPrincipalId' `
    -ProviderType 'Microsoft.Automation/automationAccounts' -ApiVersion '2023-11-01' `
    -SubscriptionId $SubscriptionId -ResourceGroupName $rgName -EnvironmentName $EnvironmentName `
    -SolutionName 'automation-account' -GetResource $getExactResource
  if ($verifiedAccount.id -ine $expectedAccountId -or $verifiedAccount.identity.principalId -ine $account.identity.principalId) {
    throw 'The runtime-only upgrade target differs from the verified Automation ownership binding.'
  }
  if ((Get-MaesterUpgradeBoolean -Name 'INCLUDE_WEB_APP' -Value ([string]$selectedValues['INCLUDE_WEB_APP'])) -ne
      (Get-MaesterUpgradeBoolean -Name 'WEB_APP_ENABLED' -Value ([string]$selectedValues['WEB_APP_ENABLED']))) {
    throw 'Runtime-only upgrade cannot change the existing Web App deployment mode.'
  }
  Write-Host 'Verified runtime-only upgrade: non-runtime infrastructure and access configuration will remain untouched.'
}

if ($ownership.OwnedJobScheduleId) {
  Write-Host "Verified existing template jobSchedule '$($ownership.OwnedJobScheduleId)'; its linkage and resource lock remain intact."
}
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_JOB_SCHEDULE_ID' -Value $ownership.JobScheduleId
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_RUNTIME_ENVIRONMENT_NAME' -Value $runtimeEnvironmentName
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_EXISTING_RESOURCES' -Value $verifiedResources.Existing.ToString().ToLowerInvariant()
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_UPGRADE_PRESERVE_ACCESS' -Value $preserveUpgradeAccess.ToString().ToLowerInvariant()
if (-not [string]::IsNullOrWhiteSpace($publishedHash)) {
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'AUTOMATION_PREFLIGHT_RUNBOOK_SHA256' -Value $publishedHash
}
# Runtime-only upgrades never create an Automation account or consume account quota.
if ($preserveUpgradeAccess) {
  Write-Host 'Skipping account-creation quota check for verified runtime-only upgrade.'
}
elseif ($location) {
  Write-Host "Checking Automation Account quota in region '$location'..."
  $count = Get-MaesterAutomationAccountCount -SubscriptionId $SubscriptionId -Location $location
  if ($count -ge 10) {
    Write-Warning "There are already $count Automation Accounts in region '$location'. The published Enterprise/CSP default is 10. Verify your actual quota before provisioning."
  }
  elseif ($count -ge 2) {
    Write-Warning "There are already $count Automation Accounts in region '$location'. The published Pay-as-you-go/MSDN default is 2 (10 for Enterprise/CSP). Verify your actual quota before provisioning."
  }
  Write-Host "  Found $count existing Automation Account(s) in '$location'."
}
else {
  Write-Warning 'AZURE_LOCATION not set. Skipping Automation Account quota check.'
}
