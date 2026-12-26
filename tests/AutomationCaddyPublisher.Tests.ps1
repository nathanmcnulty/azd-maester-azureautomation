Describe 'Automation Caddy publisher entrypoint' {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $entrypoint = Join-Path $repo 'scripts/Publish-AutomationCaddyProjection.ps1'
    Import-Module (Join-Path $repo 'viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerProjection.psm1') -ErrorAction Stop
    Import-Module (Join-Path $repo 'viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerContent.psm1') -ErrorAction Stop
    function Get-AzContext { throw 'Unmocked context read' }
    function Get-AzAccessToken {
      param($ResourceUrl, $TenantId, $DefaultProfile, [switch]$AsSecureString)
      throw 'Unmocked token read'
    }
    $tenant = '11111111-1111-4111-8111-111111111111'
    $subscription = '22222222-2222-4222-8222-222222222222'
    $principal = '33333333-3333-4333-8333-333333333333'
    $automationId = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Automation/automationAccounts/aa-fixture"
    $variableId = "$automationId/variables/StorageAccountName"
    $storageId = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Storage/storageAccounts/fixturestorage"
    $fixture = @{
      TenantId = $tenant; SubscriptionId = $subscription; EnvironmentName = 'fixture'; ResourceGroupName = 'fixture'
      ExpectedPublisherPrincipalId = $principal; StorageAccountResourceId = $storageId; RunId = '33333333-3333-4333-8333-333333333333'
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
    $identity = @{ type = 'SystemAssigned'; principalId = $principal; tenantId = $tenant }
    $variable = @{ id = $variableId; properties = @{ isEncrypted = $false; value = '"fixturestorage"' } }
    $events = [Collections.Generic.List[string]]::new()
    $state = @{ Principal = $principal; StoragePrincipal = $principal; StorageAudience = 'https://storage.azure.com/'; SelectionId = "/subscriptions/$subscription"; DuplicateArmMember = $false; DuplicateTokenMember = $false; VariableReads = 0; DriftAt = 0; Puts = 0 }
    Mock Get-AzContext { $context }
    Mock Get-AzAccessToken {
      $objectId = if ($ResourceUrl -eq 'https://storage.azure.com/') { $state.StoragePrincipal } else { $state.Principal }
      $audience = if ($ResourceUrl -eq 'https://storage.azure.com/') { $state.StorageAudience } else { $ResourceUrl }
      $claims = @{ oid = $objectId; aud = $audience; tid = $tenant } | ConvertTo-Json -Compress
      if ($state.DuplicateTokenMember) { $claims = '{"OID":"bogus",' + $claims.Substring(1) }
      $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($claims)).TrimEnd('=').Replace('+','-').Replace('/','_')
      @{ TenantId = $tenant; Token = ConvertTo-SecureString "fixture.$payload.fixture" -AsPlainText }
    }
    Mock Invoke-WebRequest {
      if ($Method -ne 'Get' -or $MaximumRedirection -ne 0) { throw 'Unexpected ARM dispatch' }
      $data = switch -Exact ([string]$Uri) {
        "https://management.azure.com/subscriptions/${subscription}?api-version=2022-12-01" {
          @{ id = $state.SelectionId; subscriptionId = $subscription; tenantId = $tenant; state = 'Enabled' }
        }
        "https://management.azure.com${automationId}?api-version=2024-10-23" { @{ id = $automationId; identity = $identity } }
        "https://management.azure.com${variableId}?api-version=2023-11-01" {
          $state.VariableReads++
          $events.Add('binding')
          if ($state.DriftAt -eq $state.VariableReads) { $variable.properties.value = '"otherstorage"' }
          $variable
        }
        "https://management.azure.com${storageId}?api-version=2023-05-01" { $storage }
        "https://management.azure.com$($fixtureContainer.id)?api-version=2023-05-01" { $fixtureContainer }
        default { throw 'Unexpected ARM target' }
      }
      $json = $data | ConvertTo-Json -Depth 8 -Compress
      if ($state.DuplicateArmMember -and $data.ContainsKey('identity')) { $json = '{"ID":"bogus",' + $json.Substring(1) }
      [pscustomobject]@{ StatusCode = 200; Content = $json }
    }
    Mock ConvertTo-MaesterViewerReportProjection { @{ HtmlBytes = $ReportBytes } }
    Mock Assert-MaesterViewerReportProjection -ModuleName Maester.ViewerProjection {}
    Mock New-MaesterAzureBlobProjectionStore {
      $provider = $TokenProvider
      $storeState = $state
      $storeEvents = $events
      {
        param($Operation, $Key, $Bytes, $ContentType, $IfMatch, $IfNoneMatch, $MaximumBytes)
        if ((& $provider) -isnot [securestring]) { throw 'The pinned store requires a SecureString token.' }
        $storeEvents.Add("$Operation $Key")
        if ($Operation -ceq 'Get') { return @{ status = 'missing' } }
        $storeState.Puts++
        @{ status = 'created' }
      }.GetNewClosure()
    }
  }

  It 'uses the verified principal and private destination for the pinned publisher and receipt' {
    $receipt = & $entrypoint @fixture
    $receipt.published | Should -BeTrue
    $receipt.disposition | Should -BeExactly 'advanced'
    $receipt.runId | Should -BeExactly $fixture.RunId
    $events.ToArray() | Should -Be @(
      'binding', 'binding', "Put runs/$($fixture.RunId)/report.html",
      'binding', "Put runs/$($fixture.RunId)/manifest.json", 'Get latest.json',
      'binding', 'Put latest.json', 'binding'
    )
    Should -Invoke New-MaesterAzureBlobProjectionStore -Exactly 1 -ParameterFilter {
      $AccountName -ceq 'fixturestorage' -and $ContainerName -ceq 'viewer-projection'
    }
  }

  It 'rejects a changed binding before the first write' {
    $state.DriftAt = 2
    { & $entrypoint @fixture } | Should -Throw '*literal StorageAccountName*'
    $state.Puts | Should -Be 0
  }

  It 'leaves the pointer untouched if the binding changes after the immutable writes' {
    $state.DriftAt = 4
    { & $entrypoint @fixture } | Should -Throw '*literal StorageAccountName*'
    $state.Puts | Should -Be 2
    $events | Should -Not -Contain 'Put latest.json'
  }

  It 'does not return a success receipt if the binding changes at final readback' {
    $state.DriftAt = 5
    $returned = [Collections.Generic.List[object]]::new()
    { & $entrypoint @fixture | ForEach-Object { $returned.Add($_) } } | Should -Throw '*literal StorageAccountName*'
    $state.Puts | Should -Be 3
    $returned.Count | Should -Be 0
  }

  It 'refuses <Setting> before requesting any blob store' -ForEach @(
    @{ Setting = 'Shared Key enabled' }, @{ Setting = 'Shared Key unspecified' },
    @{ Setting = 'public blobs enabled' }, @{ Setting = 'anonymous container' },
    @{ Setting = 'operator context' }, @{ Setting = 'other group' },
    @{ Setting = 'publisher mismatch' }, @{ Setting = 'user assigned publisher' },
    @{ Setting = 'ARM token principal mismatch' }, @{ Setting = 'storage token principal mismatch' },
    @{ Setting = 'wrong subscription resource ID' }, @{ Setting = 'ambiguous ARM response' },
    @{ Setting = 'ambiguous token claims' }, @{ Setting = 'wrong storage audience' }, @{ Setting = 'different bound storage' }, @{ Setting = 'encrypted storage variable' },
    @{ Setting = 'array storage value' }, @{ Setting = 'different variable ID' }
  ) {
    $request = $fixture.Clone()
    switch ($Setting) {
      'Shared Key enabled' { $storage.properties.allowSharedKeyAccess = $true }
      'Shared Key unspecified' { $storage.properties.allowSharedKeyAccess = $null }
      'public blobs enabled' { $storage.properties.allowBlobPublicAccess = $true }
      'anonymous container' { $fixtureContainer.properties.publicAccess = 'Blob' }
      'operator context' { $context.Account.Type = 'User' }
      'other group' { $request.ResourceGroupName = 'other' }
      'publisher mismatch' { $identity.principalId = $tenant }
      'user assigned publisher' { $identity.type = 'UserAssigned' }
      'ARM token principal mismatch' { $state.Principal = $tenant }
      'storage token principal mismatch' { $state.StoragePrincipal = $tenant }
      'wrong subscription resource ID' { $state.SelectionId = "/subscriptions/$tenant" }
      'ambiguous ARM response' { $state.DuplicateArmMember = $true }
      'ambiguous token claims' { $state.DuplicateTokenMember = $true }
      'wrong storage audience' { $state.StorageAudience = 'https://management.azure.com/' }
      'different bound storage' { $variable.properties.value = '"otherstorage"' }
      'encrypted storage variable' { $variable.properties.isEncrypted = $true }
      'array storage value' { $variable.properties.value = '["fixturestorage"]' }
      'different variable ID' { $variable.id += '-other' }
    }

    { & $entrypoint @request } | Should -Throw
    Should -Invoke New-MaesterAzureBlobProjectionStore -Exactly 0
    $state.Puts | Should -Be 0
  }
}
