BeforeAll {
  $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'project')).FullName
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../scripts') -Destination $root -Recurse
  $hook = Join-Path $root 'scripts/Run-AzdPreDown.ps1'
  $bin = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'bin')).FullName
  $stub = Join-Path $bin 'az-stub.ps1'
  $harness = Join-Path $TestDrive 'predown-process.ps1'
  $sub = '11111111-1111-4111-8111-111111111111'
  $principal = '44444444-4444-4444-8444-444444444444'
  $azurePrefix = "/subscriptions/$sub/providers/Microsoft.Authorization/roleAssignments/"
  $azureIds = @("${azurePrefix}22222222-2222-4222-8222-222222222222", "${azurePrefix}33333333-3333-4333-8333-333333333333")
  $directory = 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments/directory-'
  $exchange = "https://graph.microsoft.com/v1.0/servicePrincipals/$principal/appRoleAssignments/exchange-"
  $resourceList = "az resource list --resource-group rg-test --resource-type Microsoft.Web/sites --query [].name -o tsv --subscription $sub"
  $graphToken = "az account get-access-token --subscription $sub --resource https://graph.microsoft.com/ --query accessToken -o tsv"
  $armToken = "az account get-access-token --subscription $sub --resource https://management.azure.com/ --query accessToken -o tsv"
  $locks = "GET https://management.azure.com/subscriptions/$sub/resourceGroups/rg-test/providers/Microsoft.Authorization/locks?api-version=2016-09-01"
  $tools = @{
    azdRead = 'azd env get-values --output json'
    directory = @($graphToken, "DELETE ${directory}first", "DELETE ${directory}second")
    azure = @(foreach ($id in $azureIds) { "az role assignment delete --ids $id --subscription $sub" })
    exchange = @($graphToken, "DELETE ${exchange}first", "DELETE ${exchange}second")
    later = @($resourceList, $armToken, $locks)
  }
  $fixtures = Join-Path $TestDrive 'provider-fixture.json'
  @{
    selected = @{
      AZURE_ENV_NAME = 'cleanup-test'; AZURE_SUBSCRIPTION_ID = $sub; AZURE_RESOURCE_GROUP = 'rg-test'
      TEAMS_READER_ROLE_ASSIGNMENT_IDS = '["directory-first","directory-second"]'
      AZURE_ROLE_ASSIGNMENT_IDS = ConvertTo-Json -InputObject $azureIds -Compress
      EXO_APPROLE_ASSIGNMENT_IDS = '["exchange-first","exchange-second"]'; AUTOMATION_MI_PRINCIPAL_ID = $principal
    }
    calls = $tools
  } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $fixtures
  Set-Content -LiteralPath $stub -Value @'
param([string]$Tool)
$fixture = Get-Content -LiteralPath $env:TEST_PREDOWN_FIXTURE -Raw | ConvertFrom-Json
$trace = "$Tool $($args -join ' ')"
Add-Content -LiteralPath $env:TEST_PREDOWN_TRACE -Value $trace
$mode = $env:TEST_PREDOWN_MODE
switch -CaseSensitive ($trace) {
  ($fixture.calls.azdRead) {
    if ($mode -eq 'managed') { $fixture.selected | Add-Member MAESTER_INFRASTRUCTURE_OWNERSHIP_ID 'retained' }
    if ($mode -eq 'wrong-default') { $fixture.selected.AZURE_ENV_NAME = 'other-test' }
    $fixture.selected | ConvertTo-Json -Compress
    exit 0
  }
  ($fixture.calls.azure[0]) { if ($mode -eq 'azure') { exit 1 }; exit 0 }
  ($fixture.calls.azure[1]) { exit 0 }
  ($fixture.calls.directory[0]) { 'offline-graph-token'; exit 0 }
  ($fixture.calls.later[0]) { if ($mode -eq 'unrelated') { exit 1 }; exit 0 }
  ($fixture.calls.later[1]) { 'offline-arm-token'; exit 0 }
}
throw 'Unexpected CLI request to the offline transport'
'@
  Set-Content -LiteralPath $harness -Value @'
