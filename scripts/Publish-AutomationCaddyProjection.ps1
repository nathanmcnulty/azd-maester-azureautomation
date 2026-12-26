#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][guid]$SubscriptionId,
  [Parameter(Mandatory)][guid]$ExpectedPublisherPrincipalId,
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
    $ExpectedPublisherPrincipalId -eq [guid]::Empty -or -not $target.Success) {
  throw 'The approved Automation Caddy projection target is invalid.'
}
$accountName = $target.Groups['account'].Value
$container = 'viewer-projection'

function Test-OrdinalScalar {
  param($Actual, [string]$Expected, [switch]$IgnoreCase)
  $comparison = if ($IgnoreCase) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  $Actual -is [string] -and [string]::Equals($Actual, $Expected, $comparison)
}

function ConvertFrom-PublisherObject {
  param([string]$Json)
  $document = [Text.Json.JsonDocument]::Parse($Json)
  try {
    if ($document.RootElement.ValueKind -ne [Text.Json.JsonValueKind]::Object) { throw 'Expected a single object.' }
    $pending = [Collections.Generic.Stack[Text.Json.JsonElement]]::new()
    $pending.Push($document.RootElement)
    while ($pending.Count) {
      $element = $pending.Pop()
      if ($element.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
        $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($property in $element.EnumerateObject()) {
          if (-not $keys.Add($property.Name)) { throw 'Duplicate JSON member.' }
          $pending.Push($property.Value)
        }
      }
      elseif ($element.ValueKind -eq [Text.Json.JsonValueKind]::Array) {
        foreach ($member in $element.EnumerateArray()) { $pending.Push($member) }
      }
    }
  }
  finally { $document.Dispose() }
  ConvertFrom-Json -InputObject $Json -AsHashtable -NoEnumerate -ErrorAction Stop
}

function Confirm-PublisherToken {
  param($Token, [string[]]$Audiences)
  if ($Token -is [array] -or -not (Test-OrdinalScalar $Token.TenantId $tenant -IgnoreCase) -or
      $Token.Token -isnot [securestring]) { throw 'The token did not match the approved Automation publisher.' }
  # Az.Accounts supplies the token. This is a local binding check; Azure validates
  # the credential on the request.
  try {
    $plain = ConvertFrom-SecureString -SecureString $Token.Token -AsPlainText
    $segments = $plain.Split('.')
    if ($segments.Length -ne 3 -or $segments[1] -cnotmatch '\A[A-Za-z0-9_-]{1,16384}\z') { throw 'shape' }
    $payload = $segments[1].Replace('-','+').Replace('_','/')
    $payload = $payload.PadRight($payload.Length + ((4 - ($payload.Length % 4)) % 4), '=')
    $claims = ConvertFrom-PublisherObject ([Text.UTF8Encoding]::new($false,$true).GetString([Convert]::FromBase64String($payload)))
    if ($claims -isnot [Collections.IDictionary] -or -not (Test-OrdinalScalar $claims['oid'] $principal -IgnoreCase) -or
        -not (Test-OrdinalScalar $claims['tid'] $tenant -IgnoreCase) -or
        $claims['aud'] -isnot [string] -or [array]::IndexOf($Audiences, $claims['aud']) -lt 0) { throw 'claims' }
  }
  catch { throw 'The token did not match the approved Automation publisher.' }
}

$context = Get-AzContext -ErrorAction Stop
$tenant = $TenantId.ToString()
$principal = $ExpectedPublisherPrincipalId.ToString()
if ($null -eq $context -or $context -is [array] -or -not (Test-OrdinalScalar $context.Account.Type 'ManagedService') -or
    -not (Test-OrdinalScalar $context.Tenant.Id $tenant -IgnoreCase) -or
    -not (Test-OrdinalScalar $context.Subscription.Id $SubscriptionId.ToString() -IgnoreCase) -or
    -not (Test-OrdinalScalar $context.Environment.Name 'AzureCloud')) {
  throw 'Caddy publication requires the selected AzureCloud managed-identity context.'
}

$armToken = Get-AzAccessToken -ResourceUrl 'https://management.azure.com/' -TenantId $tenant -DefaultProfile $context -AsSecureString -ErrorAction Stop
Confirm-PublisherToken $armToken @('https://management.azure.com/', 'https://management.azure.com', 'https://management.core.windows.net/')
$armHeaders = @{ Authorization = 'Bearer ' + (ConvertFrom-SecureString -SecureString $armToken.Token -AsPlainText) }
$accountId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/aa-$($EnvironmentName.ToLowerInvariant())"
$variableId = "$accountId/variables/StorageAccountName"
$containerId = "$StorageAccountResourceId/blobServices/default/containers/$container"

function Read-PublisherArm {
  param([string]$Path)
  $response = Invoke-WebRequest -Method Get -Uri "https://management.azure.com$Path" -Headers $armHeaders -MaximumRedirection 0
  try {
    if ($response.StatusCode -ne 200 -or $response.Content -isnot [string]) { throw 'Invalid response.' }
    ConvertFrom-PublisherObject $response.Content
  }
  catch { throw 'The publisher ARM response must be an unambiguous JSON object.' }
}

