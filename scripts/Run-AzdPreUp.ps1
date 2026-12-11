#Requires -Version 7.6
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-Helpers.psm1') -Force
$selected = Get-AzdEnvironmentValues -EnvironmentName $env:AZURE_ENV_NAME
if (-not $selected -or [string]::IsNullOrWhiteSpace([string]$selected['AZURE_ENV_NAME'])) {
  throw 'Could not read the selected azd environment for preup.'
}
if ($env:AZURE_ENV_NAME -and $env:AZURE_ENV_NAME -ine $selected['AZURE_ENV_NAME']) {
  throw 'The process AZURE_ENV_NAME differs from the selected azd environment.'
}
$resourceGroup = [string]$selected['AZURE_RESOURCE_GROUP']
if ([string]::IsNullOrWhiteSpace($resourceGroup) -and -not $env:AZURE_RESOURCE_GROUP) {
  return
}
foreach ($name in 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_RESOURCE_GROUP', 'AZURE_LOCATION') {
  $processValue = [Environment]::GetEnvironmentVariable($name)
  if ($processValue -and $processValue -ine $selected[$name]) {
    throw "The process $name differs from the selected azd environment."
  }
}
foreach ($name in 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_RESOURCE_GROUP') {
  if ([string]::IsNullOrWhiteSpace([string]$selected[$name])) {
    throw "The selected azd environment must specify $name before targeted preup."
  }
}

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreUp.psm1') -Force

Invoke-MaesterPreUp -SelectedEnvironmentValues $selected
