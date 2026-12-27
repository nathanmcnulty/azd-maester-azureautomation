#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = [IO.Directory]::CreateTempSubdirectory('ado-custom-offline-').FullName
$global:AutomationCustomTransportAttempts = 0
function Set-TransportTripwires {
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Connect-AzAccount','Connect-MgGraph','Invoke-MgGraphRequest','Send-MtMail','Send-MtTeamsMessage','Install-Module','az') {
    Set-Item "function:global:$command" -Value { $global:AutomationCustomTransportAttempts++; throw 'OFFLINE_TRANSPORT_FORBIDDEN' }
  }
}
Set-TransportTripwires
try {
  Import-Module (Join-Path $repo 'scripts/Maester.CustomTests.psm1') -Force
  $source = Join-Path $work 'reviewed'
  $null = New-Item -ItemType Directory -Path $source
  @'
BeforeAll { . (Join-Path $PSScriptRoot 'Arithmetic.ps1') }
Describe 'Inert reviewed package' {
  It 'CUSTOM.FIXTURE.1: Arithmetic via a reviewed helper' { Get-FixtureNumber | Should -Be 42 }
}
'@ | Set-Content (Join-Path $source 'Arithmetic.Tests.ps1')
  'function Get-FixtureNumber { 6 * 7 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $tenant = [guid]'11111111-1111-4111-8111-111111111111'
  $subscription = [guid]'22222222-2222-4222-8222-222222222222'
  $approved = New-MaesterCustomPackage $source (Join-Path $work 'approved') FIXTURE https://example.org/synthetic ('a' * 40) $tenant $subscription
  $moduleRoot = Join-Path $work 'Modules'
  $runbook = Join-Path $repo 'scripts/Invoke-MaesterAutomationRunbook.ps1'
  $ast = [Management.Automation.Language.Parser]::ParseFile($runbook, [ref]$null, [ref]$null)
  $runtimeTable = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$runtimePackages'
  }, $true)
  $runtimeImport = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Import-LockedRuntimeModule'
  }, $true)
  if (-not $runtimeTable -or -not $runtimeImport) { throw 'Could not find the maintained runbook modules or pins.' }
  . ([scriptblock]::Create($runtimeTable.Extent.Text))
  . ([scriptblock]::Create($runtimeImport.Extent.Text))
  foreach ($module in 'Pester','Microsoft.Graph.Authentication','Maester') {
    Import-LockedRuntimeModule -Name $module -PackageLock $runtimePackages -DestinationRoot $moduleRoot -PackageDirectory $ModulePackageDirectory
  }
  $runtimeMaester = (Get-Command Invoke-Maester -ErrorAction Stop).Module
  if ($runtimeMaester.ModuleBase -cne (Join-Path $moduleRoot 'Maester/3.0.0') -or $runtimeMaester.Version -ne [version]'3.0.0') {
    throw 'The compatibility assessment did not select the locked Maester module.'
  }
  Set-TransportTripwires
  $package = Read-MaesterCustomPackage $approved.Path $approved.ManifestSha256
  Assert-MaesterCustomTarget $package $tenant $tenant $subscription
  foreach ($name in 'Get-MaesterHostedExclusions','Invoke-MaesterHostedAssessment') {
    $definition = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
    }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
  }
  $catalogCount = @(& $runtimeMaester { Get-MtTestCatalog }).Count
  if ($catalogCount -lt 800) { throw 'The shipped Maester catalog is missing.' }
  & $runtimeMaester {
    # This offline fixture executes three real native controls alongside the
    # approved Pester test. Production has no such catalog override.
    $script:__MtTestCatalog = @(Get-MtTestCatalog | Where-Object Id -CIn 'MT.1068','MT.1069','MT.1072')
    function script:Get-MgContext {
      @{TenantId='11111111-1111-4111-8111-111111111111';AuthType='AppOnly';Account='';Environment='Global';ClientId='22222222-2222-4222-8222-222222222222'}
    }
    function script:Get-AzContext { $null }
    function script:Connect-MgGraph { throw 'Unexpected Graph connection' }
    function script:Invoke-MgGraphRequest {
      param($Uri,$Method,$OutputType,$Headers,$Body)
      if ($Method -and $Method -ne 'GET') { throw "Unexpected method: $Method" }
      switch -Wildcard ($Uri) {
        '*/policies/authorizationPolicy*' { return @{defaultUserRolePermissions=@{allowedToCreateTenants=$false;allowedToCreateSecurityGroups=$false}} }
        '*/identity/conditionalAccess/policies*' { return @{value=@()} }
        '*/organization*' { return @{value=@(@{id='11111111-1111-4111-8111-111111111111';displayName='Offline';verifiedDomains=@()})} }
        '*/subscribedSkus*' { return @{value=@()} }
        '*/tenantRelationships/findTenantInformationByTenantId*' { return @{displayName='Offline'} }
        default { throw "Unexpected Graph route: $Uri" }
      }
    }
  }
  # Avoid unmatched-exclusion diagnostics from the synthetic catalog slice.
  @{ CatalogVersion='3.0.0'; Tests=@(& $runtimeMaester { Get-MtTestCatalog }) } |
    ConvertTo-Json -Depth 12 | Set-Content (Join-Path $work 'offline-catalog.json')
  $options = @{ OutputDirectory = Join-Path $work 'reports'; HostedParameters = @{ CatalogPath = Join-Path $work 'offline-catalog.json' }; RunAssessment = ${function:Invoke-MaesterHostedAssessment} }
  $null = New-Item -ItemType Directory -Path $options.OutputDirectory
  $privateBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-automation-custom-*' | Sort-Object Name | ForEach-Object Name)
  $assessment = Invoke-MaesterAutomationCustomAssessment $package @options
  if ($assessment.Evidence.DiscoveredCount -ne 1 -or $assessment.Evidence.ExecutedCount -ne 1 -or
      $assessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Passed' -or
      -not (Test-Path -LiteralPath $assessment.ReportPath -PathType Leaf)) { throw 'Actual Maester did not execute and report the inert package.' }
  $counts = Get-Content -LiteralPath (Join-Path $options.OutputDirectory 'assessment.json') -Raw | ConvertFrom-Json
  $completed = @($counts.Tests | Where-Object Result -CEQ 'Passed')
  if ($completed.Count -ne 4 -or @($completed | Where-Object Format -CEQ 'Native').Count -ne 3) {
    throw "Unexpected fixture coverage: $($counts.Tests | Group-Object Result | Select-Object Name,Count | ConvertTo-Json -Compress)"
  }

  $originalReport = (Get-FileHash -LiteralPath $assessment.ReportPath).Hash
  $staleFailure = $null
  try { $null = Invoke-MaesterAutomationCustomAssessment $package @options }
  catch { $staleFailure = $_.Exception.Message }
  if ($staleFailure -cne 'assessment.outputDirectoryInvalid' -or (Get-FileHash -LiteralPath $assessment.ReportPath).Hash -cne $originalReport) {
    throw 'A prior output directory was accepted or the previous report was modified.'
  }

  'function Get-FixtureNumber { 41 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $finding = New-MaesterCustomPackage $source (Join-Path $work 'finding') FIXTURE https://example.org/synthetic ('c' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'finding-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $policyAssessment = Invoke-MaesterAutomationCustomAssessment (Read-MaesterCustomPackage $finding.Path $finding.ManifestSha256) @options
  if ($policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Failed' -or $policyAssessment.FailedCount -ne 1 -or
      -not (Test-Path -LiteralPath $policyAssessment.ReportPath -PathType Leaf)) {
    throw 'A normal policy assertion failure did not survive as a reported finding.'
  }

  'function Get-FixtureNumber { throw [IO.IOException]::new("offline synthetic execution error") }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $bad = New-MaesterCustomPackage $source (Join-Path $work 'failure') FIXTURE https://example.org/synthetic ('b' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'failed-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $failure = $null
  try { $null = Invoke-MaesterAutomationCustomAssessment (Read-MaesterCustomPackage $bad.Path $bad.ManifestSha256) @options }
  catch { $failure = $_.Exception.Message }
  if ($failure -cnotin @('custom.assessmentExecutionFailed','assessment.executionErrors','assessment.invocationErrors','assessment.pesterEngineFailure')) {
    throw "Unexpected failure classification: $failure"
  }
  'function Get-FixtureNumber { Write-Error "offline synthetic nonterminating error" -ErrorAction Continue; 42 }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $nonterminating = New-MaesterCustomPackage $source (Join-Path $work 'nonterminating') FIXTURE https://example.org/synthetic ('d' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'nonterminating-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $nonterminatingFailure = $null
  try {
    $null = Invoke-MaesterAutomationCustomAssessment (Read-MaesterCustomPackage $nonterminating.Path $nonterminating.ManifestSha256) @options
  }
  catch { $nonterminatingFailure = $_.Exception.Message }
  if ($nonterminatingFailure -cnotin @('custom.assessmentExecutionFailed','assessment.invocationErrors','assessment.executionErrors','assessment.pesterEngineFailure')) {
    throw "Nonterminating test error escaped rejection: $nonterminatingFailure"
  }
  'function Get-FixtureNumber { 42 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  @'
