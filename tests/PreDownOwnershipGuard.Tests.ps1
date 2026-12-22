BeforeAll {
  $script:repoRoot = Split-Path $PSScriptRoot -Parent
  $script:savedCommands = @{}
  foreach ($name in 'az','azd','Invoke-RestMethod','Start-Sleep') {
    $savedCommands[$name] = (Get-Item "function:global:$name" -ErrorAction Ignore).ScriptBlock
  }
}

Describe 'Automation legacy predown ownership boundary' {
  BeforeEach {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $root
    Copy-Item (Join-Path $repoRoot 'scripts') $root -Recurse
    $environmentPath = Join-Path $root '.azure/audit-test'
    $null = New-Item -ItemType Directory -Path $environmentPath
    $script:previousEnv = $env:AZURE_ENV_NAME
    $env:AZURE_ENV_NAME = 'audit-test'
    $global:LegacyDownTest = @{
      Values = [ordered]@{ AZURE_ENV_NAME = 'audit-test'; AZURE_SUBSCRIPTION_ID = '22222222-2222-4222-8222-222222222222'; AZURE_RESOURCE_GROUP = 'rg-audit-test' }
      Writes = [Collections.Generic.List[string]]::new(); Reads = [Collections.Generic.List[string]]::new()
      LockId = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/rg-audit-test/providers/Microsoft.Authorization/locks/fixture'
    }
    function global:azd {
      $global:LASTEXITCODE = 0
      if (($args -join ' ') -ceq 'env get-values --output json') { return $global:LegacyDownTest.Values | ConvertTo-Json -Compress }
      throw 'Unexpected azd request in fixture'
    }
    function global:az {
      $global:LASTEXITCODE = 0
      $request = $args -join ' '
      if ($request.StartsWith('resource list ') -or $request.StartsWith('account get-access-token ')) {
        $global:LegacyDownTest.Reads.Add($request)
        if ($args[0] -ceq 'account') { 'offline-token' }
        return
      }
      if ($request.StartsWith('lock delete ')) { $global:LegacyDownTest.Writes.Add($request); return }
      throw 'Unexpected az request in fixture'
    }
    function global:Invoke-RestMethod {
      param($Method,$Uri,$Headers)
      if ($Method -ceq 'GET' -and $Uri -like 'https://management.azure.com/*/providers/Microsoft.Authorization/locks?*') {
        $global:LegacyDownTest.Reads.Add($Uri)
        return [pscustomobject]@{ value = @([pscustomobject]@{ id = $global:LegacyDownTest.LockId }) }
      }
      throw 'Unexpected ARM or Graph request in fixture'
    }
    function global:Start-Sleep { param($Seconds) }
    $entrypoint = Join-Path $root 'scripts/Run-AzdPreDown.ps1'
  }

  AfterEach {
    $env:AZURE_ENV_NAME = $previousEnv
    foreach ($name in 'az','azd','Invoke-RestMethod','Start-Sleep') {
      Remove-Item "function:global:$name" -ErrorAction Ignore
      if ($savedCommands[$name]) { Set-Item "function:global:$name" $savedCommands[$name] }
    }
    Remove-Variable LegacyDownTest -Scope Global -ErrorAction Ignore
    Remove-Module Maester-PreDownCleanup,Maester-Helpers -ErrorAction Ignore
  }

  It 'blocks the actual legacy entrypoint for managed <_> evidence' -ForEach @(
    'maester-infrastructure-ownership.json',
    'maester-infrastructure-ownership.json.create-observation',
    'maester-infrastructure-ownership.json.generation',
    'maester-infrastructure-ownership.json.0123456789abcdef0123456789abcdef.terminal',
    'maester-setup-ownership.json',
    'maester-setup-ownership.json.lock'
  ) {
    $path = Join-Path $environmentPath $_
    Set-Content -LiteralPath $path 'synthetic retained ownership bytes'
    $prior = (Get-FileHash -LiteralPath $path).Hash
    { & $entrypoint } | Should -Throw '*Managed Maester ownership evidence*'
    $global:LegacyDownTest.Writes.Count | Should -Be 0
    $global:LegacyDownTest.Reads.Count | Should -Be 0
    (Get-FileHash -LiteralPath $path).Hash | Should -BeExactly $prior
  }

  It 'blocks when managed output remains but the local receipts are missing' {
    $global:LegacyDownTest.Values['MAESTER_INFRASTRUCTURE_OWNERSHIP_ID'] = '11111111-1111-4111-8111-111111111111'
    { & $entrypoint } | Should -Throw '*Managed Maester ownership evidence*'
    $global:LegacyDownTest.Writes.Count | Should -Be 0
    $global:LegacyDownTest.Reads.Count | Should -Be 0
  }

  It 'stops when a managed ownership directory cannot be verified' {
    Remove-Item -LiteralPath $environmentPath
    $other = Join-Path $root '.azure/other'
    $null = New-Item -ItemType Directory -Path $other
    $null = New-Item -ItemType SymbolicLink -Path $environmentPath -Target $other
    { & $entrypoint } | Should -Throw '*Cannot verify the local azd ownership directory*'
    $global:LegacyDownTest.Writes.Count | Should -Be 0
    $global:LegacyDownTest.Reads.Count | Should -Be 0
  }

  It 'blocks a direct legacy invocation without an explicit azd environment' {
    $env:AZURE_ENV_NAME = $null
    { & $entrypoint } | Should -Throw '*explicit selected azd environment*'
    $global:LegacyDownTest.Writes.Count | Should -Be 0
    $global:LegacyDownTest.Reads.Count | Should -Be 0
  }

  It 'rejects a different default instead of calling legacy cleanup in it' {
    $global:LegacyDownTest.Values.AZURE_ENV_NAME = 'other'
    { & $entrypoint } | Should -Throw '*default azd environment differs*'
    $global:LegacyDownTest.Writes.Count | Should -Be 0
    $global:LegacyDownTest.Reads.Count | Should -Be 0
  }

  It 'preserves the legacy operation for a selected legacy environment' {
    $other = Join-Path $root '.azure/other'
    $null = New-Item -ItemType Directory -Path $other
    Set-Content -LiteralPath (Join-Path $other 'maester-infrastructure-ownership.json') 'other lifecycle'
    & $entrypoint
    $global:LegacyDownTest.Writes.Count | Should -Be 1
    $global:LegacyDownTest.Writes[0] | Should -Be "lock delete --ids $($global:LegacyDownTest.LockId) --subscription 22222222-2222-4222-8222-222222222222"
  }
}
