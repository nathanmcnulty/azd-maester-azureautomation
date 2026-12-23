#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$PackageDirectory)

$ErrorActionPreference = 'Stop'
$runbook = Join-Path $PSScriptRoot '../../scripts/Invoke-Maester300TrialRunbook.ps1'
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($runbook, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'The runbook did not parse.' }
if (Get-Module Pester, Maester, Microsoft.Graph.Authentication) { throw 'Start in a fresh pwsh -NoProfile process.' }

foreach ($name in 'Import-LockedRuntimeModule', 'Get-MaesterMinimalEntraContract', 'Get-MaesterDefaultEntraTestIds', 'Read-MaesterAssessmentXml',
    'Get-MaesterXmlCounts', 'Assert-MaesterPesterEngineEvidence', 'Assert-MaesterNativeSelectionEvidence', 'Assert-MaesterNativeAssessmentResult') {
  $definition = $ast.Find({ param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
  }, $true)
  . ([scriptblock]::Create($definition.Extent.Text))
}
$lockStatement = $ast.Find({ param($node)
  $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$runtimePackages'
}, $true)
$runtimePackages = $lockStatement.Right.Expression.SafeGetValue()

# Execute the actual invocation, validation and publication block. Identity and storage
# adapters are local fixtures, while Maester, Pester and the report exporters are genuine.
$source = $ast.Extent.Text
$begin = $source.IndexOf('$outputHtmlPath = Join-Path', [StringComparison]::Ordinal)
$finish = $source.IndexOf('Write-Output "Runbook finished at ', $begin, [StringComparison]::Ordinal)
$end = $source.IndexOf("`n", $finish, [StringComparison]::Ordinal)
$runBlock = [scriptblock]::Create($source.Substring($begin, $end - $begin))

