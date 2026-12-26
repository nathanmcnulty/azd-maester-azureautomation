#Requires -Version 7.6
param(
  [Parameter(Mandatory = $false)]
  [string]$StorageAccountName,

  [Parameter(Mandatory = $false)]
  [string]$WebAppName,

  [Parameter(Mandatory = $false)]
  [string]$WebAppResourceGroupName,

  [Parameter(Mandatory = $false)]
  [string]$MailRecipient,

  [Parameter(Mandatory = $false)]
  [string]$ExportContainer = 'archive',

  [Parameter(Mandatory = $false)]
  [string]$DashboardContainer = 'latest',

  [Parameter(Mandatory = $false)]
  [string]$ApprovedDriftValidationId,

  [string]$ApprovedCustomManifestSha256,

  # Boolean is supported by Automation job parameters; opt in explicitly.
  [Parameter(Mandatory = $false)]
  [bool]$RuntimeValidationOnly = $false,

  # The validation caller requests this separately from ordinary jobs.
  [string]$ValidationJobId,
  [bool]$RequireNoMail = $false
)

if ($RequireNoMail -or $PSBoundParameters.ContainsKey('ValidationJobId')) {
  if (-not $RequireNoMail -or $RuntimeValidationOnly -or
      $PSBoundParameters.ContainsKey('ApprovedCustomManifestSha256') -or
      $PSBoundParameters.ContainsKey('ApprovedDriftValidationId') -or
      $ValidationJobId -cnotmatch '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z') {
    throw 'assessment.validationCorrelationInvalid'
  }
  $assessmentStartedAt = [datetimeoffset]::UtcNow
}

# Also enforce at runtime: Automation hosts may not honor #Requires.
if ($PSVersionTable.PSVersion -lt [version]'7.6' -or $PSVersionTable.PSEdition -ne 'Core' -or
    [Environment]::Version.Major -lt 10) {
  throw ('The maintained runbook requires PowerShell 7.6+ Core on .NET 10+. Observed PowerShell={0}; PSEdition={1}; EnvironmentVersion={2}; EnvironmentVersionMajor={3}.' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition, [Environment]::Version, [Environment]::Version.Major)
}

# Azure Automation can share a process between runbook jobs. Keep the ordinary
# and approved paths under the same gate while they use process-wide settings.
$runtimeGateKey = [string]::Intern('AzdMaesterAutomationRunbookGate')
$domain = [AppDomain]::CurrentDomain
[Threading.Monitor]::Enter($runtimeGateKey)
try {
  $runtimeGate = $domain.GetData($runtimeGateKey)
  if ($null -eq $runtimeGate) {
    $runtimeGate = [Threading.SemaphoreSlim]::new(1, 1)
    $domain.SetData($runtimeGateKey, $runtimeGate)
  }
}
finally { [Threading.Monitor]::Exit($runtimeGateKey) }

