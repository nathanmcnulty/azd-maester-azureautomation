Describe 'Automation Caddy publisher entrypoint' {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $entrypoint = Join-Path $repo 'scripts/Publish-AutomationCaddyProjection.ps1'
    Import-Module (Join-Path $repo 'viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerProjection.psm1') -ErrorAction Stop
    function Get-AzContext { throw 'Unmocked context read' }
    function Get-AzAccessToken {
      param($ResourceUrl, $TenantId, $DefaultProfile, [switch]$AsSecureString)
      throw 'Unmocked token read'
    }
    $tenant = '11111111-1111-4111-8111-111111111111'
    $subscription = '22222222-2222-4222-8222-222222222222'
    $storageId = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Storage/storageAccounts/fixturestorage"
    $fixture = @{
      TenantId = $tenant; SubscriptionId = $subscription; EnvironmentName = 'fixture'; ResourceGroupName = 'fixture'
      StorageAccountResourceId = $storageId; RunId = '33333333-3333-4333-8333-333333333333'
      RunStartedAtUtc = [DateTimeOffset]'2026-01-01T00:00:00Z'
      ReportPath = Join-Path $TestDrive 'report.html'
      TemplatePath = Join-Path $TestDrive 'template.html'
    }
    Set-Content -LiteralPath $fixture.ReportPath -Value '<html>synthetic report</html>'
    Set-Content -LiteralPath $fixture.TemplatePath -Value '<html>synthetic template</html>'
  }

  BeforeEach {
    $context = @{ Account = @{ Type = 'ManagedService' }; Tenant = @{ Id = $tenant }; Subscription = @{ Id = $subscription }; Environment = @{ Name = 'AzureCloud' } }
    $storage = @{
      id = $storageId; name = 'fixturestorage'; tags = @{ workload = 'maester'; solution = 'automation-account'; environment = 'fixture' }
      properties = @{ allowSharedKeyAccess = $false; allowBlobPublicAccess = $false }
    }
    $fixtureContainer = @{ id = "$storageId/blobServices/default/containers/viewer-projection"; properties = @{ publicAccess = 'None' } }
    Mock Get-AzContext { $context }
    Mock Get-AzAccessToken { @{ TenantId = $tenant; Token = ConvertTo-SecureString 'offline-fixture' -AsPlainText } }
    Mock Invoke-RestMethod {
      if ($Method -ne 'Get' -or $MaximumRedirection -ne 0) { throw 'Unexpected ARM dispatch' }
      if ([string]$Uri -like '*api-version=2022-12-01') { return @{ subscriptionId = $subscription; tenantId = $tenant; state = 'Enabled' } }
      if ([string]$Uri -like '*/containers/viewer-projection?*') { return $fixtureContainer }
      if ([string]$Uri -eq "https://management.azure.com$($storageId)?api-version=2023-05-01") { return $storage }
      throw 'Unexpected ARM target'
    }
    Mock New-MaesterAzureBlobProjectionStore { return { throw 'Offline blob transport forbidden' } }
    Mock Publish-MaesterViewerProjection { 'published-fixture' }
  }

  It 'passes only the approved private projection destination to the canonical publisher' {
    & $entrypoint @fixture | Should -BeExactly 'published-fixture'
    Should -Invoke Invoke-RestMethod -Exactly 3
    Should -Invoke New-MaesterAzureBlobProjectionStore -Exactly 1 -ParameterFilter {
      $AccountName -ceq 'fixturestorage' -and $ContainerName -ceq 'viewer-projection'
    }
    Should -Invoke Publish-MaesterViewerProjection -Exactly 1 -ParameterFilter {
      $TenantId -ceq '11111111-1111-4111-8111-111111111111' -and $Environment -ceq 'fixture' -and
      $RunId -ceq '33333333-3333-4333-8333-333333333333'
    }
  }

  It 'refuses <Setting> before requesting any blob store' -ForEach @(
    @{ Setting = 'Shared Key enabled' }, @{ Setting = 'Shared Key unspecified' },
    @{ Setting = 'public blobs enabled' }, @{ Setting = 'anonymous container' },
    @{ Setting = 'operator context' }, @{ Setting = 'other group' }
  ) {
    $request = $fixture.Clone()
    switch ($Setting) {
      'Shared Key enabled' { $storage.properties.allowSharedKeyAccess = $true }
      'Shared Key unspecified' { $storage.properties.allowSharedKeyAccess = $null }
      'public blobs enabled' { $storage.properties.allowBlobPublicAccess = $true }
      'anonymous container' { $fixtureContainer.properties.publicAccess = 'Blob' }
      'operator context' { $context.Account.Type = 'User' }
      'other group' { $request.ResourceGroupName = 'other' }
    }

    { & $entrypoint @request } | Should -Throw
    Should -Invoke New-MaesterAzureBlobProjectionStore -Exactly 0
    Should -Invoke Publish-MaesterViewerProjection -Exactly 0
  }
}