$root = [IO.Directory]::CreateTempSubdirectory('maester300-offline-').FullName
$moduleRoot = Join-Path $root 'modules'
$previousModulePath = $env:PSModulePath
$env:PSModulePath = "$moduleRoot$([IO.Path]::PathSeparator)$(Join-Path $PSHOME 'Modules')"
try {
  foreach ($name in 'Microsoft.Graph.Authentication', 'Pester', 'Maester') {
    Import-LockedRuntimeModule -Name $name -PackageLock $runtimePackages -DestinationRoot $moduleRoot -PackageDirectory $PackageDirectory
  }

  $catalogPath = Join-Path (Get-Module Maester).ModuleBase 'Maester.TestCatalog.json'
  $catalog = Get-Content -LiteralPath $catalogPath -Raw | ConvertFrom-Json
  $defaultIds = (Get-MaesterMinimalEntraContract).TestIds
  $defaultTests = @($catalog.Tests | Where-Object { $_.Id -cin $defaultIds })
  if ($defaultTests.Count -ne 12 -or @($defaultTests | Where-Object Format -cne 'Native').Count) {
    throw 'The pinned catalog no longer has the reviewed 12 native-only default tests.'
  }

  $global:MaesterFixtureTransportAttempts = 0
  foreach ($command in 'Invoke-WebRequest', 'Invoke-RestMethod', 'Invoke-MgGraphRequest', 'Connect-MgGraph', 'Connect-AzAccount', 'Send-MtMail', 'Install-MtPack', 'Restore-MtPack') {
    Set-Item "function:script:$command" { $global:MaesterFixtureTransportAttempts++; throw 'Offline fixture forbids transport.' }
  }
  $script:fixtureTenantId = 'ca4966bc-31ec-4f99-aa8e-e6dddb712c93'
  & (Get-Module Maester) {
    $script:fixtureTenantId = 'ca4966bc-31ec-4f99-aa8e-e6dddb712c93'
    foreach ($command in 'Invoke-WebRequest', 'Invoke-RestMethod', 'Invoke-MgGraphRequest', 'Connect-MgGraph', 'Send-MtMail', 'Install-MtPack', 'Restore-MtPack') {
      Set-Item "function:script:$command" { $global:MaesterFixtureTransportAttempts++; throw 'Offline fixture forbids module transport.' }
    }
    function script:Get-MgContext {
      if ($script:fixtureNativeMode) {
        [pscustomobject]@{ TenantId = $script:fixtureTenantId; AuthType = 'AppOnly'; Account = 'offline' }
      }
    }
    function script:Test-MtConnection { param($Service) $script:fixtureNativeMode -and $Service -eq 'Graph' }
    function script:Invoke-MgGraphRequest {
      param($Uri, $OutputType)
      if ($Uri -ceq "/v1.0/organization/$script:fixtureTenantId/branding/localizations/default/bannerLogo" -and
          $OutputType -ceq 'HttpResponseMessage') {
        return [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::NotFound)
      }
      $global:MaesterFixtureTransportAttempts++
      throw 'Unexpected Graph SDK transport in the offline fixture.'
    }

    function script:Invoke-MtGraphRequest {
      [CmdletBinding()]
      param($RelativeUri)
      switch ($RelativeUri) {
        'organization' { [pscustomobject]@{ tenantType = 'AAD'; displayName = 'Offline'; verifiedDomains = @() } }
        'subscribedSkus' { @() }
        'policies/authorizationPolicy' {
          [pscustomobject]@{ defaultUserRolePermissions = [pscustomobject]@{ allowedToCreateApps = $false; allowedToCreateTenants = $true } }
        }
        default { $global:MaesterFixtureTransportAttempts++; throw "Unexpected offline Graph fixture request: $RelativeUri" }
      }
    }
  }

  function Invoke-Maester {
    [CmdletBinding()]
    param($NonInteractive, $PassThru, $OutputMode, $DisableTelemetry, $SkipVersionCheck,
      $OutputHtmlFile, $OutputJsonFile, $Config, $PesterConfiguration, $TestId, $Tag, $Path, $ExcludeTestId, [switch]$SkipPack)
    $script:invocations++
    $parameters = @{} + $PSBoundParameters
    $null = $parameters.Remove('ErrorAction')
    if ($ExcludeTestId.Count -ne 1 -or $ExcludeTestId[0] -cne 'MT.1060') { throw 'Default drift exclusion was not applied.' }
    $parameters.SkipGraphConnect = $true
    $parameters.SkipPack = $true
    $PesterConfiguration.Output.CIFormat = 'None'
    $nativeMode = $null -ne $Config.Metadata
    & (Get-Module Maester) { param($NativeMode) $script:fixtureNativeMode = $NativeMode } $nativeMode
    if ($Name -eq 'native-dry-run') { $parameters.DryRun = $true }
    if ($Name -eq 'native-selector-drift') { $parameters.TestId = @($TestId[0]) }
    if (-not $nativeMode) {
      $parameters.Path = $custom
      $parameters.SkipBuiltIn = $true
      $null = $parameters.Remove('TestId')
    }
    Maester\Invoke-Maester @parameters -ErrorAction Continue
  }

  function Get-PlainToken { 'offline-token' }
  function Compress-GzipFile {
    param([byte[]]$InputBytes, [string]$OutputPath)
    [IO.File]::WriteAllBytes($OutputPath, $InputBytes)
  }
  function Set-BlobContent {
    param($AccountName, $Container, $BlobName, $SourcePath, [byte[]]$SourceBytes, $StorageToken, $ContentType, $AccessTier, $ContentEncoding)
    $script:publicationCalls++
    $bytes = if ($null -ne $SourceBytes) { $SourceBytes } else { [IO.File]::ReadAllBytes($SourcePath) }
    [IO.File]::WriteAllBytes((Join-Path $storage "$Container.html"), $bytes)
  }

  function Invoke-WitnessCase {
    param([string]$Name, [string]$PriorWitness)
    $caseRoot = Join-Path $root $Name
    $tempRoot = (New-Item -Path (Join-Path $caseRoot 'reports') -ItemType Directory -Force).FullName
    $custom = (New-Item -Path (Join-Path $caseRoot 'Custom') -ItemType Directory).FullName
    $witness = Join-Path $tempRoot 'pester-engine.xml'
    $StorageAccountName = 'offline-test'
    $WebAppName = ''
    $ExportContainer = 'archive'
    $DashboardContainer = 'latest'
    $AssessmentSelection = 'Full'
    $TestId = @('FIXTURE.1001')
    $Tag = @()
    $ctx = [pscustomobject]@{ Scopes = (Get-MaesterMinimalEntraContract).RequiredRoles; TenantId = $script:fixtureTenantId }
    $includeExchange = $includeTeams = $includeAzure = $exoConnected = $teamsConnected = $false
    $MailRecipient = 'mocked@example.invalid'
    $startedAt = [datetimeoffset]::UtcNow.ToString('o')
    $ValidationJobId = '22222222-2222-4222-8222-222222222222'
    $importedPackageVersions = @{ Maester = '3.0.0'; Pester = '6.2.0' }

    if ($Name -in 'native-static-subset', 'native-dry-run', 'native-selector-drift') {
      $TestId = @('CIS.M365.5.1.2.2', 'CIS.M365.5.1.2.3')
    }
    elseif ($Name -eq 'no-engine') {
      $TestId = @('FIXTURE.1003')
      $null = New-MtTest -Id 'FIXTURE.1003' -Title 'Native only' -Path $custom
      @'
function Test-NativeOnly {
  [MaesterTest(Id = 'FIXTURE.1003', Title = 'Native only', Service = 'None')]
  [CmdletBinding()]
  param()
  return $true
}
'@ | Set-Content -LiteralPath (Join-Path $custom 'Test.FIXTURE.1003.ps1')
    }
    else {
      @'
Describe 'Request-local Pester witness' {
  It 'FIXTURE.1001: Genuine policy finding' { $false | Should -BeTrue }
}
'@ | Set-Content -LiteralPath (Join-Path $custom 'Healthy.Tests.ps1')
      if ($Name -eq 'mixed-discovery') {
        @'
throw [IO.IOException]::new('Offline discovery failed before this container could emit a row.')
Describe 'Discoverable suite' {
  It 'FIXTURE.1002: Missing discovery row' { $true | Should -BeTrue }
}
'@ | Set-Content -LiteralPath (Join-Path $custom 'Incomplete.Tests.ps1')
      }
    }
    if ($PriorWitness) { Copy-Item -LiteralPath $PriorWitness -Destination $witness }

    $global:LASTEXITCODE = 0
    $script:invocations = $script:publicationCalls = 0
    $oldLatest = (Get-FileHash -LiteralPath (Join-Path $storage 'latest.html')).Hash
    $oldArchive = (Get-FileHash -LiteralPath (Join-Path $storage 'archive.html')).Hash
    $verdict = 'accepted'
    $output = [Collections.Generic.List[object]]::new()
    try { & $runBlock | ForEach-Object { $output.Add($_) } }
    catch { $verdict = $_.Exception.Message }
    $reportPath = Join-Path $tempRoot 'maester-report.json'
    $report = if (Test-Path -LiteralPath $reportPath) { Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json }
    [pscustomobject]@{
      Name = $Name; Verdict = $verdict; Invocations = $script:invocations
      PublicationCalls = $script:publicationCalls
      LatestUnchanged = (Get-FileHash -LiteralPath (Join-Path $storage 'latest.html')).Hash -ceq $oldLatest
      ArchiveUnchanged = (Get-FileHash -LiteralPath (Join-Path $storage 'archive.html')).Hash -ceq $oldArchive
      SuccessReceipt = [bool]($output -match '^MAESTER_ASSESSMENT_RECEIPT_V1:')
      CompletedMarker = [bool]($output -match '^Maester run completed')
      StructuredErrors = if ($report) { $report.ErrorCount }
      PolicyFindings = if ($report) { $report.FailedCount }
      Witness = if (Test-Path -LiteralPath $witness) { $witness }
    }
  }

  $storage = (New-Item -Path (Join-Path $root 'storage') -ItemType Directory).FullName
  Set-Content -LiteralPath (Join-Path $storage 'latest.html') -Value 'last good latest'
  Set-Content -LiteralPath (Join-Path $storage 'archive.html') -Value 'last good archive'
  $first = Invoke-WitnessCase -Name 'first-policy'
  $noEngine = Invoke-WitnessCase -Name 'no-engine'
  $stale = Invoke-WitnessCase -Name 'stale' -PriorWitness $first.Witness
  $mixed = Invoke-WitnessCase -Name 'mixed-discovery'
  $next = Invoke-WitnessCase -Name 'next-policy'
  $native = Invoke-WitnessCase -Name 'native-static-subset'
  $nativeDry = Invoke-WitnessCase -Name 'native-dry-run'
  $nativeDrift = Invoke-WitnessCase -Name 'native-selector-drift'
  [ordered]@{
    NativeDefaultTests = $defaultTests.Count
    TransportAttempts = $global:MaesterFixtureTransportAttempts
    Controls = @($first, $noEngine, $stale, $mixed, $next, $native, $nativeDry, $nativeDrift) | Select-Object -ExcludeProperty Witness *
  } | ConvertTo-Json -Depth 4
  foreach ($result in $first, $next, $native) {
    if ($result.Verdict -cne 'accepted' -or $result.PolicyFindings -ne 1 -or $result.PublicationCalls -ne 0 -or -not $result.ArchiveUnchanged -or -not $result.LatestUnchanged -or -not $result.SuccessReceipt) {
      throw "Offline policy control failed: $($result.Name) $($result.Verdict)"
    }
  }
  foreach ($result in $noEngine, $stale, $mixed, $nativeDry, $nativeDrift) {
    if ($result.PublicationCalls -ne 0 -or -not $result.LatestUnchanged -or -not $result.ArchiveUnchanged -or
        $result.SuccessReceipt -or $result.CompletedMarker) { throw "Unexpected publication or success marker: $($result.Name)" }
  }
  if ($noEngine.Verdict -cne 'assessment.engineEvidenceInvalid' -or $noEngine.Witness -or $noEngine.StructuredErrors -ne 0 -or
      $stale.Verdict -cne 'Maester invocation output path already exists.' -or $stale.Invocations -ne 0 -or
      $mixed.Verdict -cne 'assessment.pesterEngineFailure' -or $mixed.StructuredErrors -ne 0 -or $mixed.PolicyFindings -ne 1 -or
      $nativeDry.Verdict -notlike '*Selection.DryRun must be false*' -or
      $nativeDrift.Verdict -cne 'assessment.nativeSelectorMismatch' -or
      $first.Witness -ceq $next.Witness -or $native.Witness -or $native.StructuredErrors -ne 0 -or $global:MaesterFixtureTransportAttempts -ne 0) {
    throw 'The locked witness controls did not meet the expected outcomes.'
  }

}
finally {
  Remove-Module Maester, Pester, Microsoft.Graph.Authentication -Force -ErrorAction SilentlyContinue
  $env:PSModulePath = $previousModulePath
  Remove-Item -LiteralPath $root -Recurse -Force
}
