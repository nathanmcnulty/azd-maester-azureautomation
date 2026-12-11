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
        [string]$EnvironmentName
    )
    # The approved job must supply its explicit validation request identifier.
    if ([string]::IsNullOrEmpty($ValidationId)) { return }
    $directory = Join-Path $PackageRoot 'ApprovedDrift'
    if (-not (Test-Path -LiteralPath $directory)) { throw 'drift.approvedPackageMissing' }
    $approval = (Read-AutomationDriftApproval -Path (Join-Path $directory 'approval.json')).Value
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

Export-ModuleMember -Function Add-AutomationDriftPackage, Get-AutomationDriftRequest
