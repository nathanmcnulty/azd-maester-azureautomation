#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$PackageDirectory,
  [Parameter(Mandatory)][string]$StateDirectory,
  [Parameter(Mandatory)][guid]$JobId,
  [Parameter(Mandatory)][datetimeoffset]$FixtureTime,
  [Parameter(Mandatory)][ValidateSet('accepted','sender-loss','claim-loss','replay','not-fresh','wrong-job','unknown-read','moved-storage','wrong-recipient','expired','not-activated','wrong-principal','opaque-graph','missing-mail-role')][string]$Scenario
)
$ErrorActionPreference = 'Stop'
$runner = Join-Path $PSScriptRoot '../scripts/Invoke-MaesterAutomationRunbook.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$null)
if (Get-Module Maester, Microsoft.Graph.Authentication, Pester) { throw 'Use a fresh PowerShell process.' }
$moduleRoot = [IO.Directory]::CreateTempSubdirectory('mail-mock-modules-').FullName
try {
  foreach ($package in @{
      'Maester.2.2.0' = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C'
      'Pester.6.2.0' = 'E6AC7418D4F12500269AACA58AE56CF1CAAFBBF1AFA2CEC334E289D1CF50A239'
      'Microsoft.Graph.Authentication.2.41.0' = '42E8B7A8BBA6AFD1910510D8108C1871EE5D12C5A4818CC4C36CA406369A7AFD'
    }.GetEnumerator() | Sort-Object { if ($_.Key -like 'Maester.*') { 1 } else { 0 } }) {
    $archive = Join-Path $PackageDirectory "$($package.Key).nupkg"
    if ((Get-FileHash -LiteralPath $archive).Hash -cne $package.Value) { throw 'Locked package mismatch.' }
    $moduleDir = Join-Path $moduleRoot $package.Key
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $moduleDir)
    $name = $package.Key -replace '\.[0-9]+\.[0-9]+\.[0-9]+$', ''
    Import-Module (Join-Path $moduleDir "$name.psd1") -Force
  }
  foreach ($name in 'ConvertFrom-MaesterMailTimestamp','Get-MaesterFreshMailToken','Assert-MaesterFreshMailJob','New-MaesterMailClaim','Invoke-MaesterFreshMail') {
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
  }

  $attempts = [Collections.Generic.List[string]]::new()
  $tenant = '22222222-2222-4222-8222-222222222222'
  $principal = '33333333-3333-4333-8333-333333333333'
  $account = '/subscriptions/44444444-4444-4444-8444-444444444444/resourceGroups/rg-mail/providers/Microsoft.Automation/automationAccounts/aa-mail'
  $storage = $account -replace '/Microsoft.Automation/automationAccounts/aa-mail$', '/Microsoft.Storage/storageAccounts/mailfixture'
  $job = $JobId.ToString('D')
  $now = $FixtureTime
  $storageTime = $now.AddDays(-2).ToString('o')
  $providerJobTime = if ($Scenario -eq 'not-fresh') { $now.AddHours(-1) } else { $now.AddMinutes(-1) }
  $plan = @{
    JobId = $job; TenantId = $tenant; PrincipalId = $principal; AutomationAccountId = $account; StorageAccountId = $storage
    StorageCreatedUtc = $storageTime; Recipient = 'fixture@example.invalid'; ActivatedUtc = $now.AddMinutes(-2).ToString('o')
    ExpiresUtc = $now.AddMinutes(10).ToString('o')
  }
  if ($Scenario -eq 'expired') { $plan.ExpiresUtc = $FixtureTime.AddMinutes(-1).ToString('o') }
  if ($Scenario -eq 'not-activated') { $plan.ActivatedUtc = $FixtureTime.AddMinutes(5).ToString('o') }
  $actual = if ($Scenario -eq 'wrong-job') { [guid]::NewGuid() } else { $JobId }
  $PSPrivateMetadata = @{ JobId = @{ Guid = $actual } }

  function Get-AzContext { @{ Account = @{ Type = 'ManagedService' }; Tenant = @{ Id = $tenant } } }
  function Get-MgContext { @{ AuthType = 'ManagedIdentity'; Environment = 'Global'; TenantId = $tenant } }
  function Get-PlainToken {
    param($ResourceUrl,$ExpectedTenantId)
    if ($ExpectedTenantId -ne $tenant) { throw 'Wrong token tenant' }
    if ($Scenario -eq 'opaque-graph' -and $ResourceUrl -like '*graph*') { return 'opaque' }
    $oid = if ($Scenario -eq 'wrong-principal') { $tenant } else { $principal }
    $claims = @{ tid = $tenant; oid = $oid; aud = $ResourceUrl }
    if ($Scenario -ne 'missing-mail-role') { $claims.roles = @('Mail.Send') }
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return "fixture.$payload.signature"
  }
  function Invoke-RestMethod {
    param($Method,$Uri,$Headers,$MaximumRedirection,$MaximumRetryCount,$TimeoutSec)
    if ($Method -ne 'Get' -or $MaximumRetryCount -ne 0 -or $MaximumRedirection -ne 0) { throw 'Unexpected ARM transport' }
    if ($Scenario -eq 'unknown-read') { throw 'Mock access denied' }
    switch -Wildcard ($Uri) {
      "https://management.azure.com$script:account/jobs/$($script:job)?*" {
        return [pscustomobject]@{ id = "$script:account/jobs/$script:job"; properties = @{ jobId = $script:job; creationTime = $script:providerJobTime; runbook = @{ name = "maester-mail-$script:job" }; status = 'Running' } }
      }
      "https://management.azure.com$($script:storage)?*" {
        $created = if ($Scenario -eq 'moved-storage') { $script:now.AddDays(-1).ToString('o') } else { $script:storageTime }
        return [pscustomobject]@{ id = $script:storage; properties = @{ creationTime = $created; allowBlobPublicAccess = $false } }
      }
      "https://management.azure.com$($script:account)?*" {
        return [pscustomobject]@{ id = $script:account; identity = @{ type = 'SystemAssigned'; tenantId = $script:tenant; principalId = $script:principal } }
      }
      default { throw 'Unexpected ARM URI' }
    }
  }
  function Invoke-WebRequest {
    param($Method,$Uri,$Headers,$ContentType,$Body,[switch]$SkipHttpErrorCheck,$MaximumRedirection,$MaximumRetryCount,$TimeoutSec)
    if ($MaximumRetryCount -ne 0 -or $MaximumRedirection -ne 0) { throw 'Retry or redirect was requested' }
    $claim = Join-Path $StateDirectory "$script:job.claim"
    if ($Method -eq 'Put' -and $Uri -ceq "https://mailfixture.blob.core.windows.net/latest/mail-claims/azure-automation/$script:job.json") {
      $script:attempts.Add('claim')
      if ($Headers['If-None-Match'] -cne '*' -or -not $Headers['x-ms-date'] -or $Headers['x-ms-meta-maesterclaim'] -cne 'v1') { throw 'Invalid claim request' }
      if (Test-Path -LiteralPath $claim) { return @{ StatusCode = 412; Headers = @{ 'x-ms-error-code' = 'ConditionNotMet' } } }
      $handle = [IO.File]::Open($claim, [IO.FileMode]::CreateNew)
      $handle.Dispose()
      if ($Scenario -eq 'claim-loss') { throw 'Response lost after claim' }
      return @{ StatusCode = 201; Headers = @{} }
    }
    if ($Method -eq 'Head' -and $Uri -ceq "https://mailfixture.blob.core.windows.net/latest/mail-claims/azure-automation/$script:job.json" -and (Test-Path -LiteralPath $claim)) {
      return @{ StatusCode = 200; Headers = @{ 'x-ms-meta-maesterclaim' = 'v1' } }
    }
    if ($Method -eq 'Post' -and $Uri -ceq 'https://graph.microsoft.com/v1.0/users/fixture%40example.invalid/sendMail') {
      $script:attempts.Add('dispatch')
      $payload = ConvertFrom-Json -InputObject $Body
      if ($payload.message.subject -cne 'Maester Test Results' -or
          $payload.message.toRecipients[0].emailAddress.address -cne $script:plan.Recipient -or
          ($payload.saveToSentItems -isnot [bool] -or $payload.saveToSentItems) -or $payload.message.body.content -notlike '*FixturePolicy*' -or
          -not (Test-Path -LiteralPath $claim)) { throw 'Envelope or claim mismatch' }
      [IO.File]::AppendAllText((Join-Path $StateDirectory 'attempts.txt'), "$script:job`n")
      if ($Scenario -eq 'sender-loss') { throw 'Response lost after mock accepted dispatch' }
      return @{ StatusCode = 202; Headers = @{} }
    }
    throw 'Unexpected mock transport'
  }

  $result = [pscustomobject]@{
    TenantName = 'Fixture'; TenantId = $tenant; CurrentVersion = '2.2.0'; LatestVersion = '2.2.0'
    TotalCount = 1; PassedCount = 0; FailedCount = 1; NotRunCount = 0; SkippedCount = 0; InvestigateCount = 0
    Tests = @(@{ Name = 'FixturePolicy'; Result = 'Failed' })
  }
  $recipient = if ($Scenario -eq 'wrong-recipient') { 'wrong@example.invalid' } else { $plan.Recipient }
  $outcome = try { Invoke-MaesterFreshMail -Plan $plan -Recipient $recipient -Assessment $result } catch { $_.Exception.Message }
  $expected = @{
    accepted = 'submission acknowledged'; 'sender-loss' = 'assessment.mailDispatchFailed'; 'claim-loss' = 'assessment.mailClaimUnverified'
    replay = 'claim already exists'; 'not-fresh' = 'assessment.mailFreshnessUnverified'; 'wrong-job' = 'assessment.mailFreshnessUnverified'
    'unknown-read' = 'assessment.mailFreshnessUnverified'; 'moved-storage' = 'assessment.mailFreshnessUnverified'; 'wrong-recipient' = 'assessment.mailFreshnessUnverified'; expired = 'assessment.mailFreshnessUnverified'; 'not-activated' = 'assessment.mailFreshnessUnverified'; 'wrong-principal' = 'assessment.mailFreshnessUnverified';
    'opaque-graph' = 'assessment.mailPreparationFailed'; 'missing-mail-role' = 'assessment.mailPreparationFailed'
  }
  $expectedAttempts = switch ($Scenario) {
    { $_ -in 'accepted','sender-loss' } { 'claim,dispatch' }
    { $_ -in 'claim-loss','replay' } { 'claim' }
    default { '' }
  }
  if ($outcome -notlike "*$($expected[$Scenario])*" -or ($attempts -join ',') -cne $expectedAttempts) {
    $Error | Select-Object -First 4 | ForEach-Object { Write-Host $_.Exception.Message }
    throw "Fixture $Scenario failed. Outcome=$outcome Attempts=$($attempts -join ',')"
  }
  [pscustomobject]@{ Scenario = $Scenario; SendCalls = @($attempts | Where-Object { $_ -eq 'dispatch' }).Count; Outcome = $outcome } | ConvertTo-Json -Compress
}
finally { Remove-Item -LiteralPath $moduleRoot -Recurse -Force }
