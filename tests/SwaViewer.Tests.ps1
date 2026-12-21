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

  It 'keeps <scenario> guarded at the real preprovision entrypoint' -ForEach @(
    @{ scenario = 'a saved SWA selection'; saved = 'true'; ambient = $null; includeWebApp = 'false'; expected = '*no activated Automation host integration*' }
    @{ scenario = 'a conflicting process SWA and saved App Service selection'; saved = 'false'; ambient = 'true'; includeWebApp = 'true'; expected = '*Select only one Maester report viewer*' }
    @{ scenario = 'a malformed saved SWA selection'; saved = 'yes'; ambient = $null; includeWebApp = 'false'; expected = '*INCLUDE_STATIC_WEB_APP must be true or false*' }
  ) {
    $names = @('AZURE_ENV_NAME', 'INCLUDE_WEB_APP', 'INCLUDE_CONTAINER_WEB_APP', 'INCLUDE_STATIC_WEB_APP')
    $previous = @{}
    $previousExitCode = $global:LASTEXITCODE
    foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name) }
    try {
      foreach ($name in $names) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
      $env:AZURE_ENV_NAME = 'swa-fixture'
      if ($null -ne $ambient) { $env:INCLUDE_STATIC_WEB_APP = $ambient }
      $calls = [Collections.Generic.List[string]]::new()
      function azd {
        $calls.Add(($args -join ' '))
        if ($args.Count -ne 4 -or ($args -join ' ') -cne 'env get-values --output json') {
          throw 'Unexpected azd call from SWA guard.'
        }
        $global:LASTEXITCODE = 0
        @{
          AZURE_ENV_NAME = 'swa-fixture'
          INCLUDE_STATIC_WEB_APP = $saved
          INCLUDE_WEB_APP = $includeWebApp
        } | ConvertTo-Json -Compress
      }
      function az { throw 'Unexpected Azure CLI call from SWA guard.' }
      function Invoke-RestMethod { throw 'Unexpected HTTP call from SWA guard.' }
      { & (Join-Path $repoRoot 'scripts/Run-AzdPreProvision.ps1') } | Should -Throw $expected
      $calls.Count | Should -Be 1
    } finally {
      foreach ($name in $names) {
        if ($null -eq $previous[$name]) { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
      }
      $global:LASTEXITCODE = $previousExitCode
    }
  }
}
