#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$PackageRoot,
  [Parameter(Mandatory)][string]$ApprovedManifestSha256,
  [Parameter(Mandatory)][string]$StorageAccountResourceId,
  [Parameter(Mandatory)][string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsLinux) { throw 'Rendering an approved runbook with private output requires Linux.' }

$verifierPath = Join-Path $PSScriptRoot 'Maester.CustomTests.psm1'
Import-Module -Name $verifierPath -Scope Local -Prefix Renderer
$package = Read-RendererMaesterCustomPackage -PackageRoot $PackageRoot -ManifestSha256 $ApprovedManifestSha256
if ($package.Manifest.PermissionGaps.Count) { throw 'custom.unresolvedPermissions' }

$subscription = [regex]::Escape($package.Manifest.SubscriptionId)
$storagePattern = "^/subscriptions/$subscription/resourceGroups/[A-Za-z0-9_.()-]+/providers/Microsoft\.Storage/storageAccounts/(?<account>[a-z0-9]{3,24})\z"
if ($StorageAccountResourceId -notmatch $storagePattern) { throw 'custom.approvedArchiveMismatch' }
$storageAccountName = $Matches.account
if ($storageAccountName -cnotmatch '^[a-z0-9]{3,24}\z') { throw 'custom.approvedArchiveMismatch' }

$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MaesterAutomationRunbook.ps1') -Raw
$verifier = Get-Content -LiteralPath $verifierPath -Raw
$marker = '$approvedCustomDefinition = $null'
if ([regex]::Matches($source, [regex]::Escape($marker)).Count -ne 1) { throw 'custom.runbookAdmissionMarkerInvalid' }
$definition = @'
$approvedCustomDefinition = @{
  ManifestSha256 = '@MANIFEST_HASH@'
  StorageAccountResourceId = '@STORAGE_ID@'
  StorageAccountName = '@STORAGE_NAME@'
  ManifestBase64 = '@MANIFEST_BYTES@'
  ArchiveBase64 = '@ARCHIVE_BYTES@'
  Verifier = {
@VERIFIER@
  }
}
'@
$definition = $definition.Replace('@MANIFEST_HASH@', $ApprovedManifestSha256).
  Replace('@STORAGE_ID@', $StorageAccountResourceId).
  Replace('@STORAGE_NAME@', $storageAccountName).
  Replace('@MANIFEST_BYTES@', [Convert]::ToBase64String($package.ManifestBytes)).
  Replace('@ARCHIVE_BYTES@', [Convert]::ToBase64String($package.ArchiveBytes)).
  Replace('@VERIFIER@', $verifier)
$rendered = $source.Replace($marker, $definition)
$tokens = $null
$errors = $null
$null = [Management.Automation.Language.Parser]::ParseInput($rendered, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'custom.renderedRunbookInvalid' }
$bytes = [Text.UTF8Encoding]::new($false, $true).GetBytes($rendered)

$outputFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
if ([IO.Path]::GetExtension($outputFile) -ine '.ps1') { throw 'custom.outputMustBeScript' }
$options = [IO.FileStreamOptions]::new()
$options.Mode = [IO.FileMode]::CreateNew
$options.Access = [IO.FileAccess]::Write
$options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
$stream = [IO.File]::Open($outputFile, $options)
try {
  try { $stream.Write($bytes) }
  finally { $stream.Dispose() }
}
catch {
  [IO.File]::Delete($outputFile)
  throw
}
[pscustomobject]@{
  Path = $outputFile
  RunbookSha256 = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
  ManifestSha256 = $package.ManifestSha256
  ArchiveSha256 = $package.Manifest.ArchiveSha256
}
