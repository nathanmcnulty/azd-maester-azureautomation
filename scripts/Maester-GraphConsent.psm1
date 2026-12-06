Set-StrictMode -Version Latest

# Reviewed least-privilege Microsoft Graph application roles for Azure Automation.
# Maester 3.0.0's nine additional delegated scope names (AccessReview.Read.All,
# AuditLog.Read.All, DeviceManagementApps.Read.All, EntitlementManagement.Read.All,
# NetworkAccess.Read.All, OnPremDirectorySynchronization.Read.All,
# OrgSettings-AppsAndServices.Read.All, OrgSettings-Forms.Read.All,
# RoleManagementAlert.Read.Directory), preview roles, ReportSettings.ReadWrite.All,
# and Mail.Send are intentionally excluded from default read-only assessment profiles.
$script:MinimalGraphRoles = @(
  'Directory.Read.All',
  'DirectoryRecommendations.Read.All',
  'IdentityRiskEvent.Read.All',
  'Policy.Read.All',
  'Policy.Read.ConditionalAccess',
  'RoleManagement.Read.All',
  'Reports.Read.All',
  'UserAuthenticationMethod.Read.All'
)

$script:ExtendedGraphRoles = @(
  'DeviceManagementConfiguration.Read.All',
  'DeviceManagementServiceConfig.Read.All',
  'DeviceManagementManagedDevices.Read.All',
  'DeviceManagementRBAC.Read.All',
  'PrivilegedAccess.Read.AzureAD',
  'ReportSettings.Read.All',
  'RoleEligibilitySchedule.Read.Directory',
  'SecurityIdentitiesHealth.Read.All',
  'SecurityIdentitiesSensors.Read.All',
  'SharePointTenantSettings.Read.All',
  'ThreatHunting.Read.All'
)

function Get-MaesterReviewedGraphRoles {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Minimal', 'Extended')]
    [string]$PermissionProfile = 'Extended',

    [Parameter(Mandatory = $false)]
    [switch]$IncludeMailSend
  )

  $roles = if ($PermissionProfile -eq 'Minimal') {
    @($script:MinimalGraphRoles)
  }
  else {
    @($script:MinimalGraphRoles + $script:ExtendedGraphRoles)
  }
  if ($IncludeMailSend) {
    $roles += 'Mail.Send'
  }
  return @($roles | Sort-Object -Unique)
}

function New-MaesterGraphConsentPlan {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory)][guid]$PrincipalObjectId,
    [Parameter(Mandatory)][ValidateSet('Minimal', 'Extended')][string]$PermissionProfile,
    [Parameter(Mandatory = $false)][switch]$IncludeMailSend,
    [Parameter(Mandatory = $false)][AllowEmptyCollection()][string[]]$ExistingRoleValues = @()
  )

  if ($TenantId -eq [guid]::Empty -or $PrincipalObjectId -eq [guid]::Empty) {
    throw 'A Graph consent plan requires non-empty tenant and principal GUIDs.'
  }

  $desired = @(Get-MaesterReviewedGraphRoles -PermissionProfile $PermissionProfile -IncludeMailSend:$IncludeMailSend)
  $existing = @($ExistingRoleValues | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
  $missing = @($desired | Where-Object { $_ -notin $existing } | Sort-Object -Unique)

  $payload = [ordered]@{
    schemaVersion     = '1.0'
    maesterVersion    = '3.0.0'
    tenantId          = $TenantId.ToString()
    principalObjectId = $PrincipalObjectId.ToString()
    permissionProfile = $PermissionProfile
    includeMailSend   = [bool]$IncludeMailSend
    desired           = $desired
    missing           = $missing
    removalPolicy     = 'PreserveExistingGrants'
  }
  $canonical = $payload | ConvertTo-Json -Depth 20 -Compress -WarningAction Stop
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($canonical))).ToLowerInvariant()
  $payload['planHash'] = $hash
  return [pscustomobject]$payload
}

function Assert-MaesterGraphConsentApproval {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Plan,
    [AllowEmptyString()][string]$ApprovedPlanHash
  )

  $existing = @($Plan.desired | Where-Object { $_ -notin @($Plan.missing) })
  $recomputed = New-MaesterGraphConsentPlan `
    -TenantId $Plan.tenantId `
    -PrincipalObjectId $Plan.principalObjectId `
    -PermissionProfile $Plan.permissionProfile `
    -IncludeMailSend:([bool]$Plan.includeMailSend) `
    -ExistingRoleValues $existing

  if ($Plan.schemaVersion -cne '1.0' -or
      $Plan.maesterVersion -cne '3.0.0' -or
      $Plan.removalPolicy -cne 'PreserveExistingGrants' -or
      $recomputed.planHash -cne $Plan.planHash) {
    throw 'The Graph consent plan was modified after generation. Build and review a fresh plan.'
  }

  if (@($Plan.missing).Count -eq 0) {
    return
  }

  if ($ApprovedPlanHash -cne $Plan.planHash) {
    throw "Graph permission expansion requires approval of plan hash '$($Plan.planHash)'. Review the tenant, principal, profile, and missing roles, then rerun with -ApprovedGraphPlanHash (or MAESTER_APPROVED_GRAPH_PLAN_HASH)."
  }
}

Export-ModuleMember -Function Get-MaesterReviewedGraphRoles, New-MaesterGraphConsentPlan, Assert-MaesterGraphConsentApproval
