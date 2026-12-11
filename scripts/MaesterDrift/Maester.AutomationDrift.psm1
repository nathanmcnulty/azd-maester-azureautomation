#Requires -Version 7.6
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Maester.DriftInputs.psm1')
Import-Module (Join-Path $PSScriptRoot 'Maester.DriftRun.psm1')

function Add-AutomationDriftPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PackageRoot,
        [Parameter(Mandatory)][string]$AutomationAccountResourceId,
        [Parameter(Mandatory)][string]$ApprovalPath,
        [Parameter(Mandatory)][string]$ExpectedApprovalSha256,
        [Parameter(Mandatory)][string]$InputRoot
    )
    $approval = Read-AutomationDriftApproval -Path $ApprovalPath -ExpectedSha256 $ExpectedApprovalSha256
    if ($approval.Value.automationAccountResourceId -cne $AutomationAccountResourceId.ToLowerInvariant()) { throw 'drift.automationTargetMismatch' }
    $destination = Join-Path $PackageRoot 'ApprovedDrift'
    if (Test-Path -LiteralPath $destination) { throw 'drift.packageDestinationExists' }

    $scratch = New-MaesterDriftRunRoot
    try {
        $parameters = Get-AutomationDriftInputParameters -Approval $approval.Value
        $prepared = Initialize-MaesterDriftInput @parameters -InputRoot $InputRoot -StagingParent $scratch.StagingParent -RetainValidatedPackageInputs
        $null = [IO.Directory]::CreateDirectory($destination)
        try {
            Copy-Item -LiteralPath $prepared.PackageInputs -Destination (Join-Path $destination 'inputs') -Recurse -ErrorAction Stop
            [IO.File]::WriteAllBytes((Join-Path $destination 'approval.json'), $approval.Bytes)
        }
        catch {
            Remove-DriftOwnedDirectory -Path $destination -Parent $PackageRoot -LeafPattern '^ApprovedDrift\z'
            throw 'drift.packageCopyFailed'
        }
    }
    finally {
        Remove-DriftOwnedDirectory -Path $scratch.Root -Parent $scratch.Parent -LeafPattern ('^' + [regex]::Escape($scratch.Leaf) + '\z')
    }
}

function Get-AutomationDriftRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PackageRoot,
        [string]$ValidationId,
        [string]$AutomationAccountResourceId,
        [string]$EnvironmentName,
        [string]$ExpectedApprovalSha256
    )
    # The approved job must supply its explicit validation request identifier.
    if ([string]::IsNullOrEmpty($ValidationId)) { return }
    $directory = Join-Path $PackageRoot 'ApprovedDrift'
    if (-not (Test-Path -LiteralPath $directory)) { throw 'drift.approvedPackageMissing' }
    $approvalParameters = @{ Path = (Join-Path $directory 'approval.json') }
    if ($PSBoundParameters.ContainsKey('ExpectedApprovalSha256')) { $approvalParameters.ExpectedSha256 = $ExpectedApprovalSha256 }
    $approval = (Read-AutomationDriftApproval @approvalParameters).Value
    if ($approval.runId -cne $ValidationId) { throw 'drift.validationRequestMismatch' }
    if ([string]::IsNullOrWhiteSpace($AutomationAccountResourceId) -or $approval.automationAccountResourceId -cne $AutomationAccountResourceId.ToLowerInvariant() -or
        $approval.environment -cne $EnvironmentName) { throw 'drift.automationTargetMismatch' }
    [pscustomobject]@{
        TenantId = $approval.tenantId
        AutomationAccountResourceId = $approval.automationAccountResourceId
        Parameters = Get-AutomationDriftInputParameters -Approval $approval
        InputRoot = Join-Path $directory 'inputs'
    }
}

