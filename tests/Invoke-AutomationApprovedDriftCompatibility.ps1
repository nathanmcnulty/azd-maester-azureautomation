#Requires -Version 7.6
# Exercises the Automation drift package and adapter with the locked upstream suite and synthetic data.
[CmdletBinding()]
param([string]$MaesterManifest, [Parameter(Mandatory)][string]$PackageCache)
$ErrorActionPreference = 'Stop'
$temp = [IO.Directory]::CreateTempSubdirectory('maester-automation-drift-fixture-').FullName
$oldAmbient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
$checks = [Collections.Generic.List[object]]::new()
try {
    Import-Module Pester -RequiredVersion 6.2.0 -Force
    $graphArchive = Join-Path $PackageCache 'Microsoft.Graph.Authentication.2.41.0.nupkg'
    if ((Get-FileHash -LiteralPath $graphArchive -Algorithm SHA256).Hash -cne '42E8B7A8BBA6AFD1910510D8108C1871EE5D12C5A4818CC4C36CA406369A7AFD') {
        throw 'Graph compatibility fixture archive differs from the retained runbook lock.'
    }
    $graphRoot = Join-Path $temp 'fixture-graph'
    [IO.Compression.ZipFile]::ExtractToDirectory($graphArchive, $graphRoot)
    Import-Module (Join-Path $graphRoot 'Microsoft.Graph.Authentication.psd1') -Force
    if ($MaesterManifest) { Import-Module $MaesterManifest -Force }
    else { Import-Module Maester -RequiredVersion 2.2.0 -Force }
    $module = Get-Module Maester
    if ($module.Version -ne [version]'2.2.0') { throw 'Actual Maester 2.2.0 is required.' }
    $root = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $root 'scripts/MaesterDrift/Maester.DriftInputs.psm1') -Force
    Import-Module (Join-Path $root 'scripts/MaesterDrift/Maester.DriftRun.psm1') -Force
    Import-Module (Join-Path $root 'scripts/MaesterDrift/Maester.AutomationDrift.psm1') -Force
    $configBlock = {
        $maesterInvokeParameters = @{
            Path = $testsPath
            OutputFolder = $tempRoot
            NonInteractive = $true
            PesterConfiguration = [PesterConfiguration]@{ TestRegistry = @{ Enabled = $false } }
            SkipGraphConnect = $true
            DisableTelemetry = $true
            SkipVersionCheck = $true
        }
    }
    $global:Maester220DriftTransportAttempts = 0
    foreach ($command in @('Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Connect-AzAccount','Connect-ExchangeOnline','Connect-MicrosoftTeams','Install-Module','Send-MtMail','Send-MtTeamsMessage','az')) {
        Set-Item -Path "function:global:$command" -Value { $global:Maester220DriftTransportAttempts++; throw 'OFFLINE_TRANSPORT_FORBIDDEN' }
    }
    function Write-FixtureJson($Path, $Value) {
        [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 20 -Compress), [Text.UTF8Encoding]::new($false))
    }
    $inputs = Join-Path $temp 'inputs'
    $testsPath = Join-Path $temp 'tests'
    $suiteFolder = Join-Path $testsPath 'Maester/Drift'
    New-Item -ItemType Directory -Path $inputs, $suiteFolder -Force | Out-Null
    $suite = Join-Path $suiteFolder 'MT1060Drift.tests.ps1'
    Copy-Item (Join-Path $module.ModuleBase 'maester-tests/Maester/Drift/MT1060Drift.tests.ps1') $suite
    Assert-MaesterDriftSuite -SuitePath $suite | Out-Null
    "Describe 'Ordinary assessment' { It 'OFFLINE.ORDINARY: Intentional synthetic policy finding.' { 1 | Should -Be 2 } }" | Set-Content (Join-Path $testsPath 'Ordinary.Tests.ps1')
    $tenant = '00000000-0000-0000-0000-000000000001'; $runId = '00000000-0000-0000-0000-000000000002'
    $baseline = @{schemaVersion='1.0';tenantId=$tenant;environment='fixture';host='azure-automation';revision=('b'*40);approvalReference='offline-fixture-only';normalizationRevision='identity.v1';cases=@()}
    $current = @{schemaVersion='1.0';tenantId=$tenant;environment='fixture';host='azure-automation';runId=$runId;baselineManifestSha256=('0'*64);producerId='offline-fixture';producerRevision=('a'*40);normalizationRevision='identity.v1';capturedAt=[datetimeoffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ');cases=@()}
    $schema = @{type='object';properties=@{enabled=@{type='boolean'};canary=@{type='string';maxLength=80}};required=@('enabled','canary');additionalProperties=$false}
    foreach ($id in @('equal','changed')) {
        $baselinePath = Join-Path $inputs "$id.baseline.json"
        $currentPath = Join-Path $inputs "$id.current.json"
        Write-FixtureJson $baselinePath @{enabled=$true;canary='AUTOMATION-DRIFT-BASELINE-CANARY-24D783'}
        Write-FixtureJson $currentPath @{enabled=($id -eq 'equal');canary='AUTOMATION-DRIFT-CURRENT-CANARY-FA89B5'}
        $baseline.cases += @{id=$id;sha256=(Get-FileHash $baselinePath).Hash.ToLowerInvariant();length=(Get-Item $baselinePath).Length;schemaRevision='fixture.v1';schema=$schema;excludeProperties=@('canary')}
        $current.cases += @{id=$id;sha256=(Get-FileHash $currentPath).Hash.ToLowerInvariant();length=(Get-Item $currentPath).Length}
    }
    Write-FixtureJson (Join-Path $inputs 'baseline-manifest.json') $baseline
    $baselineHash = (Get-FileHash (Join-Path $inputs 'baseline-manifest.json')).Hash.ToLowerInvariant()
    $current.baselineManifestSha256 = $baselineHash
    Write-FixtureJson (Join-Path $inputs 'current-manifest.json') $current
    $accountId = '/subscriptions/00000000-0000-0000-0000-000000000042/resourcegroups/fixture/providers/microsoft.automation/automationaccounts/fixture-automation'
    $approvalPath = Join-Path $temp 'approval.json'
    Write-FixtureJson $approvalPath @{
        schemaVersion='1.0';tenantId=$tenant;environment='fixture';runId=$runId
        baselineManifestSha256=$baselineHash
        currentManifestSha256=(Get-FileHash (Join-Path $inputs 'current-manifest.json')).Hash.ToLowerInvariant()
        producerId='offline-fixture';producerRevision=('a'*40);automationAccountResourceId=$accountId;maxAgeMinutes=60
    }
    $hostPackageRoot = Join-Path $temp 'package'
    $null = New-Item -ItemType Directory -Path $hostPackageRoot
    Add-AutomationDriftPackage -PackageRoot $hostPackageRoot -AutomationAccountResourceId $accountId `
        -ApprovalPath $approvalPath -ExpectedApprovalSha256 (Get-FileHash $approvalPath).Hash.ToLowerInvariant() -InputRoot $inputs
    foreach ($file in Get-ChildItem -LiteralPath $inputs -File) {
        $packagedHash = Get-FileHash -LiteralPath (Join-Path $hostPackageRoot "ApprovedDrift/inputs/$($file.Name)")
        if ($packagedHash.Hash -cne (Get-FileHash -LiteralPath $file.FullName).Hash) { throw 'Approved Automation package input bytes changed.' }
    }
    $request = Get-AutomationDriftRequest -PackageRoot $hostPackageRoot -ValidationId $runId -AutomationAccountResourceId $accountId -EnvironmentName fixture
    if ($request.TenantId -cne $tenant -or $request.AutomationAccountResourceId -cne $accountId) {
        throw 'Approved package did not retain the exact Automation target.'
    }
    $originalHashes = @(Get-ChildItem $inputs -File | Sort-Object Name | Get-FileHash | Select-Object Hash | ConvertTo-Json -Compress)
    $global:AutomationDriftFixtureTenant = $tenant
    function global:Get-MgContext { @{ TenantId = $global:AutomationDriftFixtureTenant } }
    function global:Get-AzContext { @{ Tenant = @{ Id = $global:AutomationDriftFixtureTenant } } }
    # The adapter verifies the synthetic host identity, while Maester's report
    # builder uses its disconnected mode and cannot query a real tenant.
    & $module {
        function script:Get-MgContext { $null }
        function script:Get-AzContext { $null }
    }

    $approvalHash = (Get-FileHash -LiteralPath $approvalPath).Hash.ToLowerInvariant()
    $archiveParameters = @{ AutomationAccountResourceId = $accountId; ApprovalPath = $approvalPath; ExpectedApprovalSha256 = $approvalHash; InputRoot = $inputs }
    $archive = New-AutomationDriftArchive @archiveParameters
    if ((New-AutomationDriftArchive @archiveParameters).ArchiveSha256 -cne $archive.ArchiveSha256) {
        throw 'The approved Automation archive is not deterministic.'
    }
    if ($IsLinux) {
        $operatorOutput = Join-Path $temp 'operator'
        $null = [IO.Directory]::CreateDirectory($operatorOutput, [IO.UnixFileMode]448)
        $jobId = '00000000-0000-0000-0000-000000000043'
        $renderParameters = @{
            ApprovalPath = $approvalPath; ExpectedApprovalSha256 = $approvalHash; InputRoot = $inputs
            AutomationPrincipalId = '00000000-0000-0000-0000-000000000044'; AutomationJobId = $jobId
            RunbookName = 'maester-approved-drift-fixture'; OutputDirectory = $operatorOutput; PrivateRunContainer = 'drift-fixture-private'
            StorageAccountResourceId = '/subscriptions/00000000-0000-0000-0000-000000000042/resourcegroups/fixture/providers/microsoft.storage/storageaccounts/fixturestorage'
        }
        $artifact = & (Join-Path $root 'scripts/New-MaesterAutomationDriftRunbook.ps1') @renderParameters
        if ($artifact.ArchiveSha256 -cne $archive.ArchiveSha256 -or
            (Get-FileHash -LiteralPath $artifact.ArchivePath).Hash.ToLowerInvariant() -cne $archive.ArchiveSha256 -or
            [IO.File]::GetUnixFileMode($artifact.ArchivePath) -ne [IO.UnixFileMode]384) {
            throw 'Private operator artifact does not match the verified archive.'
        }
        $rendered = Get-Content -LiteralPath $artifact.RunbookPath -Raw
        if ($rendered -match 'AUTOMATION-DRIFT-(BASELINE|CURRENT)-CANARY' -or
            $rendered.Contains([Convert]::ToBase64String($archive.ArchiveBytes))) {
            throw 'Approved drift data was embedded in runbook source.'
        }
        $metadataFixtureSaved = Get-Variable PSPrivateMetadata -Scope Global -ErrorAction SilentlyContinue
        try {
            $global:PSPrivateMetadata = @{ JobId = [guid]'00000000-0000-0000-0000-000000000045' }
            & $artifact.RunbookPath -ApprovedDriftValidationId $runId
            throw 'A foreign job unexpectedly entered the rendered runbook.'
        }
        catch { if ($_.Exception.Message -cne 'drift.jobTargetMismatch') { throw } }
        finally {
            if ($metadataFixtureSaved) { $global:PSPrivateMetadata = $metadataFixtureSaved.Value }
            else { Remove-Variable PSPrivateMetadata -Scope Global -ErrorAction SilentlyContinue }
        }
    }
    $alreadyClaimed = [Collections.Generic.HashSet[string]]::new()
    $capture = [Collections.Generic.List[string]]::new()
    $claim = {
        param($RequestId,$ArchiveSha256)
        if ($RequestId -cne $runId -or $ArchiveSha256 -cne $archive.ArchiveSha256) { throw 'Wrong claim binding.' }
        $alreadyClaimed.Add("$RequestId/$ArchiveSha256")
    }.GetNewClosure()
    foreach ($ambient in @('absent','empty','inherited')) {
        $alreadyClaimed.Clear()
        $value = switch ($ambient) { 'absent' { [Management.Automation.Language.NullString]::Value }; 'empty' { '' }; 'inherited' { 'unapproved-inherited-fixture' } }
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $value, 'Process')
        $expectedAmbient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
        $tempRoot = $temp
        . $configBlock
        $publish = {
            param($RequestId,$driftResult)
            if ($RequestId -cne $runId) { throw 'Wrong publication request.' }
            $outputRoot = Split-Path $driftResult.OutputHtmlPath -Parent
            $ownedRoot = Split-Path $outputRoot -Parent
            if (Test-Path -LiteralPath (Join-Path $ownedRoot 'ApprovedDrift')) { throw 'Private input archive was still staged at publication.' }
            if (@(Get-ChildItem (Join-Path $ownedRoot 'staging')).Count) { throw 'Private comparison inputs still existed when publishing.' }
            $actualAmbient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
            if (($null -eq $actualAmbient) -ne ($null -eq $expectedAmbient) -or $actualAmbient -cne $expectedAmbient) { throw 'Ambient state changed at publication.' }
            foreach ($path in @($driftResult.OutputHtmlPath,$driftResult.OutputJsonPath,$driftResult.OutputMarkdownPath,$driftResult.OutputSummaryPath,$driftResult.JunitPath)) {
                if ((Get-Content -LiteralPath $path -Raw) -match 'AUTOMATION-DRIFT-(BASELINE|CURRENT)-CANARY-') {
                    throw ('Excluded value was found in generated ' + [IO.Path]::GetFileName($path))
                }
            }
            $r = $driftResult.Result
            if ([string]$r.CurrentVersion -cne '2.2.0' -or $r.TotalCount -ne 9 -or $r.PassedCount -ne 7 -or $r.FailedCount -ne 2 -or $r.ErrorCount -ne 0) { throw 'Unexpected real 2.2.0 drift accounting.' }
            $capture.Add($ownedRoot)
        }.GetNewClosure()
        $hostParameters = @{
            ArchiveBytes = $archive.ArchiveBytes; ExpectedArchiveSha256 = $archive.ArchiveSha256; ExpectedApprovalSha256 = $approvalHash
            ValidationId = $runId; AutomationAccountResourceId = $accountId; EnvironmentName = 'fixture'
            TestsPath = $testsPath; SuitePath = $suite; MaesterInvokeParameters = $maesterInvokeParameters
            Claim = $claim; Publish = $publish
        }
        $receipt = Invoke-AutomationDriftAssessment @hostParameters
        if ($receipt.CaseCount -ne 2 -or $receipt.Publication -cne 'completed' -or (Test-Path -LiteralPath $capture[-1])) {
            throw 'The comparison receipt or cleanup was incomplete.'
        }
        if ($maesterInvokeParameters.PesterConfiguration.TestResult.Enabled.Value) { throw 'Caller Pester preferences mutated.' }
        try {
            Invoke-AutomationDriftAssessment @hostParameters
            throw 'A replay unexpectedly ran.'
        }
        catch {
            if ($_.Exception.Message -cne 'drift.runAlreadyClaimed') { throw }
        }
        $checks.Add([ordered]@{Ambient=$ambient;Total=9;Passed=7;IntentionalFindings=2;Errors=0;StageRemoved=$true;ReplayRejected=$true})
    }
    if ($capture.Count -ne 3) { throw 'Unexpected publication count.' }
    foreach ($invalid in @('archive','approval','request')) {
        $bad = $hostParameters.Clone()
        $bad.Claim = { throw 'Invalid input attempted to claim the run.' }
        $bad.Publish = { throw 'Invalid input attempted publication.' }
        $expected = switch ($invalid) {
            archive { $bad.ExpectedArchiveSha256 = '0' * 64; 'drift.archiveHashMismatch' }
            approval { $bad.ExpectedApprovalSha256 = '0' * 64; 'drift.approvalHashMismatch' }
            request { $bad.ValidationId = $tenant; 'drift.validationRequestMismatch' }
        }
        try {
            Invoke-AutomationDriftAssessment @bad
            throw 'Invalid package unexpectedly ran.'
        }
        catch {
            if ($_.Exception.Message -cne $expected) { throw }
        }
    }
    foreach ($malformed in @('traversal','link')) {
        $memory = [IO.MemoryStream]::new()
        $zip = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($name in @('approval.json','inputs/baseline-manifest.json','inputs/current-manifest.json','inputs/one.baseline.json','inputs/one.current.json')) {
                $target = if ($malformed -eq 'traversal' -and $name -like '*one.current*') { 'inputs/../escape.json' } else { $name }
                $entry = $zip.CreateEntry($target)
                if ($malformed -eq 'link' -and $name -like '*one.current*') { $entry.ExternalAttributes = -1610612736 }
                $stream = $entry.Open()
                try { $stream.WriteByte(123) } finally { $stream.Dispose() }
            }
        }
        finally { $zip.Dispose() }
        $bad = $hostParameters.Clone()
        $bad.ArchiveBytes = $memory.ToArray()
        $memory.Dispose()
        $bad.ExpectedArchiveSha256 = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bad.ArchiveBytes))
        $bad.Claim = { throw 'Unsafe archive attempted to claim the run.' }
        try {
            Invoke-AutomationDriftAssessment @bad
            throw 'A malformed archive unexpectedly ran.'
        }
        catch { if ($_.Exception.Message -cne 'drift.archiveInventory') { throw } }
    }
    # MT1060 records this upstream exception as a failed assertion, not an
    # execution error. A complete set of result IDs is insufficient in this case.
    $faultInputs = Join-Path $temp 'fault-inputs'
    $null = New-Item -ItemType Directory -Path $faultInputs
    $faultSchema = @{
        type='object'; properties=@{
            x=@{type='object'; properties=@{a=@{type='integer'}}; additionalProperties=$false}
        }; required=@('x'); additionalProperties=$false
    }
    $faultBaseline = Join-Path $faultInputs 'nested.baseline.json'
    $faultCurrent = Join-Path $faultInputs 'nested.current.json'
    Write-FixtureJson $faultBaseline @{x=@{a=1}}
    Write-FixtureJson $faultCurrent @{x=@{}}
    $baseline.cases = @(@{
        id='nested'; sha256=(Get-FileHash $faultBaseline).Hash.ToLowerInvariant()
        length=(Get-Item $faultBaseline).Length; schemaRevision='fixture.v1'; schema=$faultSchema; excludeProperties=@()
    })
    $faultManifest = Join-Path $faultInputs 'baseline-manifest.json'
    Write-FixtureJson $faultManifest $baseline
    $faultBaselineHash = (Get-FileHash $faultManifest).Hash.ToLowerInvariant()
    $current.baselineManifestSha256 = $faultBaselineHash
    $current.cases = @(@{id='nested';sha256=(Get-FileHash $faultCurrent).Hash.ToLowerInvariant();length=(Get-Item $faultCurrent).Length})
    Write-FixtureJson (Join-Path $faultInputs 'current-manifest.json') $current
    $approvedDriftRun = New-MaesterDriftRunRoot
    try {
        $approvedDriftReceipt = Initialize-MaesterDriftInput -InputRoot $faultInputs -StagingParent $approvedDriftRun.StagingParent `
            -ExpectedBaselineManifestSha256 $faultBaselineHash -TenantId $tenant -Environment fixture -RunId $runId `
            -ProducerId offline-fixture -ProducerRevision ('a'*40)
        $tempRoot = $approvedDriftRun.OutputParent
        . $configBlock
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $approvedDriftReceipt.StageRoot, 'Process')
        $comparisonRejected = $false
        try {
            $null = Invoke-MaesterApprovedDrift -Receipt $approvedDriftReceipt -RunRoot $approvedDriftRun.Root `
                -OutputParent $approvedDriftRun.OutputParent -TestsPath $testsPath -SuitePath $suite `
                -MaesterInvokeParameters $maesterInvokeParameters
        }
        catch {
            $comparisonRejected = $_.Exception.Data['InvocationException'].Message -ceq 'drift.comparisonError'
        }
        if (-not $comparisonRejected -or (Test-Path -LiteralPath $approvedDriftReceipt.StageRoot)) {
            throw 'The actual locked suite comparator exception did not block the report or clean the stage.'
        }
    }
    finally {
        Remove-DriftOwnedDirectory -Path $approvedDriftRun.Root -Parent $approvedDriftRun.Parent -LeafPattern ('^'+[regex]::Escape($approvedDriftRun.Leaf)+'\z')
    }
    # Give the genuine package loader a clean PowerShell process.
    $jobId = '00000000-0000-0000-0000-000000000043'
    $definition = @{
        TenantId=$tenant; Environment='fixture'; ValidationId=$runId; AccountId=$accountId
        SubscriptionId='00000000-0000-0000-0000-000000000042'; PrincipalId='00000000-0000-0000-0000-000000000044'
        RunbookName='maester-approved-drift-fixture'; PrivateRunContainer='drift-fixture-private'; StorageName='fixturestorage'
        StorageId='/subscriptions/00000000-0000-0000-0000-000000000042/resourcegroups/fixture/providers/microsoft.storage/storageaccounts/fixturestorage'
        ApprovalSha256=$approvalHash; ArchiveSha256=$archive.ArchiveSha256
    }
    $fixturePath = Join-Path $temp 'rendered-drift-fixture.clixml'
    @{Definition=$definition; Artifact=$artifact; JobId=$jobId; PackageCache=$PackageCache} |
        Export-Clixml -LiteralPath $fixturePath
    $renderedFixture = Join-Path $PSScriptRoot 'fixtures/Invoke-AutomationRenderedDriftFixture.ps1'
    $renderedReceipt = & pwsh -NoLogo -NoProfile -File $renderedFixture -FixturePath $fixturePath 2>&1
    if ($LASTEXITCODE -ne 0 -or $renderedReceipt -cnotcontains 'RENDERED_AUTOMATION_DRIFT_FIXTURE_PASSED') {
        throw "Rendered Automation drift fixture failed: $($renderedReceipt -join [Environment]::NewLine)"
    }
    if ((@(Get-ChildItem $inputs -File | Sort-Object Name | Get-FileHash | Select-Object Hash | ConvertTo-Json -Compress) -join '') -cne ($originalHashes -join '')) { throw 'Original input bytes changed.' }
    if ($global:Maester220DriftTransportAttempts -ne 0) { throw 'Network/authentication boundary was reached.' }
    [ordered]@{Kind='OfflineAutomationMaester220ApprovedDriftCompatibility';ModuleVersion='2.2.0';SuiteSha256=(Get-FileHash $suite).Hash.ToLowerInvariant();ApprovedRecordSha256=(Get-FileHash -LiteralPath (Join-Path $hostPackageRoot 'ApprovedDrift/approval.json')).Hash.ToLowerInvariant();TransportAttempts=0;SyntheticPrivateBlobExecution=$true;LockedComparatorErrorRejected=$true;OriginalInputsPreserved=$true;ImmutableArchive=$true;InvalidArchiveApprovalAndRequestRejected=$true;Checks=@($checks.ToArray())} | ConvertTo-Json -Depth 5
} finally {
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $(if ($null -eq $oldAmbient) { [Management.Automation.Language.NullString]::Value } else { $oldAmbient }), 'Process')
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
