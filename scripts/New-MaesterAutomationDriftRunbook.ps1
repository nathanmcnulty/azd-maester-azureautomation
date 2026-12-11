#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ApprovalPath,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$ExpectedApprovalSha256,
    [Parameter(Mandatory)][string]$InputRoot,
    [Parameter(Mandatory)][guid]$AutomationPrincipalId,
    [Parameter(Mandatory)][guid]$AutomationJobId,
    [Parameter(Mandatory)][ValidatePattern('^maester-approved-drift-[a-z0-9][a-z0-9-]{0,63}$')][string]$RunbookName,
    [Parameter(Mandatory)][string]$StorageAccountResourceId,
    [Parameter(Mandatory)][ValidatePattern('^([a-z0-9]+-)*[a-z0-9]+$')][ValidateLength(3,63)][string]$PrivateRunContainer,
    [Parameter(Mandatory)][string]$OutputDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsLinux) { throw 'Rendering an approved Automation drift runbook requires Linux.' }
if ([guid]::Empty -in @($AutomationPrincipalId, $AutomationJobId)) { throw 'drift.renderIdentityInvalid' }
if ($PrivateRunContainer -in @('archive','latest') -or $PrivateRunContainer -cne $PrivateRunContainer.ToLowerInvariant()) { throw 'drift.privateInputContainerRequired' }

$components = Join-Path $PSScriptRoot 'MaesterDrift'
Import-Module (Join-Path $components 'Maester.DriftInputs.psm1') -Scope Local
Import-Module (Join-Path $components 'Maester.AutomationDrift.psm1') -Scope Local
$approval = (Read-AutomationDriftApproval -Path $ApprovalPath -ExpectedSha256 $ExpectedApprovalSha256).Value
$subscriptionId = ($approval.automationAccountResourceId -split '/')[2]
$storagePattern = '^/subscriptions/' + [regex]::Escape($subscriptionId) + '/resourcegroups/[a-z0-9_.()-]{1,90}/providers/microsoft\.storage/storageaccounts/(?<account>[a-z0-9]{3,24})\z'
$storageId = $StorageAccountResourceId.ToLowerInvariant()
if ($storageId -cnotmatch $storagePattern) { throw 'drift.archiveStorageBinding' }
$storageName = $Matches.account
$archiveParameters = @{
    AutomationAccountResourceId = $approval.automationAccountResourceId
    ApprovalPath = $ApprovalPath; ExpectedApprovalSha256 = $ExpectedApprovalSha256; InputRoot = $InputRoot
}
$archive = New-AutomationDriftArchive @archiveParameters
$definition = [ordered]@{
    TenantId = $approval.tenantId; Environment = $approval.environment; ValidationId = $approval.runId
    AccountId = $approval.automationAccountResourceId; SubscriptionId = $subscriptionId
    PrincipalId = $AutomationPrincipalId.ToString(); JobId = $AutomationJobId.ToString()
    RunbookName = $RunbookName; StorageId = $storageId; StorageName = $storageName; PrivateRunContainer = $PrivateRunContainer
    ApprovalSha256 = $archive.ApprovalSha256; ArchiveSha256 = $archive.ArchiveSha256
    Sources = [ordered]@{}
}
foreach ($name in @('Maester.DriftInputs.psm1','Maester.DriftRun.psm1','Maester.AutomationDrift.psm1','Maester.AutomationDriftJob.ps1')) {
    $definition.Sources[$name] = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $components $name)))
}
$definitionBytes = [Text.Encoding]::UTF8.GetBytes(($definition | ConvertTo-Json -Depth 5 -Compress))
$encodedDefinition = [Convert]::ToBase64String($definitionBytes)
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MaesterAutomationRunbook.ps1') -Raw
$marker = '$approvedDriftDefinition = $null'
if ([regex]::Matches($source, [regex]::Escape($marker)).Count -ne 1) { throw 'drift.runbookMarkerInvalid' }
$binding = '$approvedDriftDefinition = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' + $encodedDefinition + ''')) | ConvertFrom-Json -AsHashtable'
$rendered = '#Requires -Version 7.6' + [Environment]::NewLine + $source.Replace($marker, $binding)
$t = $null
$errors = $null
$null = [Management.Automation.Language.Parser]::ParseInput($rendered, [ref]$t, [ref]$errors)
if ($errors.Count) { throw 'drift.renderedRunbookInvalid' }

$directory = Get-Item -LiteralPath $OutputDirectory -Force -ErrorAction Stop
if ($directory -isnot [IO.DirectoryInfo] -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
    [IO.File]::GetUnixFileMode($directory.FullName) -ne [IO.UnixFileMode]448) {
    throw 'drift.operatorOutputMustBePrivate'
}
$runbookPath = Join-Path $directory.FullName "$RunbookName.ps1"
$archivePath = Join-Path $directory.FullName "$($archive.ArchiveSha256).zip"
$runbookBytes = [Text.UTF8Encoding]::new($false, $true).GetBytes($rendered)
$written = [Collections.Generic.List[string]]::new()
try {
    foreach ($artifact in @(@{Path=$runbookPath; Bytes=$runbookBytes}, @{Path=$archivePath; Bytes=$archive.ArchiveBytes})) {
        $options = [IO.FileStreamOptions]::new()
        $options.Mode = [IO.FileMode]::CreateNew
        $options.Access = [IO.FileAccess]::Write
        $options.UnixCreateMode = [IO.UnixFileMode]384
        $stream = [IO.File]::Open($artifact.Path, $options)
        $written.Add($artifact.Path)
        try { $stream.Write($artifact.Bytes) } finally { $stream.Dispose() }
    }
}
catch {
    foreach ($path in $written) { [IO.File]::Delete($path) }
    throw
}
[pscustomobject]@{
    RunbookPath=$runbookPath; RunbookSha256=[Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($runbookBytes))
    ArchivePath=$archivePath; ArchiveSha256=$archive.ArchiveSha256; ApprovalSha256=$archive.ApprovalSha256
    BlobPath="$PrivateRunContainer/approved-drift/inputs/$($archive.ArchiveSha256).zip"
}