function New-AutomationDriftArchive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AutomationAccountResourceId,
        [Parameter(Mandatory)][string]$ApprovalPath,
        [Parameter(Mandatory)][string]$ExpectedApprovalSha256,
        [Parameter(Mandatory)][string]$InputRoot
    )
    $run = New-MaesterDriftRunRoot
    $memory = [IO.MemoryStream]::new()
    try {
        Add-AutomationDriftPackage -PackageRoot $run.Root -AutomationAccountResourceId $AutomationAccountResourceId -ApprovalPath $ApprovalPath -ExpectedApprovalSha256 $ExpectedApprovalSha256 -InputRoot $InputRoot
        $package = Join-Path $run.Root 'ApprovedDrift'
        $files = @('approval.json') + @(Get-ChildItem -LiteralPath (Join-Path $package 'inputs') -File | Sort-Object -Property Name -CaseSensitive | ForEach-Object { 'inputs/' + $_.Name })
        $zip = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($name in $files) {
                $entry = $zip.CreateEntry($name, [IO.Compression.CompressionLevel]::NoCompression)
                $entry.LastWriteTime = [datetimeoffset]::new(2000, 1, 1, 0, 0, 0, [timespan]::Zero)
                $entry.ExternalAttributes = 0
                $stream = $entry.Open()
                try { $stream.Write([IO.File]::ReadAllBytes((Join-Path $package $name))) }
                finally { $stream.Dispose() }
            }
        }
        finally { $zip.Dispose() }
        $bytes = $memory.ToArray()
        [pscustomobject]@{
            ArchiveBytes = $bytes
            ArchiveSha256 = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
            ApprovalSha256 = $ExpectedApprovalSha256
        }
    }
    finally {
        $memory.Dispose()
        Remove-DriftOwnedDirectory -Path $run.Root -Parent $run.Parent -LeafPattern ('^' + [regex]::Escape($run.Leaf) + '\z')
    }
}

function Expand-AutomationDriftArchive {
    param(
        [Parameter(Mandatory)][byte[]]$ArchiveBytes,
        [Parameter(Mandatory)][string]$ExpectedArchiveSha256,
        [Parameter(Mandatory)][string]$RunRoot
    )
    if ($ArchiveBytes.Length -gt 16800000 -or $ArchiveBytes.Length -eq 0) { throw 'drift.archiveSize' }
    if ($ExpectedArchiveSha256 -cnotmatch '^[0-9a-f]{64}\z' -or
        [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($ArchiveBytes)) -cne $ExpectedArchiveSha256) {
        throw 'drift.archiveHashMismatch'
    }
    $memory = [IO.MemoryStream]::new($ArchiveBytes, $false)
    try {
        $zip = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Read)
        try {
            if ($zip.Entries.Count -lt 5 -or $zip.Entries.Count -gt 67) { throw 'drift.archiveInventory' }
            $entries = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $total = 0L
            foreach ($entry in $zip.Entries) {
                $name = $entry.FullName
                if ($name -cnotmatch '^(approval\.json|inputs/(baseline-manifest\.json|current-manifest\.json|[a-z][a-z0-9-]{0,31}\.(baseline|current)\.json))\z' -or
                    -not $entries.Add($name) -or ($entry.ExternalAttributes -band 0xF0000000) -eq 0xA0000000) {
                    throw 'drift.archiveInventory'
                }
                $limit = if ($name -ceq 'approval.json') { 8192 } else { 1048576 }
                if ($entry.Length -lt 1 -or $entry.Length -gt $limit) { throw 'drift.archiveEntrySize' }
                $total += $entry.Length
                if ($total -gt 16785408) { throw 'drift.archiveSize' }
            }
            $package = Join-Path $RunRoot 'ApprovedDrift'
            if (Test-Path -LiteralPath $package) { throw 'drift.packageDestinationExists' }
            $null = [IO.Directory]::CreateDirectory((Join-Path $package 'inputs'))
            foreach ($entry in $zip.Entries) {
                $inputStream = $entry.Open()
                try {
                    $bytes = [byte[]]::new([int]$entry.Length)
                    $inputStream.ReadExactly($bytes)
                    if ($inputStream.ReadByte() -ne -1) { throw 'drift.archiveEntrySize' }
                    [IO.File]::WriteAllBytes((Join-Path $package $entry.FullName), $bytes)
                }
                finally { $inputStream.Dispose() }
            }
        }
        finally { $zip.Dispose() }
    }
    finally { $memory.Dispose() }
}

