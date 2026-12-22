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
    if ($mode -eq 'snapshot') {
      $reads = @(Get-Content -LiteralPath $env:TEST_PREDOWN_TRACE).Count
      if ($reads -eq 1) {
        $fixture.selected.AZURE_ROLE_ASSIGNMENT_IDS = (ConvertTo-Json -InputObject @((ConvertFrom-Json $fixture.selected.AZURE_ROLE_ASSIGNMENT_IDS)[1]) -Compress)
      } else {
        $fixture.selected | Add-Member MAESTER_OWNED_RESOURCE_IDS '[]'
        $fixture.selected.AZURE_ROLE_ASSIGNMENT_IDS = (ConvertTo-Json -InputObject @((ConvertFrom-Json $fixture.selected.AZURE_ROLE_ASSIGNMENT_IDS)[0]) -Compress)
      }
    }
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
  if ($env:TEST_PREDOWN_MODE -clike 'resume-*' -and $Method -ceq 'DELETE') {
    if ($trace -ceq $fixture.calls.directory[1]) {
      if (Test-Path -LiteralPath $env:TEST_PREDOWN_STATE) {
        throw [Net.Http.HttpRequestException]::new('Offline stale assignment', $null, [Net.HttpStatusCode]::NotFound)
      }
      Set-Content -LiteralPath $env:TEST_PREDOWN_STATE -Value 'directory-first absent'
      return
    }
    if ($trace -cin $fixture.calls.directory[2], $fixture.calls.exchange[1] -and $env:TEST_PREDOWN_MODE -cne 'resume-reconciled') {
      throw [Net.Http.HttpRequestException]::new('Offline denial', $null, [Net.HttpStatusCode]::Forbidden)
    }
  }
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
  function Invoke-PreDownProcess {
    param([string]$Mode, [string]$FixturePath, [string]$StatePath)
    $trace = Join-Path $TestDrive "$Mode.trace"
    $overrides = @{
      PATH = "$bin$([IO.Path]::PathSeparator)$env:PATH"; AZURE_ENV_NAME = 'cleanup-test'
      TEST_PREDOWN_MODE = $Mode; TEST_PREDOWN_TRACE = $trace; TEST_PREDOWN_FIXTURE = $FixturePath; TEST_PREDOWN_STATE = $StatePath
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
    return @{ Trace = $trace; Output = $output; ExitCode = $exit }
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
    $outcome = Invoke-PreDownProcess -Mode $Mode -FixturePath $fixtures
    $trace = $outcome.Trace
    $output = $outcome.Output
    $exit = $outcome.ExitCode
    $allOutput = $output -join "`n"
    if ($Mode -in 'managed', 'wrong-default') {
      (Get-Content -LiteralPath $trace) -join "`n" | Should -BeExactly $tools.azdRead
      $allOutput | Should -Match $(if ($Mode -eq 'managed') { 'Managed Maester ownership evidence' } else { 'default azd environment differs' })
    }
    else {
      $expected = @($tools.azdRead) + $tools.directory + $tools.azure + $tools.exchange + $tools.later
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
  It 'continues only after manual reconciliation of a verified stale ID in the same environment' {
    $state = Join-Path $TestDrive 'provider-state'
    $selected = Join-Path $TestDrive 'selected-fixture.json'
    $wrong = Join-Path $TestDrive 'other-default-fixture.json'
    $fixture = Get-Content -LiteralPath $fixtures -Raw | ConvertFrom-Json -AsHashtable
    $fixture.selected.TEAMS_READER_ROLE_ASSIGNMENT_IDS = '["directory-first","directory-second"]'
    $fixture.selected.AZURE_ROLE_ASSIGNMENT_IDS = '[]'
    $fixture.selected.EXO_APPROLE_ASSIGNMENT_IDS = '["exchange-first"]'
    $fixture | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $selected
    $before = (Get-FileHash -LiteralPath $selected).Hash
    $calls = @($tools.azdRead) + $tools.directory + $tools.exchange[0..1] + $tools.later
    $first = Invoke-PreDownProcess -Mode 'resume-partial' -FixturePath $selected -StatePath $state
    $first.ExitCode | Should -Be 1
    ($first.Output -join "`n") | Should -Match "'exchange-first'"
    (Get-Content -LiteralPath $first.Trace) -join "`n" | Should -BeExactly ($calls -join "`n")

    $stale = Invoke-PreDownProcess -Mode 'resume-stale' -FixturePath $selected -StatePath $state
    $stale.ExitCode | Should -Be 1
    ($stale.Output -join "`n") | Should -Match "'directory-first'"
    (Get-Content -LiteralPath $stale.Trace) -join "`n" | Should -BeExactly ($calls -join "`n")
    (Get-FileHash -LiteralPath $selected).Hash | Should -BeExactly $before

    # Simulated authorized provider readback, then operator edits only the verified absent ID.
    Get-Content -LiteralPath $state | Should -BeExactly 'directory-first absent'
    $fixture.selected.TEAMS_READER_ROLE_ASSIGNMENT_IDS = '["directory-second"]'
    $fixture | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $selected
    $reconciledHash = (Get-FileHash -LiteralPath $selected).Hash
    $fixture.selected.AZURE_ENV_NAME = 'other-test'
    $fixture | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $wrong
    $differentDefault = Invoke-PreDownProcess -Mode 'resume-other-default' -FixturePath $wrong -StatePath $state
    $differentDefault.ExitCode | Should -Be 1
    (Get-Content -LiteralPath $differentDefault.Trace) | Should -BeExactly $tools.azdRead

    $reconciled = Invoke-PreDownProcess -Mode 'resume-reconciled' -FixturePath $selected -StatePath $state
    $reconciled.ExitCode | Should -Be 0
    $expected = $calls | Where-Object { $_ -cne $tools.directory[1] }
    (Get-Content -LiteralPath $reconciled.Trace) -join "`n" | Should -BeExactly ($expected -join "`n")
    (Get-FileHash -LiteralPath $selected).Hash | Should -BeExactly $reconciledHash
    ($first.Output -join "`n") | Should -Match 'docs/legacy-predown-recovery.md'
  }

  It 'uses only the checked environment snapshot for the actual cleanup process' {
    $outcome = Invoke-PreDownProcess -Mode 'snapshot' -FixturePath $fixtures
    $outcome.ExitCode | Should -Be 0
    $calls = @(Get-Content -LiteralPath $outcome.Trace)
    $calls | Should -Not -Contain $tools.azure[0]
    $expected = @($tools.azdRead) + $tools.directory + $tools.azure[1] + $tools.exchange + $tools.later
    $calls -join "`n" | Should -BeExactly ($expected -join "`n")
  }

}