$runtimeGateHeld = $false
$runtimeModulePath = $null
$runtimePathCaptured = $false
try {
  # A PowerShell invocation may resume on a different thread after running Maester.
  $runtimeGateHeld = $runtimeGate.Wait([timespan]::FromMinutes(5))
  if (-not $runtimeGateHeld) { throw 'drift.runtimeGateBusy' }
  $runtimeModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
  $runtimePathCaptured = $true

$ErrorActionPreference = 'Stop'
$ConfirmPreference = 'None'

if ($PSBoundParameters.ContainsKey('ApprovedCustomManifestSha256') -and
    $PSBoundParameters.ContainsKey('ApprovedDriftValidationId')) {
  throw 'assessment.conflictingApprovedInputs'
}

# The offline renderer replaces this one assignment in a private copy of the runbook.
$approvedCustomDefinition = $null
$approvedCustomRequested = $PSBoundParameters.ContainsKey('ApprovedCustomManifestSha256')
if ($approvedCustomRequested -ne [bool]$approvedCustomDefinition) {
  throw 'custom.explicitApprovalRequired'
}
if ($RuntimeValidationOnly -and $approvedCustomRequested) {
  throw 'custom.runtimeValidationConflict'
}
$approvedCustomPackage = $null
$approvedPrivateOutput = $null
$approvedPackageModule = $null
$verifiedModuleRoot = $null
$previousModulePath = $env:PSModulePath
try {
if ($approvedCustomRequested) {
  if ($ApprovedCustomManifestSha256 -cnotmatch '^[0-9a-f]{64}\z' -or
      $ApprovedCustomManifestSha256 -cne $approvedCustomDefinition.ManifestSha256) {
    throw 'custom.approvalOrRuntimeMismatch'
  }
  if ($approvedCustomDefinition.ManifestBase64.Length -gt 174764 -or
      $approvedCustomDefinition.ArchiveBase64.Length -gt 11184812) { throw 'custom.sizeLimit' }
  if ($env:MAESTER_FOLDER_DRIFT) { throw 'custom.ambientDriftNotAllowed' }
  $approvedPackageModule = New-Module -Name 'Maester.ApprovedAutomationCustom' -ScriptBlock $approvedCustomDefinition.Verifier
  Import-Module -ModuleInfo $approvedPackageModule -Prefix Approved
  $approvedCustomPackage = Read-ApprovedMaesterCustomPackageBytes `
    -ManifestBytes ([Convert]::FromBase64String($approvedCustomDefinition.ManifestBase64)) `
    -ArchiveBytes ([Convert]::FromBase64String($approvedCustomDefinition.ArchiveBase64)) `
    -ManifestSha256 $ApprovedCustomManifestSha256
  if ($approvedCustomPackage.Manifest.PermissionGaps.Count) { throw 'custom.unresolvedPermissions' }
  if ($StorageAccountName -and $StorageAccountName -cne $approvedCustomDefinition.StorageAccountName) {
    throw 'custom.approvedArchiveMismatch'
  }
  $StorageAccountName = $approvedCustomDefinition.StorageAccountName
}

# Azure Automation currently accepts a package contentLink with an incorrect
# contentHash. Verify the bytes again in the runbook before importing modules.
$runtimePackages = @{
  'Az.Accounts' = @{ Version = '5.5.5'; Sha256 = '53A3BEF479550D3557C324F4CDE9726724A56ED7A367A24ED2CA6630C3A0498F' }
  'Maester' = @{ Version = '3.0.0'; Sha256 = '56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10' }
  'Pester' = @{ Version = '6.3.0'; Sha256 = 'CB60972ACE947C6F4CA37B4D32FEF91B49BFC317BC3A66FDDF74D4193FC2A3A2' }
  'PackageManagement' = @{ Version = '1.4.8.1'; Sha256 = '7E1F8A75B6BC8A83D8ABFF79F6690FC1DFBD534FD3E5733D97E19BCB5954C13E' }
  'PowerShellGet' = @{ Version = '2.2.6'; Sha256 = 'B990E99A41892C9FB3F3B2BF7DEF0CA73324046DC898D9F3D4BDB432C44BD4FD' }
  'Microsoft.Graph.Authentication' = @{ Version = '2.42.0'; Sha256 = '25B730D422C9FD41E10543ED524794A16A501AD47D300DFBB8EA861C30F3B802' }
  'ExchangeOnlineManagement' = @{ Version = '3.11.1'; Sha256 = '0B412656B758D8EA57978AF3EA6CD28DB8443318C86CF52375545D4341E97591' }
  'MicrosoftTeams' = @{ Version = '8.1.0'; Sha256 = '78C5F73347A97B2E4810222E702F79B0FE6D5C8EC4F3B52B4B2891C70B445AB7' }
}

function Assert-LockedGraphRuntimeFiles {
  param([string]$ArchivePath, [string]$Root)

  $archive = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
  try {
    $expectedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $archive.Entries) {
      if (-not $entry.Name) { continue }
      if (-not $expectedPaths.Add($entry.FullName)) { throw 'drift.graphRuntimeCacheInventory' }
    }
    $paths = @(Get-Item -LiteralPath $Root -Force -ErrorAction Stop)
    $paths += @(Get-ChildItem -LiteralPath $Root -Recurse -Force -ErrorAction Stop)
    foreach ($path in $paths) {
      if ($path.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'drift.graphRuntimeCacheInventory' }
      if ($path.PSIsContainer) { continue }
      $relative = [IO.Path]::GetRelativePath($Root, $path.FullName).Replace([IO.Path]::DirectorySeparatorChar, '/')
      if (-not $expectedPaths.Remove($relative)) { throw 'drift.graphRuntimeCacheInventory' }
      $stream = $archive.GetEntry($relative).Open()
      try { $expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) }
      finally { $stream.Dispose() }
      if ((Get-FileHash -LiteralPath $path.FullName -Algorithm SHA256).Hash -cne $expectedHash) { throw 'drift.graphRuntimeCacheDigest' }
    }
    if ($expectedPaths.Count) { throw 'drift.graphRuntimeCacheInventory' }
  }
  finally { $archive.Dispose() }
}

function Import-LockedRuntimeModule {
  param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][hashtable]$PackageLock,
    [Parameter(Mandatory)][string]$DestinationRoot,
    [string]$PackageDirectory,
    [switch]$PassThru
  )

  if (-not $PackageLock.ContainsKey($Name)) { throw "Runtime package '$Name' is not locked." }
  $version = [string]$PackageLock[$Name].Version
  $expectedHash = [string]$PackageLock[$Name].Sha256
  if ($Name -notmatch '^[A-Za-z][A-Za-z0-9.-]*$' -or $version -notmatch '^\d+(\.\d+){1,3}$' -or
      $expectedHash -notmatch '^[A-Fa-f0-9]{64}$') { throw "Invalid runtime package lock for '$Name'." }

  # Graph keeps its assembly resolver for the lifetime of the sandbox.
  # Keep only the verified SDK code at a stable path across runbook jobs.
  $sharedKey = $null
  $existing = $false
  $importStarted = $false
  if ($Name -ceq 'Microsoft.Graph.Authentication' -and -not $PackageDirectory) {
    $sharedKey = "AzdMaesterGraphRuntime:${version}:$expectedHash"
    $cachedRuntime = [AppDomain]::CurrentDomain.GetData($sharedKey)
    if ($cachedRuntime) {
      if (-not $cachedRuntime.Ready) { throw 'drift.graphRuntimeCacheImportFailed' }
      $DestinationRoot = $cachedRuntime.Root
      $existing = $true
    }
    else {
      $DestinationRoot = [IO.Directory]::CreateTempSubdirectory('maester-verified-graph-').FullName
    }
  }

  $target = Join-Path (Join-Path $DestinationRoot $Name) $version
  try {
    if ($sharedKey -and -not $existing) {
      if ($IsWindows) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($sid)
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Set-Acl -LiteralPath $DestinationRoot -AclObject $acl -ErrorAction Stop
      }
      else {
        [IO.File]::SetUnixFileMode($DestinationRoot, [IO.UnixFileMode]448)
      }
    }
    $packagePath = if ($PackageDirectory) { Join-Path $PackageDirectory "$Name.$version.nupkg" }
      else { Join-Path $DestinationRoot "$Name.$version.nupkg" }
    if (-not $PackageDirectory -and -not $existing) {
      Invoke-WebRequest -Uri "https://www.powershellgallery.com/api/v2/package/$Name/$version" -OutFile $packagePath -ErrorAction Stop
    }
    if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) { throw "Locked runtime package '$Name/$version' is missing." }
    if ((Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash -ne $expectedHash) {
      throw "Locked runtime package '$Name/$version' failed SHA-256 verification."
    }
    if (-not $existing) {
      New-Item -ItemType Directory -Path $target -Force | Out-Null
      [IO.Compression.ZipFile]::ExtractToDirectory($packagePath, $target)
    }
    if ($sharedKey) {
      foreach ($itemPath in @($DestinationRoot, (Split-Path -Parent $target), $packagePath)) {
        if ((Get-Item -LiteralPath $itemPath -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) {
          throw 'drift.graphRuntimeCacheInventory'
        }
      }
      Assert-LockedGraphRuntimeFiles -ArchivePath $packagePath -Root $target
    }
    $manifest = Join-Path $target "$Name.psd1"
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw "Locked runtime package '$Name/$version' has no manifest." }
    $importStarted = $true
    if ($sharedKey -and -not $existing) {
      [AppDomain]::CurrentDomain.SetData($sharedKey, @{Root=$DestinationRoot; Ready=$false})
    }
    $imported = Import-Module -Name $manifest -Force -PassThru -ErrorAction Stop |
      Where-Object { $_.Name -eq $Name -and $_.ModuleBase -eq $target -and $_.Version -eq [version]$version }
    if (-not $imported) { throw "Locked runtime package '$Name/$version' was not imported from its verified path." }
  }
  catch {
    if ($sharedKey -and -not $existing -and -not $importStarted) {
      Remove-Item -LiteralPath $DestinationRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    elseif (-not $sharedKey -and (Test-Path -LiteralPath $target)) {
      Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    throw
  }
  if ($sharedKey) { [AppDomain]::CurrentDomain.SetData($sharedKey, @{Root=$DestinationRoot; Ready=$true}) }
  elseif (-not $PackageDirectory) { Remove-Item -LiteralPath $packagePath -Force }
  if ($PassThru) { $imported }
}

# The drift renderer fills only this definition marker in its separate runbook.
$approvedDriftDefinition = $null
if ($PSBoundParameters.ContainsKey('ApprovedDriftValidationId') -or $null -ne $approvedDriftDefinition) {
  if ($RuntimeValidationOnly) { throw 'drift.runtimeValidationConflict' }
  if ($null -eq $approvedDriftDefinition -or
      $ApprovedDriftValidationId -cne $approvedDriftDefinition.ValidationId) {
    throw 'drift.explicitApprovedRequestRequired'
  }
  $metadata = Get-Variable -Name PSPrivateMetadata -ValueOnly -ErrorAction SilentlyContinue
  $jobId = if ($metadata -and $metadata.JobId) { [string]$metadata.JobId.Guid } else { '' }
  if ($jobId -cne $approvedDriftDefinition.JobId) { throw 'drift.jobTargetMismatch' }

  $previousModulePath = $env:PSModulePath
  $private = [IO.Directory]::CreateTempSubdirectory('maester-approved-automation-job-').FullName
  try {
    if ($IsWindows) {
      $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $acl = [Security.AccessControl.DirectorySecurity]::new()
      $acl.SetOwner($sid)
      $acl.SetAccessRuleProtection($true, $false)
      $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
      Set-Acl -LiteralPath $private -AclObject $acl -ErrorAction Stop
    }
    else {
      [IO.File]::SetUnixFileMode($private, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
    }
    $driftModules = Join-Path $private 'runtime'
    $null = [IO.Directory]::CreateDirectory($driftModules)
    $env:PSModulePath = "$driftModules$([IO.Path]::PathSeparator)$previousModulePath"
    foreach ($name in @('Maester.DriftInputs.psm1','Maester.DriftRun.psm1','Maester.AutomationDrift.psm1','Maester.AutomationDriftJob.ps1')) {
      $encoded = $approvedDriftDefinition.Sources[$name]
      [IO.File]::WriteAllBytes((Join-Path $private $name), [Convert]::FromBase64String($encoded))
    }
    foreach ($name in @('Az.Accounts','Microsoft.Graph.Authentication','Pester','Maester')) {
      Import-LockedRuntimeModule -Name $name -PackageLock $runtimePackages -DestinationRoot $driftModules
    }
    Import-Module (Join-Path $private 'Maester.DriftRun.psm1') -Scope Local -ErrorAction Stop
    Import-Module (Join-Path $private 'Maester.AutomationDrift.psm1') -Scope Local -ErrorAction Stop
    . (Join-Path $private 'Maester.AutomationDriftJob.ps1')
    Invoke-VerifiedAutomationDriftJob -Definition $approvedDriftDefinition -JobId $jobId
  }
  finally {
    $env:PSModulePath = $previousModulePath
    foreach ($module in @(Get-Module | Where-Object { $_.Path -and $_.Path.StartsWith($private + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal) })) {
      Remove-Module -ModuleInfo $module -Force -ErrorAction Stop
    }
    Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction Stop
  }
  return
}

$verifiedModuleRoot = Join-Path ([IO.Path]::GetTempPath()) "maester-verified-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $verifiedModuleRoot -Force | Out-Null
$env:PSModulePath = "$verifiedModuleRoot$([IO.Path]::PathSeparator)$env:PSModulePath"

function ConvertTo-BoolOrDefault {
  param(
    [Parameter(Mandatory = $false)]
    [string]$Value,
    [Parameter(Mandatory = $true)]
    [bool]$Default
  )

  if ([string]::IsNullOrWhiteSpace($Value)) {
    return $Default
  }

  switch ($Value.Trim().ToLower()) {
    'true' { return $true }
    'false' { return $false }
    default { return $Default }
  }
}

function Get-PlainToken {
  param([Parameter(Mandatory = $true)][string]$ResourceUrl, [string]$ExpectedTenantId)

  $tokenParameters = @{ ResourceUrl = $ResourceUrl; AsSecureString = $true; ErrorAction = 'Stop' }
  if ($ExpectedTenantId) { $tokenParameters.TenantId = $ExpectedTenantId }
  $tokenResponse = Get-AzAccessToken @tokenParameters
  $ssPtr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($tokenResponse.Token)
  try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ssPtr) }
  finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ssPtr) }
}

function Assert-ApprovedAutomationReportTarget {
  param([string]$TenantId, [string]$SubscriptionId, [string]$StorageAccountResourceId)
  $armToken = Get-PlainToken -ResourceUrl 'https://management.azure.com/' -ExpectedTenantId $TenantId
  $headers = @{ Authorization = "Bearer $armToken" }
  $subscriptionUri = "https://management.azure.com/subscriptions/${SubscriptionId}?api-version=2022-12-01"
  $selected = Invoke-RestMethod -Method Get -Uri $subscriptionUri -Headers $headers
  if ($selected.subscriptionId -ne $SubscriptionId -or $selected.tenantId -ne $TenantId -or $selected.state -cne 'Enabled') {
    throw 'custom.subscriptionTargetMismatch'
  }
  $archiveUri = "https://management.azure.com${StorageAccountResourceId}?api-version=2023-05-01"
  $storage = Invoke-RestMethod -Method Get -Uri $archiveUri -Headers $headers
  if ($storage.id -ne $StorageAccountResourceId -or $storage.properties.allowBlobPublicAccess -isnot [bool] -or
      $storage.properties.allowBlobPublicAccess) { throw 'custom.approvedArchiveMismatch' }
}

function Set-BlobContent {
  param(
    [Parameter(Mandatory = $true)][string]$AccountName,
    [Parameter(Mandatory = $true)][string]$Container,
    [Parameter(Mandatory = $true)][string]$BlobName,
    [Parameter(Mandatory = $true)][string]$SourcePath,
    [Parameter(Mandatory = $true)][string]$StorageToken,
    [Parameter(Mandatory = $true)][string]$ContentType,
    [string]$AccessTier = 'Cool',
    [string]$ContentEncoding,
    [switch]$CreateOnly
  )

  $uri = "https://$AccountName.blob.core.windows.net/$Container/$BlobName"
  $headers = @{
    'Authorization' = "Bearer $StorageToken"
    'x-ms-version' = '2021-12-02'
    'x-ms-date' = [datetime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    'x-ms-blob-type' = 'BlockBlob'
    'x-ms-access-tier' = $AccessTier
  }

  if (-not [string]::IsNullOrWhiteSpace($ContentEncoding)) {
    $headers['x-ms-blob-content-encoding'] = $ContentEncoding
  }

  if ($CreateOnly) { $headers['If-None-Match'] = '*' }
  Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -InFile $SourcePath -ContentType $ContentType | Out-Null
}

function Compress-GzipFile {
  param(
    [Parameter(Mandatory = $true)][string]$InputPath,
    [Parameter(Mandatory = $true)][string]$OutputPath
  )

  $inputStream = [System.IO.File]::OpenRead($InputPath)
  try {
    $outputStream = [System.IO.File]::Create($OutputPath)
    try {
      $gzipStream = [System.IO.Compression.GzipStream]::new($outputStream, [System.IO.Compression.CompressionMode]::Compress)
      try {
        $inputStream.CopyTo($gzipStream)
      }
      finally {
        $gzipStream.Dispose()
      }
    }
    finally {
      $outputStream.Dispose()
    }
  }
  finally {
    $inputStream.Dispose()
  }
}

function Publish-WebAppContent {
  param(
    [Parameter(Mandatory = $true)][string]$AppName,
    [Parameter(Mandatory = $true)][string]$AppResourceGroupName,
    [Parameter(Mandatory = $true)][string]$SourcePath
  )

  # Use ARM bearer token for Kudu VFS API (works with SCM basic auth disabled)
  $armToken = Get-PlainToken -ResourceUrl 'https://management.azure.com/'
  $kuduHeaders = @{
    'Authorization' = "Bearer $armToken"
    'If-Match'      = '*'
  }

  $kuduUri = "https://$AppName.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html"
  Invoke-RestMethod -Method Put -Uri $kuduUri -Headers $kuduHeaders -InFile $SourcePath -ContentType 'text/html' -ErrorAction Stop | Out-Null

  Write-Output "Published latest report to Web App '$AppName' as index.html"
}

function Get-MaesterHostedExclusions {
  param(
    [Parameter(Mandatory)][string]$CatalogPath,
    [bool]$IncludeAzure,
    [bool]$IncludeExchange,
    [bool]$IncludeTeams,
    [switch]$IncludeAdditionalGraphChecks
  )

  $catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json -ErrorAction Stop
  if ($catalog.CatalogVersion -cne '3.0.0' -or !$catalog.Tests.Count) { throw 'assessment.catalogInvalid' }
  # Drift requires separately reviewed baseline data. Leave the general run on
  # Maester's built-in selection, including the host's enabled workloads.
  $excluded = @('MT.1060', 'MT.1060.*')
  if (-not $IncludeAdditionalGraphChecks) {
    $excluded += @('CIS.M365.5.3.2', 'CIS.M365.5.3.3') + (1238..1251 | ForEach-Object { "MT.$_" })
  }
  $disabledServices = @(
    if (-not $IncludeAzure) { 'Azure' }
    if (-not $IncludeExchange) { 'ExchangeOnline'; 'SecurityCompliance' }
    if (-not $IncludeTeams) { 'Teams' }
  )
  foreach ($test in $catalog.Tests) {
    if (@($test.Service | Where-Object { $_ -cin $disabledServices }).Count) {
      $excluded += $test.Id
      if ($test.InstanceSource) { $excluded += "$($test.Id).*" }
    }
  }
  $excluded | Sort-Object -Unique
}

function Invoke-MaesterHostedAssessment {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$OutputDirectory,
    [Parameter(Mandatory)][string]$JUnitPath,
    [bool]$IncludeAzure,
    [bool]$IncludeExchange,
    [bool]$IncludeTeams,
    [switch]$IncludeAdditionalGraphChecks,
    [string]$ApprovedCustomPath,
    [string]$CatalogPath = (Join-Path (Get-Module Maester).ModuleBase 'Maester.TestCatalog.json')
  )

  $ErrorActionPreference = 'Stop'
  $coreIds = @('MT.1068', 'MT.1069')
  $excluded = @(Get-MaesterHostedExclusions -CatalogPath $CatalogPath -IncludeAzure $IncludeAzure `
    -IncludeExchange $IncludeExchange -IncludeTeams $IncludeTeams -IncludeAdditionalGraphChecks:$IncludeAdditionalGraphChecks)
  Write-Host "Maester 3.0 built-in assessment. Azure=$IncludeAzure, Exchange=$IncludeExchange, Teams=$IncludeTeams, additional Graph checks=$IncludeAdditionalGraphChecks."

  $output = Get-Item -LiteralPath $OutputDirectory -Force
  if ($output -isnot [IO.DirectoryInfo] -or $output.LinkType -or @(Get-ChildItem -LiteralPath $OutputDirectory -Force).Count) {
    throw 'assessment.outputDirectoryInvalid'
  }
  $OutputDirectory = $output.FullName
  $enginePath = Join-Path $OutputDirectory 'pester-engine.nunit3.xml'
  $testRoot = if ($ApprovedCustomPath) {
    $custom = Get-Item -LiteralPath $ApprovedCustomPath -Force
    if ($custom -isnot [IO.DirectoryInfo] -or $custom.LinkType) { throw 'assessment.customDirectoryInvalid' }
    $custom.FullName
  } else {
    (New-Item -ItemType Directory -Path (Join-Path $OutputDirectory 'no-custom-tests')).FullName
  }
  $parameters = @{
    Path = $testRoot
    Config = @{}
    ExcludeTestId = $excluded
    OutputFolder = $OutputDirectory
    OutputFolderFileName = 'assessment'
    PesterConfiguration = @{
      TestRegistry = @{ Enabled = $false }
      TestResult = @{ Enabled = $true; OutputFormat = 'NUnit3'; OutputPath = $enginePath }
    }
    SkipGraphConnect = $true
    SkipPack = $true
    SkipVersionCheck = $true
    DisableTelemetry = $true
    NonInteractive = $true
    PassThru = $true
    ErrorAction = 'Continue'
  }
  $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
  try {
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [Management.Automation.Language.NullString]::Value, 'Process')
    $run = @(Maester\Invoke-Maester @parameters 2>&1)
  } catch {
    throw 'assessment.invocationFailed'
  } finally {
    $restoredDriftRoot = if ($null -eq $previousDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoredDriftRoot, 'Process')
  }
  if ($run.Count -ne 1 -or $run[0] -is [Management.Automation.ErrorRecord]) { throw 'assessment.invocationErrors' }
  $result = $run[0]
  if ([string]$result.PSObject.Properties['CurrentVersion']?.Value -cne '3.0.0' -or
      $result.CatalogVersion -cne '3.0.0' -or $result.SchemaVersion -cne '2.1' -or
      $result.EndOfJson -cne 'EndOfJson' -or $result.Selection.DryRun -ne $false) {
    throw 'assessment.resultInvalid'
  }

  # Native-only runs need no raw Pester file. Any Pester discovery must have
  # independent evidence rather than relying on Maester's converted JUnit.
  $rows = @($result.Tests)
  if (Test-Path -LiteralPath $enginePath) {
    $engine = [Xml.XmlDocument]::new()
    $engine.XmlResolver = $null
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 16MB
    $rawReport = Get-Item -LiteralPath $enginePath -Force
    if ($rawReport -isnot [IO.FileInfo] -or $rawReport.LinkType -or !$rawReport.Length) {
      throw 'assessment.pesterEngineFailure'
    }
    $reader = [Xml.XmlReader]::Create($enginePath, $settings)
    try { $engine.Load($reader) } finally { $reader.Dispose() }
    if ($engine.DocumentElement.LocalName -cne 'test-run' -or
        $engine.SelectSingleNode("//test-suite[failure or @runstate='NotRunnable' or @result='Error'] | //error")) {
      throw 'assessment.pesterEngineFailure'
    }
  }
  $counts = [ordered]@{ TotalCount = $rows.Count }
  foreach ($state in 'Passed','Failed','Investigate','Skipped','NotRun','Error') {
    $key = $state + 'Count'
    $counts[$key] = @($rows | Where-Object Result -CEQ $state).Count
    if ($result.$key -ne $counts[$key]) { throw 'assessment.countMismatch' }
  }
  if ($result.TotalCount -ne $rows.Count -or $counts.ErrorCount -or
      ($counts.Values | Measure-Object -Sum).Sum -ne 2 * $rows.Count) {
    throw 'assessment.executionErrors'
  }
  $selectedRows = @($rows | Where-Object Result -CNE 'NotRun')
  if (($ApprovedCustomPath -or @($selectedRows | Where-Object Format -CEQ 'Pester').Count) -and
      -not (Test-Path -LiteralPath $enginePath -PathType Leaf)) {
    throw 'assessment.pesterEngineMissing'
  }
  foreach ($row in $selectedRows) {
    if ($row.PSObject.Properties['Format']?.Value -ceq 'Pester') { continue }
    $records = @($row.PSObject.Properties['ErrorRecord']?.Value | Where-Object { $null -ne $_ })
    $detail = $row.PSObject.Properties['ResultDetail']?.Value
    if ($records.Count -or ($null -ne $detail -and $detail.TestSkipped -ceq 'Error')) {
      throw 'assessment.executionErrors'
    }
  }
  $excludedMatchers = @($excluded | ForEach-Object { [WildcardPattern]::new($_, 'IgnoreCase') })
  foreach ($row in $selectedRows) {
    if ($row.Result -cin @('Passed', 'Failed', 'Investigate') -and $excludedMatchers.Where({ $_.IsMatch($row.Id) }, 'First').Count) {
      throw 'assessment.selectionMismatch'
    }
  }
  $completedBuiltIns = @($selectedRows | Where-Object {
    $_.Result -cin 'Passed', 'Failed', 'Investigate' -and $_.PSObject.Properties['Format']?.Value -cne 'Pester'
  })
  if ($completedBuiltIns.Count -le $coreIds.Count) {
    throw 'assessment.coverageIncomplete'
  }
  $core = [ordered]@{}
  foreach ($id in $coreIds) {
    $row = @($selectedRows | Where-Object Id -CEQ $id)
    if ($row.Count -ne 1 -or $row[0].Result -cnotin @('Passed', 'Failed') -or
        $row[0].PSObject.Properties['Format']?.Value -ceq 'Pester') { throw 'assessment.coreNotExecuted' }
    $core[$id] = $row[0].Result
  }

  $reportPath = Join-Path $OutputDirectory 'assessment.html'
  $file = Get-Item -LiteralPath $reportPath -Force -ErrorAction SilentlyContinue
  $htmlFiles = @(Get-ChildItem -LiteralPath $OutputDirectory -Filter '*.html' -File)
  if ($result.OutputFiles.OutputHtmlFile -cne $reportPath -or $htmlFiles.Count -ne 1 -or
      $file -isnot [IO.FileInfo] -or $file.LinkType -or !$file.Length) {
    throw 'assessment.reportOutputInvalid'
  }
  $null = & (Get-Module Maester) {
    param($Result, $Path)
    Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
  } $result $JUnitPath
  [pscustomobject]@{
    Result = $result
    ReportPath = $reportPath
    Evidence = [ordered]@{
      Outcome = 'Completed'; Counts = $counts; CoreCases = $core
      JunitErrors = 0; JunitTests = $selectedRows.Count
      ReportSha256 = (Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant()
      JunitSha256 = (Get-FileHash -LiteralPath $JUnitPath).Hash.ToLowerInvariant()
    }
  }
}

Write-Output "Starting Maester automation runbook at $(Get-Date -Format 'u')"

$defaultModuleReceipts = @(foreach ($name in @('PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')) {
  $module = Import-LockedRuntimeModule -Name $name -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot -PassThru
  [pscustomobject]@{
    Name = $module.Name
    Version = $module.Version.ToString()
    Path = $module.Path
    ModuleBase = $module.ModuleBase
  }
})

if ($RuntimeValidationOnly) {
  # JSON remains inspectable in Automation output streams. This attests only the
  # six verified default imports, never optional workloads or managed identity.
  [pscustomobject]@{
    Kind = 'Maester.RuntimeValidation'
    SchemaVersion = 1
    PowerShellVersion = $PSVersionTable.PSVersion.ToString()
    DotNetVersion = [Environment]::Version.ToString()
    Modules = $defaultModuleReceipts
  } | ConvertTo-Json -Depth 5 -Compress
  return
}

if ($RequireNoMail) {
  $assessmentModules = [ordered]@{}
  foreach ($module in $defaultModuleReceipts) { $assessmentModules[$module.Name] = $module.Version }
}

if ($approvedCustomRequested) {
  Disable-AzContextAutosave -Scope Process | Out-Null
  Connect-AzAccount -Identity -Tenant $approvedCustomPackage.Manifest.TenantId `
    -Subscription $approvedCustomPackage.Manifest.SubscriptionId -Scope Process -ErrorAction Stop | Out-Null
  Connect-MgGraph -Identity -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Null
  $armContext = Get-AzContext -ErrorAction Stop
  $graphContext = Get-MgContext -ErrorAction Stop
  if ($armContext.Account.Type -cne 'ManagedService' -or $graphContext.AuthType -cne 'ManagedIdentity' -or
      $graphContext.TokenCredentialType -cne 'ManagedIdentity') { throw 'custom.managedIdentityRequired' }
  Assert-ApprovedMaesterCustomTarget $approvedCustomPackage $graphContext.TenantId $armContext.Tenant.Id $armContext.Subscription.Id
}
else {
  Connect-AzAccount -Identity | Out-Null
  Connect-MgGraph -Identity -NoWelcome | Out-Null
}

$tenantId = $null
try {
  $ctx = Get-MgContext
  if ($ctx -and $ctx.TenantId) {
    $tenantId = $ctx.TenantId
  }
}
catch {
}

$includeExchange = $false
$includeTeams = $false
$includeAzure = $false

try {
  $includeExchange = ConvertTo-BoolOrDefault -Value (Get-AutomationVariable -Name 'IncludeExchange') -Default $false
}
catch {
}

try {
  $includeTeams = ConvertTo-BoolOrDefault -Value (Get-AutomationVariable -Name 'IncludeTeams') -Default $false
}
catch {
}

try {
  $includeAzure = ConvertTo-BoolOrDefault -Value (Get-AutomationVariable -Name 'IncludeAzure') -Default $false
}
catch {
}

$moera = $null
if ($includeExchange) {
  Write-Output 'IncludeExchange enabled. Attempting Exchange Online connection using managed identity.'
  if ($RequireNoMail) {
    $module = Import-LockedRuntimeModule -Name 'ExchangeOnlineManagement' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot -PassThru
    $assessmentModules[$module.Name] = $module.Version.ToString()
  }
  else {
    Import-LockedRuntimeModule -Name 'ExchangeOnlineManagement' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot
  }
  try {

    # Resolve tenant initial domain (MOERA) for Organization parameter
    try {
      $domains = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/domains'
      if ($domains -and $domains.value) {
        $initial = @($domains.value | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
        if ($initial -and $initial.id) {
          $moera = $initial.id
        }
      }
    }
    catch {
      Write-Warning ("Could not resolve tenant initial domain for Exchange. Error: {0}" -f $_.Exception.Message)
    }

    # Retry Exchange connection with backoff to handle permission replication delays.
    # Exchange.ManageAsApp and directory roles can take 5-30+ minutes to propagate.
    $exoConnected = $false
    $exoMaxAttempts = 3
    $exoRetryDelay = 30
    for ($exoAttempt = 1; $exoAttempt -le $exoMaxAttempts; $exoAttempt++) {
      try {
        try {
          Connect-ExchangeOnline -ManagedIdentity -ShowBanner:$false | Out-Null
        }
        catch {
          if ($moera) {
            Connect-ExchangeOnline -ManagedIdentity -Organization $moera -ShowBanner:$false | Out-Null
          }
          else {
            throw
          }
        }
        $exoConnected = $true
        break
      }
      catch {
        if ($exoAttempt -lt $exoMaxAttempts) {
          Write-Warning ("Exchange Online connection attempt {0}/{1} failed: {2}. Retrying in {3}s (permissions may still be replicating)..." -f $exoAttempt, $exoMaxAttempts, $_.Exception.Message, $exoRetryDelay)
          Start-Sleep -Seconds $exoRetryDelay
          $exoRetryDelay = [Math]::Min($exoRetryDelay * 2, 120)
        }
        else {
          throw
        }
      }
    }

    if ($exoConnected) {
      Write-Output 'Exchange Online connection established.'

      # Connect to Security & Compliance PowerShell (IPPS) using managed identity
      try {
        $ippsConnectionUri = 'https://ps.compliance.protection.outlook.com/powershell-liveid/'
        $ippsConnectArgs = @{
          ManagedIdentity = $true
          ConnectionUri   = $ippsConnectionUri
          ShowBanner      = $false
        }
        if ($moera) {
          $ippsConnectArgs['Organization'] = $moera
        }
        Connect-ExchangeOnline @ippsConnectArgs | Out-Null
        Write-Output 'Security & Compliance (IPPS) connection established.'
      }
      catch {
        Write-Warning ("Security & Compliance (IPPS) connection failed. Compliance-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
      }
    }
  }
  catch {
    Write-Warning ("Exchange Online connection failed. Exchange-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
  }
}

if ($includeTeams) {
  if ($RequireNoMail) {
    $module = Import-LockedRuntimeModule -Name 'MicrosoftTeams' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot -PassThru
    $assessmentModules[$module.Name] = $module.Version.ToString()
  }
  else {
    Import-LockedRuntimeModule -Name 'MicrosoftTeams' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot
  }
  Write-Output 'IncludeTeams enabled. Attempting Microsoft Teams connection using managed identity.'

  # Retry Teams connection with backoff to handle Entra directory role replication delays.
  $teamsMaxAttempts = 3
  $teamsRetryDelay = 30
  for ($teamsAttempt = 1; $teamsAttempt -le $teamsMaxAttempts; $teamsAttempt++) {
    try {
      try {
        Connect-MicrosoftTeams -Identity | Out-Null
      }
      catch {
        if ($tenantId) {
          Connect-MicrosoftTeams -Identity -TenantId $tenantId | Out-Null
        }
        else {
          throw
        }
      }
      Write-Output 'Microsoft Teams connection established.'
      break
    }
    catch {
      if ($teamsAttempt -lt $teamsMaxAttempts) {
        Write-Warning ("Microsoft Teams connection attempt {0}/{1} failed: {2}. Retrying in {3}s (permissions may still be replicating)..." -f $teamsAttempt, $teamsMaxAttempts, $_.Exception.Message, $teamsRetryDelay)
        Start-Sleep -Seconds $teamsRetryDelay
        $teamsRetryDelay = [Math]::Min($teamsRetryDelay * 2, 120)
      }
      else {
        Write-Warning ("Microsoft Teams connection failed after {0} attempts. Teams-related tests will be skipped. Last error: {1}" -f $teamsMaxAttempts, $_.Exception.Message)
      }
    }
  }
}

if ($includeAzure) {
  Write-Output 'IncludeAzure enabled. Azure connection is already established via Connect-AzAccount -Identity.'
}

if (-not $StorageAccountName) {
  try {
    $StorageAccountName = Get-AutomationVariable -Name 'StorageAccountName'
  }
  catch {
    Write-Warning "Automation variable 'StorageAccountName' not found. Results will stay in temporary storage only."
  }
}

if (-not $WebAppName) {
  try {
    $WebAppName = Get-AutomationVariable -Name 'WebAppName'
    if ([string]::IsNullOrWhiteSpace($WebAppName)) {
      $WebAppName = $null
    }
  }
  catch {
    Write-Verbose "Automation variable 'WebAppName' not found. Web App publishing disabled."
  }
}

if (-not $WebAppResourceGroupName) {
  try {
    $WebAppResourceGroupName = Get-AutomationVariable -Name 'WebAppResourceGroupName'
    if ([string]::IsNullOrWhiteSpace($WebAppResourceGroupName)) {
      $WebAppResourceGroupName = $null
    }
  }
  catch {
    Write-Verbose "Automation variable 'WebAppResourceGroupName' not found. Web App publishing disabled."
  }
}

if (-not $MailRecipient) {
  try {
    $MailRecipient = Get-AutomationVariable -Name 'MailRecipient'
    if ([string]::IsNullOrWhiteSpace($MailRecipient)) {
      $MailRecipient = $null
    }
  }
  catch {
    Write-Verbose "Automation variable 'MailRecipient' not found. Email notifications disabled."
  }
}

if ($RequireNoMail -and -not [string]::IsNullOrWhiteSpace($MailRecipient)) {
  throw 'assessment.mailMustBeDisabled'
}

$includeAdditionalGraphChecks = $false
try {
  $includeAdditionalGraphChecks = [string](Get-AutomationVariable -Name 'MaesterEnableAdditionalGraphChecks') -ceq 'true'
} catch { Write-Verbose 'Additional Graph checks are disabled.' }
$hostedParameters = @{
  IncludeAzure = $includeAzure
  IncludeExchange = $includeExchange
  IncludeTeams = $includeTeams
  IncludeAdditionalGraphChecks = $includeAdditionalGraphChecks
}

if ($approvedCustomRequested) {
  $expectedTenant = $approvedCustomPackage.Manifest.TenantId
  $subscriptionId = $approvedCustomPackage.Manifest.SubscriptionId
  $archiveResourceId = $approvedCustomDefinition.StorageAccountResourceId
  Assert-ApprovedAutomationReportTarget -TenantId $expectedTenant -SubscriptionId $subscriptionId -StorageAccountResourceId $archiveResourceId

  $approvedPrivateOutput = New-ApprovedMaesterCustomPrivateRoot
  $assessment = Invoke-ApprovedMaesterAutomationCustomAssessment -Package $approvedCustomPackage `
    -OutputDirectory $approvedPrivateOutput -HostedParameters $hostedParameters `
    -RunAssessment ${function:Invoke-MaesterHostedAssessment}
  $archiveName = "maester-custom-$ApprovedCustomManifestSha256-$([guid]::NewGuid().ToString('N')).html.gz"
  $gzipPath = Join-Path $approvedPrivateOutput $archiveName
  Compress-GzipFile -InputPath $assessment.ReportPath -OutputPath $gzipPath
  $storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/' -ExpectedTenantId $expectedTenant
  Assert-ApprovedAutomationReportTarget -TenantId $expectedTenant -SubscriptionId $subscriptionId -StorageAccountResourceId $archiveResourceId
  Set-BlobContent -AccountName $StorageAccountName -Container 'archive' -BlobName $archiveName -SourcePath $gzipPath `
    -StorageToken $storageToken -ContentType 'application/gzip' -ContentEncoding gzip -CreateOnly
  [IO.Directory]::Delete($approvedPrivateOutput, $true)
  $approvedPrivateOutput = $null
  [ordered]@{
    schemaVersion = 2
    maesterVersion = $assessment.Evidence.Maester
    resultSchema = $assessment.Evidence.ResultSchema
    status = 'Archived'
    archiveBlob = $archiveName
    manifestSha256 = $ApprovedCustomManifestSha256
    archiveSha256 = $assessment.Evidence.ArchiveSha256
    sourceRevision = $assessment.Evidence.SourceRevision
    executed = $assessment.Evidence.ExecutedCount
    findings = $assessment.FailedCount
  } | ConvertTo-Json -Compress | Write-Output
  return
}

$tempRoot = [IO.Directory]::CreateTempSubdirectory('maester-').FullName
$junitPath = Join-Path $tempRoot 'junit.xml'
$hostedAssessment = Invoke-MaesterHostedAssessment @hostedParameters -OutputDirectory $tempRoot -JUnitPath $junitPath
$assessment = $hostedAssessment.Result
$outputHtmlPath = $hostedAssessment.ReportPath
if ($RequireNoMail) {
  $assessmentEvidence = $hostedAssessment.Evidence
  $publication = [ordered]@{ Archive = 'Disabled'; Latest = 'Disabled'; WebApp = 'Disabled'; Mail = 'Disabled' }
}

if (-not [string]::IsNullOrWhiteSpace($MailRecipient)) {
  # Keep Maester's sender and envelope, but submit only after assessment validation.
  try {
    $mailOutput = @(Send-MtMail -MaesterResults $assessment -Recipient $MailRecipient -UserId $MailRecipient -ErrorAction Stop 2>&1)
  }
  catch {
    throw 'assessment.mailDispatchFailed'
  }
  if ($mailOutput.Where({ $_ -is [Management.Automation.ErrorRecord] }, 'First').Count) {
    throw 'assessment.mailDispatchFailed'
  }
}

Write-Output 'Invoke-Maester execution completed.'
Write-Output "Using generated HTML report: $outputHtmlPath"
Write-Output "Maester run completed. Report generated successfully."

# ──────────────────────────────────────────────
# Upload results to storage
# ──────────────────────────────────────────────

if (-not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
  $storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
  $timestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'

  $datedArchiveBlob = "maester-report-$timestamp.html.gz"
  $compressedArchivePath = Join-Path -Path $tempRoot -ChildPath $datedArchiveBlob
  try {
    Compress-GzipFile -InputPath $outputHtmlPath -OutputPath $compressedArchivePath
    Set-BlobContent -AccountName $StorageAccountName -Container $ExportContainer -BlobName $datedArchiveBlob -SourcePath $compressedArchivePath -StorageToken $storageToken -ContentType 'application/gzip' -AccessTier 'Cool' -ContentEncoding 'gzip'
    Write-Output "Uploaded archived report (gzip): $datedArchiveBlob"
    if ($RequireNoMail) { $publication.Archive = 'Published' }
  }
  catch {
    Write-Warning "Archive upload failed: $($_.Exception.Message)"
    if ($RequireNoMail) { $publication.Archive = 'Failed' }
  }

  try {
    Set-BlobContent -AccountName $StorageAccountName -Container $DashboardContainer -BlobName 'latest.html' -SourcePath $outputHtmlPath -StorageToken $storageToken -ContentType 'text/html' -AccessTier 'Cool'
    Write-Output "Uploaded latest report pointer: latest.html"
    if ($RequireNoMail) { $publication.Latest = 'Published' }
  }
  catch {
    throw "Latest report upload failed: $($_.Exception.Message)"
  }
}

# ──────────────────────────────────────────────
# Publish to web app (optional)
# ──────────────────────────────────────────────

if (-not [string]::IsNullOrWhiteSpace($WebAppName) -and -not [string]::IsNullOrWhiteSpace($WebAppResourceGroupName)) {
  Publish-WebAppContent -AppName $WebAppName -AppResourceGroupName $WebAppResourceGroupName -SourcePath $outputHtmlPath
  if ($RequireNoMail) { $publication.WebApp = 'Published' }
}
elseif (-not [string]::IsNullOrWhiteSpace($WebAppName)) {
  if ($RequireNoMail) { $publication.WebApp = 'IncompleteConfiguration' }
  Write-Warning "WebAppName is set to '$WebAppName' but WebAppResourceGroupName is missing. Skipping Web App content publish."
}

Write-Output "Runbook finished at $(Get-Date -Format 'u')"

if ($RequireNoMail) {
  # Azure's job-scoped output and content APIs bind this caller correlation.
  $receipt = [ordered]@{
    SchemaVersion = 1; Kind = 'MaesterAutomationAssessment'; RequestedJobId = $ValidationJobId
    StartedAt = $assessmentStartedAt.ToString('o'); CompletedAt = [datetimeoffset]::UtcNow.ToString('o')
    Runtime = [ordered]@{
      PowerShell = $PSVersionTable.PSVersion.ToString(); DotNet = [Environment]::Version.ToString()
      Edition = $PSVersionTable.PSEdition; Modules = $assessmentModules
    }
    Assessment = $assessmentEvidence; Publication = $publication
  }
  Write-Output ('MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receipt | ConvertTo-Json -Depth 8 -Compress))
}
}
finally {
  if ($approvedCustomRequested) {
    $env:PSModulePath = $previousModulePath
    try {
      if ($approvedPrivateOutput) { [IO.Directory]::Delete($approvedPrivateOutput, $true) }
    }
    finally {
      if ($approvedPackageModule) { Remove-Module -ModuleInfo $approvedPackageModule -Force }
    }
  }
}

}
finally {
  try {
    if ($runtimePathCaptured) {
      $restorePath = if ($null -eq $runtimeModulePath) { [Management.Automation.Language.NullString]::Value } else { $runtimeModulePath }
      [Environment]::SetEnvironmentVariable('PSModulePath', $restorePath, 'Process')
    }
  }
  finally {
    if ($runtimeGateHeld) { $null = $runtimeGate.Release() }
  }
}
