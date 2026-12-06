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

function Get-MaesterGraphAssignmentList {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$PrincipalObjectId,
    [scriptblock]$InvokeRequest
  )

  $principalGuid = [guid]::Empty
  if (-not [guid]::TryParse($PrincipalObjectId, [ref]$principalGuid) -or $principalGuid -eq [guid]::Empty) {
    throw 'PrincipalObjectId must be a non-empty GUID.'
  }
  $PrincipalObjectId = $principalGuid.ToString()

  $collectionUri = "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalObjectId/appRoleAssignments"
  $nextUri = "${collectionUri}?`$top=999"
  $visited = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  $assignments = [System.Collections.Generic.List[object]]::new()
  while ($nextUri) {
    $pageUri = $null
    if (-not [uri]::TryCreate($nextUri, [UriKind]::Absolute, [ref]$pageUri) -or
        $pageUri.Scheme -ne 'https' -or $pageUri.Host -ne 'graph.microsoft.com' -or
        $pageUri.Port -ne 443 -or $pageUri.UserInfo -or $pageUri.Fragment -or
        $pageUri.AbsolutePath -cne ([uri]$collectionUri).AbsolutePath) {
      throw 'Graph assignment continuation does not target the expected secure collection.'
    }
    if ($visited.Count -ge 100 -or -not $visited.Add($nextUri)) {
      throw 'Graph assignment pagination exceeded its limit or repeated a page.'
    }
    $page = if ($InvokeRequest) {
      & $InvokeRequest 'GET' $nextUri $TenantId
    }
    else {
      Invoke-GraphRestRequest -Method GET -Uri $nextUri -TenantId $TenantId
    }
    if ($null -eq $page -or -not $page.PSObject.Properties['value'] -or $null -eq $page.value) {
      throw 'Graph assignment response is missing its value collection.'
    }
    foreach ($assignment in @($page.value)) {
      $assignments.Add($assignment)
    }
    $nextUri = if ($page.PSObject.Properties['@odata.nextLink']) { [string]$page.'@odata.nextLink' } else { $null }
  }
  return $assignments.ToArray()
}

function Get-MaesterGraphRoleInventory {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$PrincipalObjectId,
    [scriptblock]$InvokeRequest
  )

  $principalGuid = [guid]::Empty
  if (-not [guid]::TryParse($PrincipalObjectId, [ref]$principalGuid) -or $principalGuid -eq [guid]::Empty) {
    throw 'PrincipalObjectId must be a non-empty GUID.'
  }
  $PrincipalObjectId = $principalGuid.ToString()

  $spUri = "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'"
  $graphSpLookup = if ($InvokeRequest) {
    & $InvokeRequest 'GET' $spUri $TenantId
  }
  else {
    Invoke-GraphRestRequest -Method GET -Uri $spUri -TenantId $TenantId
  }
  if ($null -eq $graphSpLookup -or -not $graphSpLookup.PSObject.Properties['value'] -or
      @($graphSpLookup.value).Count -ne 1 -or
      ($graphSpLookup.PSObject.Properties['@odata.nextLink'] -and $graphSpLookup.'@odata.nextLink')) {
    throw 'Exactly one Microsoft Graph service principal must be returned to compute the consent plan.'
  }
  $graphSp = $graphSpLookup.value[0]
  if (-not $graphSp.PSObject.Properties['appId'] -or $graphSp.appId -ne '00000003-0000-0000-c000-000000000000' -or
      -not $graphSp.PSObject.Properties['id'] -or [string]::IsNullOrWhiteSpace([string]$graphSp.id)) {
    throw 'The returned service principal is not Microsoft Graph.'
  }

  $enabledRolesByValue = @{}
  $enabledRolesById = @{}
  foreach ($role in @($graphSp.appRoles | Where-Object {
      $null -ne $_ -and $_.PSObject.Properties['id'] -and $_.PSObject.Properties['value'] -and
      $_.id -and $_.value -and $_.isEnabled -and ($_.allowedMemberTypes -contains 'Application')
    })) {
    $enabledRolesByValue[[string]$role.value] = $role
    $enabledRolesById[[string]$role.id] = [string]$role.value
  }

  $allAssignments = @(Get-MaesterGraphAssignmentList -TenantId $TenantId -PrincipalObjectId $PrincipalObjectId -InvokeRequest $InvokeRequest)
  $graphAssignments = @($allAssignments | Where-Object {
    $null -ne $_ -and
    $_.PSObject.Properties['principalId'] -and [string]$_.principalId -eq $PrincipalObjectId -and
    $_.PSObject.Properties['resourceId'] -and [string]$_.resourceId -eq [string]$graphSp.id
  })

  $preExistingRoleValues = [System.Collections.Generic.List[string]]::new()
  $preExistingAssignmentIds = [System.Collections.Generic.List[string]]::new()
  foreach ($assignment in $graphAssignments) {
    $roleId = if ($assignment.PSObject.Properties['appRoleId']) { [string]$assignment.appRoleId } else { '' }
    if ($enabledRolesById.ContainsKey($roleId)) {
      $preExistingRoleValues.Add($enabledRolesById[$roleId])
    }
    elseif (-not [string]::IsNullOrWhiteSpace($roleId)) {
      $preExistingRoleValues.Add("unknown:$roleId")
    }
    if ($assignment.PSObject.Properties['id'] -and -not [string]::IsNullOrWhiteSpace([string]$assignment.id)) {
      $preExistingAssignmentIds.Add([string]$assignment.id)
    }
  }

  return [pscustomobject]@{
    ResourceServicePrincipalId = [string]$graphSp.id
    EnabledRolesByValue        = $enabledRolesByValue
    EnabledRolesById           = $enabledRolesById
    PreExistingAssignments     = $graphAssignments
    PreExistingRoleValues      = @($preExistingRoleValues | Sort-Object -Unique)
    PreExistingAssignmentIds   = @($preExistingAssignmentIds | Sort-Object -Unique)
  }
}