BeforeDiscovery { throw [IO.IOException]::new("offline synthetic discovery error") }
Describe 'Broken discovery' {
  It 'CUSTOM.FIXTURE.2: This case cannot be discovered' { 1 | Should -Be 1 }
}
'@ | Set-Content (Join-Path $source 'Discovery.Tests.ps1')
  $discovery = New-MaesterCustomPackage $source (Join-Path $work 'discovery') FIXTURE https://example.org/synthetic ('e' * 40) $tenant $subscription
  $options.OutputDirectory = Join-Path $work 'discovery-reports'
  $null = New-Item -ItemType Directory $options.OutputDirectory
  $discoveryFailure = $null
  try { $null = Invoke-MaesterAutomationCustomAssessment (Read-MaesterCustomPackage $discovery.Path $discovery.ManifestSha256) @options }
  catch { $discoveryFailure = $_.Exception.Message }
  if ($discoveryFailure -cne 'assessment.pesterEngineFailure') {
    throw "Discovery failure escaped the raw NUnit gate: $discoveryFailure"
  }
  $archiveId = "/subscriptions/$subscription/resourceGroups/fixture/providers/Microsoft.Storage/storageAccounts/fixturearchive"
  $render = @{
    PackageRoot = $approved.Path
    ApprovedManifestSha256 = $approved.ManifestSha256
    StorageAccountResourceId = $archiveId
    OutputPath = Join-Path $work 'approved-runbook.ps1'
  }
  $rendered = & (Join-Path $repo 'scripts/New-MaesterAutomationCustomRunbook.ps1') @render
  $renderedSource = Get-Content -LiteralPath $rendered.Path -Raw
  $runtimeStart = $renderedSource.IndexOf('$runtimePackages = @{', [StringComparison]::Ordinal)
  $bodyStart = $renderedSource.IndexOf('if ($approvedCustomRequested) {' + "`n" + '  $expectedTenant =')
  $bodyEnd = $renderedSource.IndexOf('$tempRoot = [IO.Directory]::CreateTempSubdirectory(', $bodyStart)
  $cleanupStart = $renderedSource.LastIndexOf("finally {`n  if (", [StringComparison]::Ordinal)
  if ($runtimeStart -lt 0 -or $bodyStart -lt 0 -or $bodyEnd -le $bodyStart -or $cleanupStart -le $bodyEnd) {
    throw 'Could not isolate production runbook approval, archive and cleanup.'
  }
  $generated = $renderedSource
  foreach ($functionName in 'Assert-ApprovedAutomationReportTarget','Set-BlobContent','Compress-GzipFile') {
    $functionAst = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $functionName
    }, $true)
    . ([scriptblock]::Create($functionAst.Extent.Text))
  }
  $global:AutomationFixtureSubscription = $subscription.ToString('D')
  $global:AutomationFixtureTenant = $tenant.ToString('D')
  $global:AutomationFixtureArchiveId = $archiveId
  $global:AutomationFixtureWrites = 0
  $global:AutomationFixtureArchiveBlob = $null
  $global:AutomationFixtureReads = 0
  $global:AutomationFixtureChangeTarget = $false
  function Get-PlainToken {
    param([string]$ResourceUrl,[string]$ExpectedTenantId)
    if ($ExpectedTenantId -cne $global:AutomationFixtureTenant -or $ResourceUrl -cnotin @('https://management.azure.com/','https://storage.azure.com/')) {
      throw 'Unscoped fixture token request.'
    }
    'synthetic-authentication'
  }
  function global:Invoke-RestMethod {
    param($Method,$Uri,$Headers,$InFile,$ContentType)
    if ($Method -ceq 'Get') {
      $global:AutomationFixtureReads++
      if ($Uri -ceq "https://management.azure.com/subscriptions/$($global:AutomationFixtureSubscription)?api-version=2022-12-01") {
        return @{ subscriptionId=$global:AutomationFixtureSubscription; tenantId=$global:AutomationFixtureTenant; state='Enabled' }
      }
      if ($Uri -ceq "https://management.azure.com$($global:AutomationFixtureArchiveId)?api-version=2023-05-01") {
        return @{ id=$global:AutomationFixtureArchiveId; properties=@{ allowBlobPublicAccess=($global:AutomationFixtureChangeTarget -and $global:AutomationFixtureReads -eq 4) } }
      }
    }
    if ($Method -ceq 'Put' -and $Uri -cmatch '^https://fixturearchive\.blob\.core\.windows\.net/archive/maester-custom-[0-9a-f]{64}-[0-9a-f]{32}\.html\.gz\z' -and
        $Headers['If-None-Match'] -ceq '*' -and $Headers['x-ms-blob-content-encoding'] -ceq 'gzip' -and
        $ContentType -ceq 'application/gzip' -and $global:AutomationFixtureReads -eq 4) {
      $date = [datetimeoffset]::ParseExact($Headers['x-ms-date'], 'R', [Globalization.CultureInfo]::InvariantCulture)
      if ([math]::Abs(([datetimeoffset]::UtcNow - $date).TotalSeconds) -gt 30) { throw 'Archive request has a stale date.' }
      $inputStream = [IO.File]::OpenRead($InFile)
      try {
        $gzip = [IO.Compression.GzipStream]::new($inputStream, [IO.Compression.CompressionMode]::Decompress)
        try {
          $reader = [IO.StreamReader]::new($gzip)
          try { $html = $reader.ReadToEnd() } finally { $reader.Dispose() }
        } finally { $gzip.Dispose() }
      } finally { $inputStream.Dispose() }
      $data = [regex]::Match($html, 'id="maester-report-data" data-encoding="gzip\+base64">(?<payload>[A-Za-z0-9+/=]+)</script>')
      if (-not $data.Success) { throw 'Approved report omitted its Maester 3 payload.' }
      $payload = [IO.MemoryStream]::new([Convert]::FromBase64String($data.Groups['payload'].Value))
      try {
        $gzip = [IO.Compression.GZipStream]::new($payload, [IO.Compression.CompressionMode]::Decompress)
        try {
          $reader = [IO.StreamReader]::new($gzip)
          try { $json = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
        } finally { $gzip.Dispose() }
      } finally { $payload.Dispose() }
      if ($json.CatalogVersion -cne '3.0.0' -or 'CUSTOM.FIXTURE.1' -cnotin $json.Tests.Id) {
        throw 'Approved report omitted the executed case.'
      }
      $global:AutomationFixtureArchiveBlob = ([uri]$Uri).Segments[-1]
      $global:AutomationFixtureWrites++
      return
    }
    $global:AutomationCustomTransportAttempts++
    throw 'OFFLINE_TRANSPORT_FORBIDDEN'
  }
  $activation = $generated.Substring(0,$runtimeStart)
  $reporting = $generated.Substring($bodyStart,$bodyEnd-$bodyStart)
  $cleanup = $generated.Substring($cleanupStart)
  $productionScript = [scriptblock]::Create($activation + "`n" + '$hostedParameters = @{ CatalogPath = Join-Path $work "offline-catalog.json" }' + "`n" + $reporting + "`n}`n" + $cleanup)
  $runOutput = @(& $productionScript -ApprovedCustomManifestSha256 $approved.ManifestSha256)
  $receipt = $runOutput[-1] | ConvertFrom-Json
  if ($global:AutomationFixtureWrites -ne 1 -or $receipt.status -cne 'Archived' -or
    $receipt.schemaVersion -ne 2 -or $receipt.maesterVersion -cne '3.0.0' -or $receipt.resultSchema -cne '2.1' -or
      $receipt.archiveBlob -cne $global:AutomationFixtureArchiveBlob -or
      $receipt.manifestSha256 -cne $approved.ManifestSha256 -or $receipt.archiveSha256 -cne $approved.ArchiveSha256 -or
      $receipt.executed -ne 1) {
    throw 'Rendered runbook did not publish a verified receipt for its exact private archive object.'
  }
  $global:AutomationFixtureChangeTarget = $true
  $global:AutomationFixtureReads = 0
  $mismatch = $null
  try { $null = & $productionScript -ApprovedCustomManifestSha256 $approved.ManifestSha256 }
  catch { $mismatch = $_.Exception.Message }
  if ($mismatch -cne 'custom.approvedArchiveMismatch' -or $global:AutomationFixtureWrites -ne 1) {
    throw 'The rendered runbook did not stop publication after the approved storage readback changed.'
  }
  if ($global:AutomationCustomTransportAttempts -ne 0) { throw 'Unexpected tenant transport.' }
  [ordered]@{
    Maester = $runtimeMaester.Version.ToString()
    ShippedCatalogRows = $catalogCount
    Passed = $counts.PassedCount
    Custom = $assessment.Evidence
    PolicyFinding = $policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1']
    ExecutionFailure = $failure
    RawNUnitDiscoveryFailure = $discoveryFailure
    RenderedArchiveWrites = $global:AutomationFixtureWrites
    ChangedArchiveRejected = $true
    TransportAttempts = $global:AutomationCustomTransportAttempts
  } | ConvertTo-Json -Depth 7
}
finally {
  [IO.Directory]::Delete($work, $true)
}
