#Requires -Version 7.6

Describe 'Automation SWA offline source integration' {
  BeforeAll {
    $repoRoot = Split-Path -Parent $PSScriptRoot
  }

  It 'passes the registered preparation, callback and lifecycle CLI suite' {
    $node = Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $testPath = Join-Path $PSScriptRoot 'SwaViewer.test.cjs'
    $output = & $node.Source --test --test-reporter=tap $testPath 2>&1 | Out-String
    $LASTEXITCODE | Should -Be 0 -Because $output
    $output | Should -Match '(?m)^# tests [1-9][0-9]*\s*$'
    $output | Should -Match '(?m)^# fail 0\s*$'
    $output | Should -Match '(?m)^# skipped 0\s*$'
    $output | Should -Match '(?m)^# cancelled 0\s*$'
  }

  It 'enforces viewer selection for <scenario> at the <stage> read' -ForEach @(
    @{ scenario = 'saved SWA'; stage = 'initial'; saved = @{ INCLUDE_STATIC_WEB_APP = 'true' }; process = @{}; expected = '*no activated Automation host integration*' }
    @{ scenario = 'process SWA despite a saved false'; stage = 'initial'; saved = @{ INCLUDE_STATIC_WEB_APP = 'false' }; process = @{ INCLUDE_STATIC_WEB_APP = 'true' }; expected = '*no activated Automation host integration*' }
    @{ scenario = 'process SWA with saved App Service'; stage = 'initial'; saved = @{ INCLUDE_WEB_APP = 'true' }; process = @{ INCLUDE_STATIC_WEB_APP = 'true' }; expected = '*Select only one Maester report viewer*' }
    @{ scenario = 'a malformed SWA value'; stage = 'initial'; saved = @{ INCLUDE_STATIC_WEB_APP = @('true') }; process = @{}; expected = '*INCLUDE_STATIC_WEB_APP must be true or false*' }
    @{ scenario = 'an invalid process SWA flag'; stage = 'initial'; saved = @{}; process = @{ INCLUDE_STATIC_WEB_APP = 'yes' }; expected = '*INCLUDE_STATIC_WEB_APP must be true or false*' }
    @{ scenario = 'saved Caddy'; stage = 'initial'; saved = @{ INCLUDE_CONTAINER_WEB_APP = 'true' }; process = @{}; expected = '*reviewed signed worker and proxy image set*' }
    @{ scenario = 'a malformed Caddy value'; stage = 'initial'; saved = @{ INCLUDE_CONTAINER_WEB_APP = 'yes' }; process = @{}; expected = '*INCLUDE_CONTAINER_WEB_APP must be true or false*' }
    @{ scenario = 'saved SWA'; stage = 'selected'; saved = @{ INCLUDE_STATIC_WEB_APP = 'true' }; process = @{}; expected = '*no activated Automation host integration*' }
    @{ scenario = 'process App Service with selected SWA'; stage = 'selected'; saved = @{ INCLUDE_STATIC_WEB_APP = 'true' }; process = @{ INCLUDE_WEB_APP = 'true' }; expected = '*Select only one Maester report viewer*' }
    @{ scenario = 'selected Caddy with selected SWA'; stage = 'selected'; saved = @{ INCLUDE_STATIC_WEB_APP = 'true'; INCLUDE_CONTAINER_WEB_APP = 'true' }; process = @{}; expected = '*Select only one Maester report viewer*' }
    @{ scenario = 'a malformed selected SWA value'; stage = 'selected'; saved = @{ INCLUDE_STATIC_WEB_APP = $true }; process = @{}; expected = '*INCLUDE_STATIC_WEB_APP must be true or false*' }
    @{ scenario = 'selected Caddy'; stage = 'selected'; saved = @{ INCLUDE_CONTAINER_WEB_APP = 'true' }; process = @{}; expected = '*reviewed signed worker and proxy image set*' }
    @{ scenario = 'an invalid selected Caddy flag'; stage = 'selected'; saved = @{ INCLUDE_CONTAINER_WEB_APP = 'yes' }; process = @{}; expected = '*INCLUDE_CONTAINER_WEB_APP must be true or false*' }
    @{ scenario = 'default-off and continue'; stage = 'selected'; saved = @{}; process = @{}; expected = '*Reached existing resource group read*' }
    @{ scenario = 'App Service only and continue'; stage = 'selected'; saved = @{ INCLUDE_WEB_APP = 'true'; INCLUDE_STATIC_WEB_APP = 'false'; INCLUDE_CONTAINER_WEB_APP = 'false' }; process = @{ INCLUDE_WEB_APP = 'true' }; expected = '*Reached existing resource group read*' }
  ) {
    $names = @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_LOCATION',
      'INCLUDE_WEB_APP', 'INCLUDE_CONTAINER_WEB_APP', 'INCLUDE_STATIC_WEB_APP')
    $previous = @{}
    $previousExitCode = $global:LASTEXITCODE
    foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
      foreach ($name in $names) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
      $env:AZURE_ENV_NAME = 'swa-fixture'
      foreach ($name in $process.Keys) { [Environment]::SetEnvironmentVariable($name, $process[$name]) }
      $calls = [Collections.Generic.List[string]]::new()
      $fixtureSubscription = '11111111-1111-4111-8111-111111111111'
      $fixtureTenant = '22222222-2222-4222-8222-222222222222'
      $initialRead = 'env get-values --output json'
      $selectedRead = 'env get-values -e swa-fixture --output json'
      $groupRead = "group exists --name rg-swa-fixture --subscription $fixtureSubscription -o tsv"
      function azd {
        $command = $args -join ' '
        $calls.Add($command)
        if ($command -cnotin @($initialRead, $selectedRead)) { throw 'Unexpected azd call from SWA guard.' }
        $global:LASTEXITCODE = 0
        $values = @{
          AZURE_ENV_NAME = 'swa-fixture'
          AZURE_SUBSCRIPTION_ID = $fixtureSubscription
          AZURE_TENANT_ID = $fixtureTenant
          AZURE_RESOURCE_GROUP = 'rg-swa-fixture'
        }
        if (($stage -eq 'initial' -and $command -ceq $initialRead) -or
            ($stage -eq 'selected' -and $command -ceq $selectedRead)) {
          foreach ($key in $saved.Keys) { $values[$key] = $saved[$key] }
        }
        $values | ConvertTo-Json -Compress
      }
      # Replace the imported preprovision wizard and its subscription read.
      # Both viewer checks, azd reads and the provisioning caller remain real.
      function Import-Module { param([string]$Name, [switch]$Force) }
      function Get-AzCliSubscriptionContext {
        param($SubscriptionId, $TenantId)
        $calls.Add('subscription read')
      }
      function Invoke-MaesterPreProvision {
        param($SolutionName, $SubscriptionId, $TenantId, $Location)
        $calls.Add('wizard returned')
      }
      function az {
        $command = $args -join ' '
        if ($command -ceq $groupRead) {
          $calls.Add($command)
          throw 'Reached existing resource group read.'
        }
        throw 'Unexpected Azure CLI call from SWA guard.'
      }
      function Invoke-RestMethod { throw 'Unexpected HTTP call from SWA guard.' }
      { & (Join-Path $repoRoot 'scripts/Run-AzdPreProvision.ps1') } | Should -Throw $expected
      $expectedCalls = @($initialRead)
      if ($stage -eq 'selected') {
        $expectedCalls += @('subscription read', 'wizard returned', $initialRead, $selectedRead)
      }
      if ($expected -ceq '*Reached existing resource group read*') { $expectedCalls += $groupRead }
      @($calls) | Should -BeExactly $expectedCalls
    } finally {
      foreach ($name in $names) {
        if ($null -eq $previous[$name]) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
      }
      $global:LASTEXITCODE = $previousExitCode
    }
  }
}
