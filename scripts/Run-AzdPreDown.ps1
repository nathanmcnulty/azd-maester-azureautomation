#Requires -Version 7.6
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$environmentName = $env:AZURE_ENV_NAME
if ($environmentName -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z') {
  throw 'An explicit selected azd environment is required for Automation predown.'
}

$projectRoot = Split-Path $PSScriptRoot -Parent
Push-Location -LiteralPath $projectRoot
try {
  . (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
  $values = Assert-MaesterAzdEnvironmentContext -EnvironmentName $environmentName
  if (-not [string]::Equals($values['AZURE_ENV_NAME'], $environmentName, [StringComparison]::Ordinal)) {
    throw 'The default azd environment differs from the requested environment.'
  }

  $azdRoot = Join-Path $projectRoot '.azure'
  $environmentPath = Join-Path $azdRoot $environmentName
  foreach ($path in $azdRoot, $environmentPath) {
    try { $directory = Get-Item -LiteralPath $path -Force -ErrorAction Stop }
    catch [System.Management.Automation.ItemNotFoundException] { continue }
    if ($directory -isnot [IO.DirectoryInfo] -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw 'Cannot verify the local azd ownership directory for legacy predown.'
    }
  }
  $artifacts = if ([IO.Directory]::Exists($environmentPath)) {
    Get-ChildItem -LiteralPath $environmentPath -Force -ErrorAction Stop | Where-Object {
      $_.Name -imatch '\Amaester-(?:infrastructure|setup)-ownership\.json(?:\.|\z)'
    } | Select-Object -First 1
  }
  $ownershipOutputs = 'MAESTER_INFRASTRUCTURE_OWNERSHIP_ID', 'MAESTER_OWNED_RESOURCE_IDS', 'MAESTER_OWNED_LOCK_IDS'
  if ($artifacts -or ($ownershipOutputs | Where-Object {
        $values.Contains($_) -or $null -ne [Environment]::GetEnvironmentVariable($_)
      } | Select-Object -First 1)) {
    throw 'Managed Maester ownership evidence is present. Legacy predown is blocked. Preserve the ownership records and use the reviewed ownership workflow for this environment.'
  }

  $cleanupModule = Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-PreDownCleanup.psm1') -Force -PassThru
  & $cleanupModule {
    param([hashtable]$environmentValues)

    # Give the pinned helper the checked values in this invocation scope.
    function Get-AzdEnvironmentValues { $environmentValues }

    # Keep the pinned helper's cleanup attempts and warnings, then fail the azd hook if a tracked deletion failed.
    Invoke-MaesterStandardPreDownCleanup -ManagedIdentityPrincipalEnvName 'AUTOMATION_MI_PRINCIPAL_ID' -WarningVariable cleanupWarnings
    $failedRoleDeletion = $cleanupWarnings | Where-Object {
      $_.Message -cmatch "\AFailed to remove (Azure RBAC role assignment|Teams Reader role assignment|Exchange appRoleAssignment) id '"
    } | Select-Object -First 1
    if ($failedRoleDeletion) {
      throw "Predown role assignment deletion was unconfirmed for azd environment '$($environmentValues['AZURE_ENV_NAME'])'. Follow docs/legacy-predown-recovery.md to verify exact assignment IDs before retrying."
    }
  } $values
} finally { Pop-Location }