function Invoke-AutomationDriftAssessment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][byte[]]$ArchiveBytes,
        [Parameter(Mandatory)][string]$ExpectedArchiveSha256,
        [Parameter(Mandatory)][string]$ExpectedApprovalSha256,
        [Parameter(Mandatory)][string]$ValidationId,
        [Parameter(Mandatory)][string]$AutomationAccountResourceId,
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$TestsPath,
        [Parameter(Mandatory)][string]$SuitePath,
        [Parameter(Mandatory)][hashtable]$MaesterInvokeParameters,
        [Parameter(Mandatory)][scriptblock]$Claim,
        [Parameter(Mandatory)][scriptblock]$Publish
    )
    $runtimeGate = [Threading.Mutex]::new($false, "AzdMaesterAutomationRunbook-$([Environment]::ProcessId)")
    $runtimeGateHeld = $false
    try {
        try { $runtimeGateHeld = $runtimeGate.WaitOne([timespan]::FromMinutes(5)) }
        catch [Threading.AbandonedMutexException] {
            $runtimeGateHeld = $true
            throw 'drift.runtimeGateAbandoned'
        }
        if (-not $runtimeGateHeld) { throw 'drift.runtimeGateBusy' }

        $run = New-MaesterDriftRunRoot
        $oldDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
        try {
            Expand-AutomationDriftArchive -ArchiveBytes $ArchiveBytes -ExpectedArchiveSha256 $ExpectedArchiveSha256 -RunRoot $run.Root
            $request = Get-AutomationDriftRequest -PackageRoot $run.Root -ValidationId $ValidationId -AutomationAccountResourceId $AutomationAccountResourceId -EnvironmentName $EnvironmentName -ExpectedApprovalSha256 $ExpectedApprovalSha256
            Assert-MaesterDriftTenantContext -ExpectedTenantId $request.TenantId
            $parameters = $request.Parameters
            $receipt = Initialize-MaesterDriftInput @parameters -InputRoot $request.InputRoot -StagingParent $run.StagingParent
            Assert-MaesterDriftSuite -SuitePath $SuitePath | Out-Null
            # Claim before comparison. The caller must supply an atomic create-only claim.
            $claimAccepted = & $Claim $receipt.RunId $ExpectedArchiveSha256
            if ($claimAccepted -isnot [bool]) { throw 'drift.claimInvalid' }
            if (-not $claimAccepted) { throw 'drift.runAlreadyClaimed' }
            if ([datetimeoffset]::UtcNow -gt $receipt.ExpiresAt) { throw 'drift.inputFreshness' }
            $invocation = @{}
            foreach ($key in $MaesterInvokeParameters.Keys) { $invocation[$key] = $MaesterInvokeParameters[$key] }
            $invocation.PesterConfiguration = [PesterConfiguration]::ShallowClone($MaesterInvokeParameters.PesterConfiguration)
            try {
                [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $receipt.StageRoot, 'Process')
                $executionParameters = @{
                    Receipt = $receipt; RunRoot = $run.Root; OutputParent = $run.OutputParent
                    TestsPath = $TestsPath; SuitePath = $SuitePath; MaesterInvokeParameters = $invocation
                }
                $result = Invoke-MaesterApprovedDrift @executionParameters
            }
            finally {
                $restore = if ($null -eq $oldDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $oldDriftRoot }
                [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restore, 'Process')
            }
            $packageRoot = Join-Path $run.Root 'ApprovedDrift'
            Remove-DriftOwnedDirectory -Path $packageRoot -Parent $run.Root -LeafPattern '^ApprovedDrift\z'
            if (Test-Path -LiteralPath $receipt.StageRoot) { throw 'drift.stagingCleanupFailed' }
            try { $null = & $Publish $receipt.RunId $result }
            catch { throw 'drift.publicationFailed' }
            [pscustomobject]@{ RunId = $receipt.RunId; CaseCount = $receipt.CaseCount; Comparison = 'verified'; Publication = 'completed' }
        }
        finally {
            $restore = if ($null -eq $oldDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $oldDriftRoot }
            [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restore, 'Process')
            Remove-DriftOwnedDirectory -Path $run.Root -Parent $run.Parent -LeafPattern ('^' + [regex]::Escape($run.Leaf) + '\z')
        }
    }
    finally {
        if ($runtimeGateHeld) { $runtimeGate.ReleaseMutex() }
        $runtimeGate.Dispose()
    }
}

Export-ModuleMember -Function Add-AutomationDriftPackage, Get-AutomationDriftRequest, New-AutomationDriftArchive, Invoke-AutomationDriftAssessment