param([string]$Hook)
$PSStyle.OutputRendering = 'PlainText'
function global:Invoke-RestMethod {
  param($Method, $Uri, $Headers)
  $fixture = Get-Content -LiteralPath $env:TEST_PREDOWN_FIXTURE -Raw | ConvertFrom-Json
  $trace = "$Method $Uri"
  Add-Content -LiteralPath $env:TEST_PREDOWN_TRACE -Value $trace
  if ($Method -ceq 'DELETE' -and $Headers.Authorization -ceq 'Bearer offline-graph-token') {
    switch -CaseSensitive ($trace) {
      ($fixture.calls.directory[1]) {
        if ($env:TEST_PREDOWN_MODE -eq 'teams') { throw [Net.Http.HttpRequestException]::new('Offline denial', $null, [Net.HttpStatusCode]::Forbidden) }
        return
      }
      ($fixture.calls.exchange[1]) {
        if ($env:TEST_PREDOWN_MODE -eq 'exchange') { throw [Net.Http.HttpRequestException]::new('Offline missing response', $null, [Net.HttpStatusCode]::NotFound) }
        return
      }
      ($fixture.calls.directory[2]) { return }
      ($fixture.calls.exchange[2]) { return }
    }
  }
  if ($trace -ceq $fixture.calls.later[2] -and $Headers.Authorization -ceq 'Bearer offline-arm-token') { return @{ value = @() } }
  throw 'Unexpected REST request to the offline transport'
}
& $Hook
'@
  foreach ($tool in 'azd', 'az') {
    if ($IsWindows) {
      Set-Content -LiteralPath (Join-Path $bin "$tool.cmd") -Encoding ascii -Value @"
@echo off
"$PSHOME\pwsh.exe" -NoLogo -NoProfile -NonInteractive -File "$stub" $tool %*
exit /b %ERRORLEVEL%
"@
    }
    else {
      $launcher = Join-Path $bin $tool
      $quotedPwsh = "'" + (Join-Path $PSHOME 'pwsh').Replace("'", "'\''") + "'"
      $quotedStub = "'" + $stub.Replace("'", "'\''") + "'"
      Set-Content -LiteralPath $launcher -Value ('#!/bin/sh' + "`n" + 'exec ' + $quotedPwsh + ' -NoLogo -NoProfile -NonInteractive -File ' + $quotedStub + ' ' + $tool + ' "$@"')
      & chmod +x $launcher
    }
  }
}

Describe 'Registered Automation predown process' {
  It 'returns the expected process result with unchanged attempts for <Mode>' -ForEach @(
    @{ Mode = 'azure'; ExitCode = 1; WarningPattern = 'Failed to remove Azure RBAC role assignment id' }
    @{ Mode = 'teams'; ExitCode = 1; WarningPattern = 'Failed to remove Teams Reader role assignment id' }
    @{ Mode = 'exchange'; ExitCode = 1; WarningPattern = 'Failed to remove Exchange appRoleAssignment id' }
    @{ Mode = 'success'; ExitCode = 0; WarningPattern = $null }
    @{ Mode = 'unrelated'; ExitCode = 0; WarningPattern = 'Unable to list Web Apps' }
    @{ Mode = 'managed'; ExitCode = 1; WarningPattern = $null }
    @{ Mode = 'wrong-default'; ExitCode = 1; WarningPattern = $null }
  ) {
    $trace = Join-Path $TestDrive "$Mode.trace"
    $overrides = @{
      PATH = "$bin$([IO.Path]::PathSeparator)$env:PATH"; AZURE_ENV_NAME = 'cleanup-test'
      TEST_PREDOWN_MODE = $Mode; TEST_PREDOWN_TRACE = $trace; TEST_PREDOWN_FIXTURE = $fixtures
      MAESTER_INFRASTRUCTURE_OWNERSHIP_ID = $null; MAESTER_OWNED_RESOURCE_IDS = $null; MAESTER_OWNED_LOCK_IDS = $null
    }
    $prior = @{}
    foreach ($name in $overrides.Keys) {
      $prior[$name] = [Environment]::GetEnvironmentVariable($name)
      if ($null -eq $overrides[$name]) { Remove-Item -LiteralPath "env:$name" -ErrorAction Ignore }
      else { Set-Item -LiteralPath "env:$name" -Value $overrides[$name] }
    }
    try {
      $output = & pwsh -NoLogo -NoProfile -NonInteractive -File $harness -Hook $hook 2>&1
      $exit = $LASTEXITCODE
    }
    finally {
      foreach ($name in $prior.Keys) {
        if ($null -eq $prior[$name]) { Remove-Item -LiteralPath "env:$name" -ErrorAction Ignore }
        else { Set-Item -LiteralPath "env:$name" -Value $prior[$name] }
      }
    }
    $allOutput = $output -join "`n"
    if ($Mode -in 'managed', 'wrong-default') {
      (Get-Content -LiteralPath $trace) -join "`n" | Should -BeExactly $tools.azdRead
      $allOutput | Should -Match $(if ($Mode -eq 'managed') { 'Managed Maester ownership evidence' } else { 'default azd environment differs' })
    }
    else {
      $expected = @($tools.azdRead, $tools.azdRead) + $tools.directory + $tools.azure + $tools.exchange + $tools.later
      (Get-Content -LiteralPath $trace) -join "`n" | Should -BeExactly ($expected -join "`n") -Because $allOutput
      if ($WarningPattern) { $allOutput | Should -Match $WarningPattern }
      $exit | Should -Be $ExitCode -Because $allOutput
      if ($Mode -in 'azure', 'teams', 'exchange') {
        $allOutput | Should -Match 'role assignment deletion was unconfirmed'
        $allOutput | Should -Match $(switch ($Mode) { 'azure' { [regex]::Escape($azureIds[0]) }; 'teams' { "'directory-first'" }; 'exchange' { "'exchange-first'" } })
      }
      else { $allOutput | Should -Not -Match 'role assignment deletion was unconfirmed' }
    }
    if ($Mode -in 'managed', 'wrong-default') { $exit | Should -Be $ExitCode -Because $allOutput }
  }
}