function Assert-PublisherBinding {
  $subscriptionIdPath = "/subscriptions/$SubscriptionId"
  $selection = Read-PublisherArm "${subscriptionIdPath}?api-version=2022-12-01"
  if (-not (Test-OrdinalScalar $selection.id $subscriptionIdPath -IgnoreCase) -or
      -not (Test-OrdinalScalar $selection.subscriptionId $SubscriptionId.ToString() -IgnoreCase) -or
      -not (Test-OrdinalScalar $selection.tenantId $tenant -IgnoreCase) -or
      -not (Test-OrdinalScalar $selection.state 'Enabled')) {
    throw 'The Caddy projection subscription did not match the approved Enabled target.'
  }

  $publisher = Read-PublisherArm "${accountId}?api-version=2024-10-23"
  if (-not (Test-OrdinalScalar $publisher.id $accountId -IgnoreCase) -or
      (-not (Test-OrdinalScalar $publisher.identity.type 'SystemAssigned') -and
       -not (Test-OrdinalScalar $publisher.identity.type 'SystemAssigned, UserAssigned')) -or
      -not (Test-OrdinalScalar $publisher.identity.principalId $principal -IgnoreCase) -or
      -not (Test-OrdinalScalar $publisher.identity.tenantId $tenant -IgnoreCase)) {
    throw 'The exact Automation publisher account identity did not match.'
  }

  $variable = Read-PublisherArm "${variableId}?api-version=2023-11-01"
  $boundStorage = $null
  if ($variable.properties.isEncrypted -is [bool] -and -not $variable.properties.isEncrypted -and
      $variable.properties.value -is [string]) {
    try { $boundStorage = ConvertFrom-Json -InputObject $variable.properties.value -NoEnumerate -ErrorAction Stop }
    catch { throw 'The Automation publisher must have a literal StorageAccountName matching the selected account.' }
  }
  if (-not (Test-OrdinalScalar $variable.id $variableId -IgnoreCase) -or
      -not (Test-OrdinalScalar $boundStorage $accountName)) {
    throw 'The Automation publisher must have a literal StorageAccountName matching the selected account.'
  }

  $storage = Read-PublisherArm "${StorageAccountResourceId}?api-version=2023-05-01"
  if (-not (Test-OrdinalScalar $storage.id $StorageAccountResourceId -IgnoreCase) -or
      -not (Test-OrdinalScalar $storage.name $accountName) -or
      -not (Test-OrdinalScalar $storage.tags.workload 'maester') -or
      -not (Test-OrdinalScalar $storage.tags.solution 'automation-account') -or
      -not (Test-OrdinalScalar $storage.tags.environment $EnvironmentName.ToLowerInvariant()) -or
      $storage.properties.allowSharedKeyAccess -isnot [bool] -or $storage.properties.allowSharedKeyAccess -or
      $storage.properties.allowBlobPublicAccess -isnot [bool] -or $storage.properties.allowBlobPublicAccess) {
    throw 'The exact Automation storage account must disable Shared Key and public blob access.'
  }
  $projection = Read-PublisherArm "${containerId}?api-version=2023-05-01"
  if (-not (Test-OrdinalScalar $projection.id $containerId -IgnoreCase) -or
      -not (Test-OrdinalScalar $projection.properties.publicAccess 'None')) {
    throw 'The exact Caddy projection container must be private.'
  }
}

Assert-PublisherBinding
$blobToken = Get-AzAccessToken -ResourceUrl 'https://storage.azure.com/' -TenantId $tenant -DefaultProfile $context -AsSecureString -ErrorAction Stop
Confirm-PublisherToken $blobToken @('https://storage.azure.com/', 'https://storage.azure.com')
# The pinned store expects SecureString and handles the short-lived conversion.
$storageToken = { $blobToken.Token }.GetNewClosure()
$component = Join-Path $PSScriptRoot '../viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerProjection.psm1'
Import-Module $component -ErrorAction Stop
Import-Module (Join-Path (Split-Path $component -Parent) 'Maester.ViewerContent.psm1') -ErrorAction Stop
$reportFile = Get-Item -LiteralPath $ReportPath -Force
$templateFile = Get-Item -LiteralPath $TemplatePath -Force
if ($reportFile -isnot [IO.FileInfo] -or $reportFile.LinkType -or $reportFile.Length -gt 20MB -or
    $templateFile -isnot [IO.FileInfo] -or $templateFile.LinkType -or $templateFile.Length -gt 8MB) {
  throw 'The Maester report or pinned template is not an ordinary bounded file.'
}
$templateBytes = [IO.File]::ReadAllBytes($templateFile.FullName)
$projection = ConvertTo-MaesterViewerReportProjection -ReportBytes ([IO.File]::ReadAllBytes($reportFile.FullName)) -TemplateBytes $templateBytes
$blobStore = New-MaesterAzureBlobProjectionStore -AccountName $accountName -ContainerName $container -TokenProvider $storageToken
$store = {
  param($Operation, $Key, $Bytes, $ContentType, $IfMatch, $IfNoneMatch, $MaximumBytes)
  if ($Operation -ceq 'Put') { Assert-PublisherBinding }
  & $blobStore @PSBoundParameters
}
$publication = @{
  HtmlBytes = $projection.HtmlBytes
  TemplateBytes = $templateBytes
  TenantId = $tenant
  Environment = $EnvironmentName
  RunId = $RunId.ToString()
  RunStartedAtUtc = $RunStartedAtUtc
  Store = $store
}
$receipt = Publish-MaesterViewerProjection @publication
Assert-PublisherBinding
$receipt