function New-MaesterGraphConsentPlan {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory)][guid]$PrincipalObjectId,
    [Parameter(Mandatory)][ValidateSet('Minimal', 'Extended')][string]$PermissionProfile,
    [Parameter(Mandatory = $false)][switch]$IncludeMailSend,
    [Parameter(Mandatory = $false)][AllowEmptyCollection()][string[]]$ExistingRoleValues = @(),
    [Parameter(Mandatory = $false)][AllowEmptyString()][string]$ResourceServicePrincipalId = ''
  )

  if ($TenantId -eq [guid]::Empty -or $PrincipalObjectId -eq [guid]::Empty) {
    throw 'A Graph consent plan requires non-empty tenant and principal GUIDs.'
  }

  $desired = @(Get-MaesterReviewedGraphRoles -PermissionProfile $PermissionProfile -IncludeMailSend:$IncludeMailSend)
  $allExisting = @($ExistingRoleValues | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
  $existingDesired = @($desired | Where-Object { $_ -in $allExisting } | Sort-Object -Unique)
  $preExistingExtra = @($allExisting | Where-Object { $_ -notin $desired } | Sort-Object -Unique)
  $missing = @($desired | Where-Object { $_ -notin $allExisting } | Sort-Object -Unique)

  $payload = [ordered]@{
    schemaVersion              = '1.0'
    maesterVersion             = '3.0.0'
    tenantId                   = $TenantId.ToString()
    principalObjectId          = $PrincipalObjectId.ToString()
    resourceServicePrincipalId = [string]$ResourceServicePrincipalId
    permissionProfile          = $PermissionProfile
    includeMailSend            = [bool]$IncludeMailSend
    desired                    = $desired
    existing                   = $existingDesired
    preExistingExtra           = $preExistingExtra
    missing                    = $missing
    removalPolicy              = 'PreserveExistingGrants'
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

  $existing = @()
  if ($Plan.PSObject.Properties['existing'] -and $null -ne $Plan.existing) {
    $existing += @($Plan.existing)
  }
  else {
    $existing += @($Plan.desired | Where-Object { $_ -notin @($Plan.missing) })
  }
  if ($Plan.PSObject.Properties['preExistingExtra'] -and $null -ne $Plan.preExistingExtra) {
    $existing += @($Plan.preExistingExtra)
  }
  $resourceSpId = if ($Plan.PSObject.Properties['resourceServicePrincipalId']) { [string]$Plan.resourceServicePrincipalId } else { '' }
  $recomputed = New-MaesterGraphConsentPlan `
    -TenantId $Plan.tenantId `
    -PrincipalObjectId $Plan.principalObjectId `
    -PermissionProfile $Plan.permissionProfile `
    -IncludeMailSend:([bool]$Plan.includeMailSend) `
    -ExistingRoleValues $existing `
    -ResourceServicePrincipalId $resourceSpId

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
    throw "Graph permission expansion requires approval of plan hash '$($Plan.planHash)'. Review the tenant, principal, profile, pre-existing grants, and missing roles, then rerun with -ApprovedGraphPlanHash (or MAESTER_APPROVED_GRAPH_PLAN_HASH)."
  }
}

Export-ModuleMember -Function Get-MaesterReviewedGraphRoles, Get-MaesterGraphAssignmentList, Get-MaesterGraphRoleInventory, New-MaesterGraphConsentPlan, Assert-MaesterGraphConsentApproval
