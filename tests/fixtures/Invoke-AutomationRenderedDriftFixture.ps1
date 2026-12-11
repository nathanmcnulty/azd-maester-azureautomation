#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$FixturePath)
$ErrorActionPreference = 'Stop'
$settings = Import-Clixml -LiteralPath $FixturePath
$definition = $settings.Definition
$artifact = $settings.Artifact
$jobId = $settings.JobId
$packageCache = $settings.PackageCache
$runId = $definition.ValidationId

$global:AutomationDriftJobFixture = @{
    Definition=$definition
    JobId=$jobId
    BlobBytes=[IO.File]::ReadAllBytes($artifact.ArchivePath)
    Calls=[Collections.Generic.List[string]]::new()
    Claimed=$false; PackageCache=$PackageCache; ArchiveFetches=[Collections.Generic.List[string]]::new()
}
$fixture = $global:AutomationDriftJobFixture
$claims = @{ tid=$definition.TenantId; oid=$definition.PrincipalId } | ConvertTo-Json -Compress
$fixture.Token = 'x.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($claims)).TrimEnd('=') + '.x'
function global:Disable-AzContextAutosave {
    param($Scope)
    if ($Scope -ne 'Process') { throw 'Cloud scope drift.' }
    $global:AutomationDriftJobFixture.Calls.Add('Auth:Disable-AzContextAutosave')
    # Preserve the genuine suite while preventing fixture telemetry from impersonating Azure.
    $loaded = Get-Module Maester
    if ($loaded) {
        & $loaded {
            function script:Get-MgContext { $null }
            function script:Get-AzContext { $null }
        }
    }
}
function global:Get-MgContext { return @{TenantId=$global:AutomationDriftJobFixture.Definition.TenantId} }
function global:Invoke-MgGraphRequest { throw 'Unexpected Graph transport.' }
function global:Connect-AzAccount {
    param([switch]$Identity, $Tenant, $Subscription, $Scope, $ErrorAction)
    $d = $global:AutomationDriftJobFixture.Definition
    if (-not $Identity -or $Tenant -ne $d.TenantId -or $Subscription -ne $d.SubscriptionId -or $Scope -ne 'Process') { throw 'Unexpected Azure authentication.' }
}
function global:Connect-MgGraph {
    param([switch]$Identity, $ContextScope, [switch]$NoWelcome, $ErrorAction)
    if (-not $Identity -or $ContextScope -ne 'Process') { throw 'Unexpected Graph authentication.' }
}
function global:Get-AzContext {
    $d = $global:AutomationDriftJobFixture.Definition
    @{Tenant=@{Id=$d.TenantId}; Subscription=@{Id=$d.SubscriptionId}}
}
function global:Get-AzAccessToken {
    param($ResourceUrl, $TenantId, $ErrorAction)
    $f = $global:AutomationDriftJobFixture
    if ($ResourceUrl -notin @('https://management.azure.com/','https://storage.azure.com/') -or $TenantId -ne $f.Definition.TenantId) { throw 'Unexpected token scope.' }
    @{Token=$f.Token}
}
function global:Invoke-RestMethod {
    param($Method,$Uri,$Headers,$MaximumRedirection,$ErrorAction)
    $f = $global:AutomationDriftJobFixture
    $d = $f.Definition
    if ($Method -ne 'Get' -or $Headers.Authorization -cne "Bearer $($f.Token)" -or $MaximumRedirection -ne 0) { throw 'Unexpected ARM request.' }
    $f.Calls.Add("ARM:$Uri")
    $id = ([uri]$Uri).AbsolutePath
    switch ($id) {
        $d.AccountId {
            return @{id=$id; tags=@{environment=$d.Environment; solution='automation-account'; workload='maester'; managedBy='azd'}; identity=@{type='SystemAssigned'; principalId=$d.PrincipalId; tenantId=$d.TenantId}}
        }
        "$($d.AccountId)/jobs/$($f.JobId)" {
            return @{id=$id;properties=@{jobId=$f.JobId;runbook=@{name=$d.RunbookName};parameters=@{ApprovedDriftValidationId=$d.ValidationId}}}
        }
        $d.StorageId { return @{id=$id;name=$d.StorageName;properties=@{allowBlobPublicAccess=$false}} }
        "$($d.StorageId)/blobServices/default/containers/archive" { return @{id=$id;properties=@{publicAccess='None'}} }
        "$($d.StorageId)/blobServices/default/containers/$($d.PrivateRunContainer)" { return @{id=$id;properties=@{publicAccess='None'}} }
        default { throw 'Unapproved ARM target.' }
    }
}
function global:Invoke-WebRequest {
    param($Method,$Uri,$Headers,$MaximumRedirection,[switch]$SkipHttpErrorCheck,$ConnectionTimeoutSeconds,$OperationTimeoutSeconds,$Body,$ContentType,$ErrorAction,$OutFile)
    $f = $global:AutomationDriftJobFixture
    if ($OutFile -and $Uri -cmatch '^https://www\.powershellgallery\.com/api/v2/package/([A-Za-z.]+)/([0-9.]+)$') {
        $name = "$($Matches[1]).$($Matches[2]).nupkg"
        $f.ArchiveFetches.Add($name)
        if ($f.FailGraphDownload -and $name -like 'Microsoft.Graph.Authentication.*') {
            throw 'fixture.graphDownloadFailed'
        }
        Copy-Item -LiteralPath (Join-Path $f.PackageCache $name) -Destination $OutFile
        return
    }
    $d = $f.Definition
    if ($Headers.Authorization -cne "Bearer $($f.Token)" -or $MaximumRedirection -ne 0) { throw 'Unexpected Blob token or redirect setting.' }
    $f.Calls.Add("${Method}:$Uri")
    $prefix = "https://$($d.StorageName).blob.core.windows.net"
    if ($Method -eq 'Get') {
        if ($Uri -cne "$prefix/$($d.PrivateRunContainer)/approved-drift/inputs/$($d.ArchiveSha256).zip" -or -not $Headers['x-ms-range']) { throw 'Wrong private input path or range.' }
        $length = $f.BlobBytes.Length
        return @{StatusCode=206;Content=$f.BlobBytes;Headers=@{'Content-Range'="bytes 0-$($length-1)/$length"}}
    }
    if ($Method -ne 'Put' -or $Headers['If-None-Match'] -cne '*' -or $Headers['x-ms-blob-type'] -cne 'BlockBlob') { throw 'Write was not create-only.' }
    if ($Uri -ceq "$prefix/$($d.PrivateRunContainer)/approved-drift/claims/$($d.ValidationId).json") {
        if ($f.Claimed) { return @{StatusCode=412} }
        $f.Claimed = $true
        return @{StatusCode=201}
    }
    if (-not $f.Claimed -or -not $Uri.StartsWith("$prefix/archive/approved-drift/results/$($d.ValidationId)/", [StringComparison]::Ordinal)) { throw 'Write escaped the approved report path.' }
    if ([Text.Encoding]::UTF8.GetString([byte[]]$Body) -match 'AUTOMATION-DRIFT-(BASELINE|CURRENT)-CANARY-') { throw 'Planted value reached publication.' }
    return @{StatusCode=201}
}
if (-not $IsLinux) { throw 'The rendered Automation drift compatibility fixture requires Linux.' }
$metadataFixtureSaved = Get-Variable PSPrivateMetadata -Scope Global -ErrorAction SilentlyContinue
$global:PSPrivateMetadata = @{ JobId = [guid]$jobId }
$privateBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-approved-automation-job-*' | Select-Object -ExpandProperty FullName)
$modulePathBefore = $env:PSModulePath
try {
    $fixture.FailGraphDownload = $true
    $graphRootsBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-verified-graph-*' | Select-Object -ExpandProperty FullName)
    try {
        & $artifact.RunbookPath -ApprovedDriftValidationId $runId
        throw 'Graph setup failure was ignored.'
    }
    catch { if ($_.Exception.Message -cne 'fixture.graphDownloadFailed') { throw } }
    $failedGraphRoots = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-verified-graph-*' | Select-Object -ExpandProperty FullName)
    if (($graphRootsBefore -join ',') -cne ($failedGraphRoots -join ',') -or $fixture.Calls.Count) {
        throw 'Failed Graph download retained a cache or reached a provider.'
    }
    $fixture.FailGraphDownload = $false
    $fixture.ArchiveFetches.Clear()

    try { $boundJob = & $artifact.RunbookPath -ApprovedDriftValidationId $runId }
    catch { throw "Initial rendered job: $($_.ScriptStackTrace) | $($_.Exception.Message)" }
    if ($boundJob.CaseCount -ne 2 -or $boundJob.Publication -cne 'completed' -or @($fixture.Calls | Where-Object { $_ -like 'Put:*' }).Count -ne 7 -or
        $fixture.Calls[-1] -notlike '*/completed.json') { throw 'Incomplete rendered-job publication or completion receipt.' }
    $resultWrites = @($fixture.Calls | Where-Object { $_ -like 'Put:*/results/*' }).Count
    try {
        & $artifact.RunbookPath -ApprovedDriftValidationId $runId
        throw 'Unexpected repeated job publication.'
    }
    catch {
        if ($_.Exception.Message -cne 'drift.runAlreadyClaimed') {
            throw "Rendered job replay: $($_.ScriptStackTrace) | $($_.Exception.Message)"
        }
    }

    if (@($fixture.ArchiveFetches | Sort-Object -Unique).Count -ne 4 -or $fixture.ArchiveFetches.Count -ne 7) {
        throw 'Rendered jobs did not load the four locked runtime packages and reuse the verified Graph code.'
    }
    $providerCallCount = $fixture.Calls.Count
    $graphManifest = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-verified-graph-*' |
        Where-Object FullName -NotIn $graphRootsBefore |
        Get-ChildItem -Recurse -File -Filter 'Microsoft.Graph.Authentication.psd1')
    if ($graphManifest.Count -ne 1) { throw 'Could not identify the verified Graph cache.' }
    $manifestPath = $graphManifest[0].FullName
    $originalManifest = [IO.File]::ReadAllBytes($manifestPath)
    Add-Content -LiteralPath $manifestPath -Value '# fixture cache drift'
    try {
        & $artifact.RunbookPath -ApprovedDriftValidationId $runId
        throw 'Modified extracted Graph code was accepted.'
    }
    catch { if ($_.Exception.Message -cne 'drift.graphRuntimeCacheDigest') { throw } }
    [IO.File]::WriteAllBytes($manifestPath, $originalManifest)
    $linkPath = Join-Path $graphManifest[0].DirectoryName 'unexpected.ps1'
    $null = New-Item -ItemType SymbolicLink -Path $linkPath -Target $manifestPath
    try {
        & $artifact.RunbookPath -ApprovedDriftValidationId $runId
        throw 'Unexpected link in Graph cache was accepted.'
    }
    catch { if ($_.Exception.Message -cne 'drift.graphRuntimeCacheInventory') { throw } }
    if ($fixture.Calls.Count -ne $providerCallCount) { throw 'Modified cached code reached authentication or a provider.' }
}
finally {
    if ($metadataFixtureSaved) { $global:PSPrivateMetadata = $metadataFixtureSaved.Value }
    else { Remove-Variable PSPrivateMetadata -Scope Global -ErrorAction SilentlyContinue }
}
$privateAfter = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-approved-automation-job-*' | Select-Object -ExpandProperty FullName)
if ($env:PSModulePath -cne $modulePathBefore -or ($privateBefore -join ',') -cne ($privateAfter -join ',')) { throw 'Rendered job cleanup was incomplete.' }
if (@($fixture.Calls | Where-Object { $_ -like 'Put:*/results/*' }).Count -ne $resultWrites) { throw 'A replay reached report writes.' }
'RENDERED_AUTOMATION_DRIFT_FIXTURE_PASSED'
