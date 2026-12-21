Describe 'Approved custom Automation runbook' -Skip:(-not $IsLinux) {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $runbook = Join-Path $repo 'scripts/Invoke-MaesterAutomationRunbook.ps1'
    $renderer = Join-Path $repo 'scripts/New-MaesterAutomationCustomRunbook.ps1'
    Import-Module (Join-Path $repo 'scripts/Maester.CustomTests.psm1') -Force
    $source = Join-Path $TestDrive 'package-source'
    $null = New-Item -ItemType Directory -Path $source
    "Describe 'Synthetic Automation test' { It 'CUSTOM.EXAMPLE.1: passes' { 42 | Should -Be 42 } }" |
      Set-Content (Join-Path $source 'Approved.Tests.ps1')
    $tenant = '11111111-1111-4111-8111-111111111111'
    $subscription = '22222222-2222-4222-8222-222222222222'
    $archiveId = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Storage/storageAccounts/fixturestorage"
    $package = New-MaesterCustomPackage $source (Join-Path $TestDrive 'approved') EXAMPLE https://example.org/synthetic ('a' * 40) $tenant $subscription
    $renderArguments = @{
      PackageRoot = $package.Path
      ApprovedManifestSha256 = $package.ManifestSha256
      StorageAccountResourceId = $archiveId
      OutputPath = Join-Path $TestDrive 'rendered.ps1'
    }
    $rendered = & $renderer @renderArguments
  }

  It 'renders the correct private bytes without altering the scheduled runbook' {
    $sourceText = Get-Content -LiteralPath $runbook -Raw
    $sourceText | Should -Match '\$approvedCustomDefinition = \$null'
    $sourceText | Should -Not -Match 'example\.org/synthetic'
    $rendered.RunbookSha256 | Should -Be (Get-FileHash -LiteralPath $rendered.Path).Hash.ToLowerInvariant()
    [IO.File]::GetUnixFileMode($rendered.Path) | Should -Be ([IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
    $rendered.ManifestSha256 | Should -Be $package.ManifestSha256
    $rendered.ArchiveSha256 | Should -Be $package.ArchiveSha256
  }

  It 'rejects the wrong reviewed manifest or archive target when rendering' {
    $wrongHash = $renderArguments.Clone()
    $wrongHash.ApprovedManifestSha256 = 'f' * 64
    { & $renderer @wrongHash } | Should -Throw '*custom.manifestHashMismatch*'
    $wrongTarget = $renderArguments.Clone()
    $wrongTarget.StorageAccountResourceId = $archiveId.Replace($subscription, $tenant)
    { & $renderer @wrongTarget } | Should -Throw '*custom.approvedArchiveMismatch*'
  }

  It 'requires the exact explicit request and refuses an ambient approval' {
    $old = $env:ApprovedCustomManifestSha256
    try {
      $env:ApprovedCustomManifestSha256 = $package.ManifestSha256
      { & $rendered.Path } | Should -Throw '*custom.explicitApprovalRequired*'
      { & $rendered.Path -ApprovedCustomManifestSha256 ('f' * 64) } | Should -Throw '*custom.approvalOrRuntimeMismatch*'
      { & $runbook -ApprovedCustomManifestSha256 $package.ManifestSha256 } | Should -Throw '*custom.explicitApprovalRequired*'
    }
    finally { $env:ApprovedCustomManifestSha256 = $old }
  }

  It 'rejects combining the imports-only probe with a custom package' {
    Mock Invoke-WebRequest { throw 'Offline transport was called.' }
    { & $rendered.Path -RuntimeValidationOnly $true -ApprovedCustomManifestSha256 $package.ManifestSha256 } |
      Should -Throw '*custom.runtimeValidationConflict*'
    Should -Invoke Invoke-WebRequest -Exactly 0
  }

  It 'rejects changed embedded bytes before reaching a module download' {
    $sourceText = Get-Content -LiteralPath $rendered.Path -Raw
    $original = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $package.Path 'package.zip')))
    $bad = Join-Path $TestDrive 'modified.ps1'
    $sourceText.Replace($original, [Convert]::ToBase64String([byte[]]@(1, 2, 3))) | Set-Content -LiteralPath $bad
    Mock Invoke-WebRequest { throw 'Offline transport was called.' }
    { & $bad -ApprovedCustomManifestSha256 $package.ManifestSha256 } | Should -Throw '*custom.archiveMismatch*'
    Should -Invoke Invoke-WebRequest -Exactly 0
  }
}
