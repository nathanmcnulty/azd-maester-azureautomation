#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][guid]$JobId,
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][guid]$PrincipalId,
  [Parameter(Mandatory)][string]$AutomationAccountId,
  [Parameter(Mandatory)][string]$StorageAccountId,
  [Parameter(Mandatory)][datetimeoffset]$StorageCreatedUtc,
  [Parameter(Mandatory)][string]$Recipient,
  [Parameter(Mandatory)][datetimeoffset]$ActivatesUtc,
  [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$prefix = "\A/subscriptions/$guid/resourceGroups/[a-z0-9._()-]{1,90}/providers"
$now = [datetimeoffset]::UtcNow
if ($JobId -eq [guid]::Empty -or $TenantId -eq [guid]::Empty -or $PrincipalId -eq [guid]::Empty -or
    $AutomationAccountId -notmatch "$prefix/Microsoft.Automation/automationAccounts/[a-z0-9-]{1,50}\z" -or
    $StorageAccountId -notmatch "$prefix/Microsoft.Storage/storageAccounts/[a-z0-9]{3,24}\z" -or
    ($StorageAccountId -split '/')[-1] -cnotmatch '\A[a-z0-9]{3,24}\z' -or
    $Recipient -cnotmatch '\A[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}\z' -or
    $ActivatesUtc -le $now -or $ActivatesUtc -gt $now.AddMinutes(30) -or
    $StorageCreatedUtc -eq [datetimeoffset]::MinValue -or $StorageCreatedUtc -gt $now) {
  throw 'assessment.mailFreshBindingInvalid'
}

$plan = [ordered]@{
  JobId               = $JobId.ToString('D')
  TenantId            = $TenantId.ToString('D')
  PrincipalId         = $PrincipalId.ToString('D')
  AutomationAccountId = $AutomationAccountId
  StorageAccountId    = $StorageAccountId
  StorageCreatedUtc   = $StorageCreatedUtc.ToUniversalTime().ToString('o')
  Recipient           = $Recipient
  ActivatedUtc        = $ActivatesUtc.ToUniversalTime().ToString('o')
  ExpiresUtc          = $ActivatesUtc.ToUniversalTime().AddHours(1).ToString('o')
}
$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($plan | ConvertTo-Json -Compress)))
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MaesterAutomationRunbook.ps1') -Raw
$marker = '$freshMailPlan = $null'
$index = $source.IndexOf($marker, [StringComparison]::Ordinal)
if ($index -lt 0 -or $source.LastIndexOf($marker, [StringComparison]::Ordinal) -ne $index) {
  throw 'assessment.mailFreshBindingMarkerInvalid'
}
$expression = '$freshMailPlan = ConvertFrom-Json -AsHashtable -DateKind String -InputObject ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' + $encoded + ''')))'
$rendered = $source.Remove($index, $marker.Length).Insert($index, $expression)
$file = [IO.File]::Open($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath), [IO.FileMode]::CreateNew)
try { $file.Write([Text.Encoding]::UTF8.GetBytes($rendered)) }
finally { $file.Dispose() }
[pscustomobject]@{
  RunbookName = "maester-mail-$($JobId.ToString('D'))"
  JobId = $JobId.ToString('D')
  ActivatedUtc = $plan.ActivatedUtc
  ExpiresUtc = $plan.ExpiresUtc
  SourceSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($rendered))).ToLowerInvariant()
}
