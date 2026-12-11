#Requires -Version 7.6
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-Helpers.psm1') -Force

$selected = Get-AzdEnvironmentValues -EnvironmentName $env:AZURE_ENV_NAME
$subscriptionId = [string]$selected['AZURE_SUBSCRIPTION_ID']
$tenantId = [string]$selected['AZURE_TENANT_ID']
$resourceGroup = [string]$selected['AZURE_RESOURCE_GROUP']
if ([string]::IsNullOrWhiteSpace([string]$selected['AZURE_ENV_NAME']) -or
    [string]::IsNullOrWhiteSpace($subscriptionId) -or [string]::IsNullOrWhiteSpace($tenantId) -or
    [string]::IsNullOrWhiteSpace($resourceGroup)) {
  throw 'The selected azd environment must specify the expected subscription, tenant, and resource group before cleanup.'
}
if (($env:AZURE_ENV_NAME -and $selected['AZURE_ENV_NAME'] -ine $env:AZURE_ENV_NAME) -or
    ($env:AZURE_SUBSCRIPTION_ID -and $subscriptionId -ine $env:AZURE_SUBSCRIPTION_ID) -or
    ($env:AZURE_TENANT_ID -and $tenantId -ine $env:AZURE_TENANT_ID) -or
    ($env:AZURE_RESOURCE_GROUP -and $resourceGroup -ine $env:AZURE_RESOURCE_GROUP)) {
  throw 'The process Azure target differs from the selected azd environment for cleanup.'
}
Get-AzCliSubscriptionContext -SubscriptionId $subscriptionId -TenantId $tenantId | Out-Null
if (-not [string]::IsNullOrWhiteSpace([string]$selected['EXO_SERVICE_PRINCIPAL_DISPLAY_NAME'])) {
  throw 'The legacy Exchange RBAC cleanup has no tenant-bound sign-in path. Resolve the recorded Exchange ownership with the designated operator before retrying.'
}

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreDownCleanup.psm1') -Force

Invoke-MaesterStandardPreDownCleanup -ManagedIdentityPrincipalEnvName 'AUTOMATION_MI_PRINCIPAL_ID' -SelectedEnvironmentValues $selected
