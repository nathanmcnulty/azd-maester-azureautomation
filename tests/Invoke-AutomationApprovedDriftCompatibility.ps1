#Requires -Version 7.6
# Exercises the Automation drift package and adapter with the locked upstream suite and synthetic data.
[CmdletBinding()]
param([string]$MaesterManifest)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 6.2.0 -Force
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
$invokeBlock = {
    try {
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $approvedDriftReceipt.StageRoot, 'Process')
        $driftResult = Invoke-MaesterApprovedDrift -Receipt $approvedDriftReceipt -RunRoot $approvedDriftRun.Root `
            -OutputParent $approvedDriftRun.OutputParent -TestsPath $testsPath -SuitePath $suite `
            -MaesterInvokeParameters $maesterInvokeParameters
    }
    finally {
        $restore = if ($null -eq $expectedAmbient) { [Management.Automation.Language.NullString]::Value } else { $expectedAmbient }
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restore, 'Process')
    }
}
$global:Maester220DriftTransportAttempts = 0
foreach ($command in @('Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Connect-AzAccount','Connect-ExchangeOnline','Connect-MicrosoftTeams','Install-Module','Send-MtMail','Send-MtTeamsMessage','az')) {
    Set-Item -Path "function:global:$command" -Value { $global:Maester220DriftTransportAttempts++; throw 'OFFLINE_TRANSPORT_FORBIDDEN' }
}
function Write-FixtureJson($Path, $Value) {
    [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 20 -Compress), [Text.UTF8Encoding]::new($false))
}
$temp = [IO.Directory]::CreateTempSubdirectory('maester-automation-drift-fixture-').FullName
$oldAmbient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
$checks = [Collections.Generic.List[object]]::new()
try {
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
    foreach ($ambient in @('absent','empty','inherited')) {
        $value = switch ($ambient) { 'absent' { [Management.Automation.Language.NullString]::Value }; 'empty' { '' }; 'inherited' { 'unapproved-inherited-fixture' } }
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $value, 'Process')
        $expectedAmbient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
        $approvedDriftRun = New-MaesterDriftRunRoot
        try {
            $driftParameters = $request.Parameters
            $approvedDriftReceipt = Initialize-MaesterDriftInput @driftParameters -InputRoot $request.InputRoot -StagingParent $approvedDriftRun.StagingParent
            $tempRoot = $approvedDriftRun.OutputParent
            . $configBlock
            . $invokeBlock
            foreach ($path in @($driftResult.OutputHtmlPath,$driftResult.OutputJsonPath,$driftResult.OutputMarkdownPath,$driftResult.OutputSummaryPath,$driftResult.JunitPath)) {
                if ((Get-Content -LiteralPath $path -Raw) -match 'AUTOMATION-DRIFT-(BASELINE|CURRENT)-CANARY-') {
                    throw ('Excluded value was found in generated ' + [IO.Path]::GetFileName($path))
                }
            }
            $r = $driftResult.Result
            if ([string]$r.CurrentVersion -cne '2.2.0' -or $r.TotalCount -ne 9 -or $r.PassedCount -ne 7 -or $r.FailedCount -ne 2 -or $r.ErrorCount -ne 0) { throw 'Unexpected real 2.2.0 drift accounting.' }
            if (Test-Path $approvedDriftReceipt.StageRoot) { throw 'Prepared stage was not cleaned.' }
            $actualAmbient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
            if (($null -eq $actualAmbient) -ne ($null -eq $expectedAmbient) -or $actualAmbient -cne $expectedAmbient) { throw 'Ambient state changed.' }
            $checks.Add([ordered]@{Ambient=$ambient;Total=9;Passed=7;IntentionalFindings=2;Errors=0;StageRemoved=$true})
        } finally {
            Remove-DriftOwnedDirectory -Path $approvedDriftRun.Root -Parent $approvedDriftRun.Parent -LeafPattern ('^'+[regex]::Escape($approvedDriftRun.Leaf)+'\z')
        }
        if (Test-Path $approvedDriftRun.Root) { throw 'Owned run root was not removed.' }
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
    if ((@(Get-ChildItem $inputs -File | Sort-Object Name | Get-FileHash | Select-Object Hash | ConvertTo-Json -Compress) -join '') -cne ($originalHashes -join '')) { throw 'Original input bytes changed.' }
    if ($global:Maester220DriftTransportAttempts -ne 0) { throw 'Network/authentication boundary was reached.' }
    [ordered]@{Kind='OfflineAutomationMaester220ApprovedDriftCompatibility';ModuleVersion='2.2.0';SuiteSha256=(Get-FileHash $suite).Hash.ToLowerInvariant();ApprovedRecordSha256=(Get-FileHash -LiteralPath (Join-Path $hostPackageRoot 'ApprovedDrift/approval.json')).Hash.ToLowerInvariant();TransportAttempts=0;LockedComparatorErrorRejected=$true;OriginalInputsPreserved=$true;Checks=@($checks.ToArray())} | ConvertTo-Json -Depth 5
} finally {
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $(if ($null -eq $oldAmbient) { [Management.Automation.Language.NullString]::Value } else { $oldAmbient }), 'Process')
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
