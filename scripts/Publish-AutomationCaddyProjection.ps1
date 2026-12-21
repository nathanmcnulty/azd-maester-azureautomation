#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][guid]$SubscriptionId,
  [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z')][string]$EnvironmentName,
  [Parameter(Mandatory)][ValidatePattern('\A[a-zA-Z0-9._()-]{1,90}\z')][string]$ResourceGroupName,
  [Parameter(Mandatory)][string]$StorageAccountResourceId,
  [Parameter(Mandatory)][string]$ReportPath,
  [Parameter(Mandatory)][string]$TemplatePath,
  [Parameter(Mandatory)][guid]$RunId,
  [Parameter(Mandatory)][DateTimeOffset]$RunStartedAtUtc
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$storageIdPattern = "\A/subscriptions/$SubscriptionId/resourceGroups/$([regex]::Escape($ResourceGroupName))/providers/Microsoft\.Storage/storageAccounts/(?<account>[a-z0-9]{3,24})\z"
$target = [regex]::Match($StorageAccountResourceId, $storageIdPattern)
if ($TenantId -eq [guid]::Empty -or $SubscriptionId -eq [guid]::Empty -or $RunId -eq [guid]::Empty -or
    -not $target.Success) {
  throw 'The approved Automation Caddy projection target is invalid.'
}
$accountName = $target.Groups['account'].Value
$container = 'viewer-projection'

$context = Get-AzContext -ErrorAction Stop
if ($null -eq $context -or $context.Account.Type -cne 'ManagedService' -or
    $context.Tenant.Id -ne $TenantId.ToString() -or $context.Subscription.Id -ne $SubscriptionId.ToString() -or
    $context.Environment.Name -cne 'AzureCloud') {
  throw 'Caddy publication requires the selected AzureCloud managed-identity context.'
}

$tenant = $TenantId.ToString()
$readToken = {
  param($Token, [string]$ExpectedTenant)
  if ($Token.TenantId -ne $ExpectedTenant -or $Token.Token -isnot [securestring]) {
    throw 'The managed-identity token did not match the selected tenant.'
  }
  ConvertFrom-SecureString -SecureString $Token.Token -AsPlainText
}

$armToken = Get-AzAccessToken -ResourceUrl 'https://management.azure.com/' -TenantId $tenant -DefaultProfile $context -AsSecureString -ErrorAction Stop
$armHeaders = @{ Authorization = 'Bearer ' + (& $readToken $armToken $tenant) }
$selection = Invoke-RestMethod -Method Get -Uri "https://management.azure.com/subscriptions/$($SubscriptionId)?api-version=2022-12-01" -Headers $armHeaders -MaximumRedirection 0
if ($selection.subscriptionId -ne $SubscriptionId.ToString() -or $selection.tenantId -ne $tenant -or $selection.state -cne 'Enabled') {
  throw 'The Caddy projection subscription did not match the approved Enabled target.'
}

$storage = Invoke-RestMethod -Method Get -Uri "https://management.azure.com$($StorageAccountResourceId)?api-version=2023-05-01" -Headers $armHeaders -MaximumRedirection 0
if ($storage.id -ine $StorageAccountResourceId -or $storage.name -cne $accountName -or
    $storage.tags.workload -cne 'maester' -or $storage.tags.solution -cne 'automation-account' -or
    $storage.tags.environment -cne $EnvironmentName.ToLowerInvariant() -or
    $storage.properties.allowSharedKeyAccess -isnot [bool] -or $storage.properties.allowSharedKeyAccess -or
    $storage.properties.allowBlobPublicAccess -isnot [bool] -or $storage.properties.allowBlobPublicAccess) {
  throw 'The exact Automation storage account must disable Shared Key and public blob access.'
}
$containerId = "$StorageAccountResourceId/blobServices/default/containers/$container"
$projection = Invoke-RestMethod -Method Get -Uri "https://management.azure.com$($containerId)?api-version=2023-05-01" -Headers $armHeaders -MaximumRedirection 0
if ($projection.id -ine $containerId -or $projection.properties.publicAccess -cne 'None') {
  throw 'The exact Caddy projection container must be private.'
}

$component = Join-Path $PSScriptRoot '../viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerProjection.psm1'
Import-Module $component -ErrorAction Stop
$storageToken = {
  $token = Az.Accounts\Get-AzAccessToken -ResourceUrl 'https://storage.azure.com/' -TenantId $tenant -DefaultProfile $context -AsSecureString -ErrorAction Stop
  & $readToken $token $tenant
}.GetNewClosure()
$store = New-MaesterAzureBlobProjectionStore -AccountName $accountName -ContainerName $container -TokenProvider $storageToken
$publication = @{
  HtmlBytes = [IO.File]::ReadAllBytes($ReportPath)
  TemplateBytes = [IO.File]::ReadAllBytes($TemplatePath)
  TenantId = $tenant
  Environment = $EnvironmentName
  RunId = $RunId.ToString()
  RunStartedAtUtc = $RunStartedAtUtc
  Store = $store
}
Publish-MaesterViewerProjection @publication
