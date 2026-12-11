# This adapter runs from the reviewed, privately rendered drift runbook.
# Ordinary Automation jobs do not load this source.
Set-StrictMode -Version Latest

function Get-DriftBearer {
    param([string]$Resource, [string]$TenantId)
    $response = Get-AzAccessToken -ResourceUrl $Resource -TenantId $TenantId -ErrorAction Stop
    if ($response.Token -is [securestring]) {
        return [System.Net.NetworkCredential]::new('', $response.Token).Password
    }
    if ($response.Token -isnot [string] -or -not $response.Token) { throw 'drift.tokenUnavailable' }
    $response.Token
}

function Assert-DriftIdentityClaims {
    param([string]$Token, [hashtable]$Definition)
    try {
        $segments = $Token.Split('.')
        if ($segments.Count -ne 3) { throw 'invalid' }
        $encoded = $segments[1].Replace('-', '+').Replace('_', '/')
        $bytes = [Convert]::FromBase64String($encoded.PadRight(($encoded.Length + 3) -band (-bnot 3), '='))
        $claims = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json -AsHashtable
        if ($claims.tid -ine $Definition.TenantId -or $claims.oid -ine $Definition.PrincipalId) { throw 'mismatch' }
    }
    catch { throw 'drift.managedIdentityMismatch' }
}

function Get-DriftArmResource {
    param([string]$Path, [string]$Version, [string]$Token)
    Invoke-RestMethod -Method Get -Uri "https://management.azure.com${Path}?api-version=$Version" -Headers @{ Authorization = "Bearer $Token" } -MaximumRedirection 0 -ErrorAction Stop
}

function Assert-DriftAutomationTarget {
    param([hashtable]$Definition, [string]$JobId, [string]$ArmToken)
    # ARM validates this exact bearer before its locally parsed binding claims are accepted.
    $account = Get-DriftArmResource -Path $Definition.AccountId -Version '2023-11-01' -Token $ArmToken
    $jobResourceId = "$($Definition.AccountId)/jobs/$JobId"
    $job = Get-DriftArmResource -Path $jobResourceId -Version '2023-11-01' -Token $ArmToken
    $storage = Get-DriftArmResource -Path $Definition.StorageId -Version '2023-05-01' -Token $ArmToken
    $container = Get-DriftArmResource -Path "$($Definition.StorageId)/blobServices/default/containers/archive" -Version '2023-05-01' -Token $ArmToken
    Assert-DriftIdentityClaims -Token $ArmToken -Definition $Definition
    if ($account.id -ine $Definition.AccountId -or $account.identity.type -notmatch '(^|,\s*)SystemAssigned($|,)' -or
        $account.identity.principalId -ine $Definition.PrincipalId -or $account.identity.tenantId -ine $Definition.TenantId -or
        $account.tags.environment -cne $Definition.Environment -or $account.tags.solution -ine 'automation-account' -or
        $account.tags.workload -ine 'maester' -or $account.tags.managedBy -ine 'azd') { throw 'drift.automationTargetMismatch' }
    if ($job.id -ine $jobResourceId -or $job.properties.jobId -ine $JobId -or
        $job.properties.runbook.name -cne $Definition.RunbookName -or
        $job.properties.parameters.ApprovedDriftValidationId -cne $Definition.ValidationId) { throw 'drift.jobTargetMismatch' }
    $privateContainer = Get-DriftArmResource -Path "$($Definition.StorageId)/blobServices/default/containers/$($Definition.PrivateRunContainer)" -Version '2023-05-01' -Token $ArmToken
    if ($privateContainer.id -ine "$($Definition.StorageId)/blobServices/default/containers/$($Definition.PrivateRunContainer)" -or
        $privateContainer.properties.publicAccess -ine 'None') {
        throw 'drift.privateInputContainerMismatch'
    }
    if ($storage.id -ine $Definition.StorageId -or $storage.name -cne $Definition.StorageName -or
        $storage.properties.allowBlobPublicAccess -isnot [bool] -or $storage.properties.allowBlobPublicAccess -or
        $container.id -ine "$($Definition.StorageId)/blobServices/default/containers/archive" -or $container.properties.publicAccess -ine 'None') {
        throw 'drift.privateArchiveMismatch'
    }
}

function Invoke-DriftArchiveBlob {
    param([string]$Method, [hashtable]$Definition, [string]$BlobPath, [string]$Token, [byte[]]$Bytes, [string]$ContentType)
    $headers = @{
        Authorization = "Bearer $Token"
        'x-ms-version' = '2023-11-03'
        'x-ms-date' = [datetime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    $container = if ($BlobPath.StartsWith('results/', [StringComparison]::Ordinal)) { 'archive' } else { $Definition.PrivateRunContainer }
    $request = @{
        Method = $Method; Uri = "https://$($Definition.StorageName).blob.core.windows.net/$container/approved-drift/$BlobPath"
        Headers = $headers; MaximumRedirection = 0; SkipHttpErrorCheck = $true
        ConnectionTimeoutSeconds = 20; OperationTimeoutSeconds = 45; ErrorAction = 'Stop'
    }
    if ($Method -ceq 'Get') { $headers['x-ms-range'] = 'bytes=0-16800000' }
    else {
        $headers['If-None-Match'] = '*'
        $headers['x-ms-blob-type'] = 'BlockBlob'
        $request.Body = $Bytes
        $request.ContentType = $ContentType
    }
    Invoke-WebRequest @request
}

function Invoke-VerifiedAutomationDriftJob {
    param([hashtable]$Definition, [string]$JobId, [string]$PrivateRoot, [string]$VerifiedModules)
    $ErrorActionPreference = 'Stop'
    $null = Disable-AzContextAutosave -Scope Process
    $null = Connect-AzAccount -Identity -Tenant $Definition.TenantId -Subscription $Definition.SubscriptionId -Scope Process -ErrorAction Stop
    $context = Get-AzContext
    if ($context.Subscription.Id -ine $Definition.SubscriptionId -or $context.Tenant.Id -ine $Definition.TenantId) { throw 'drift.azureContextMismatch' }
    $armToken = Get-DriftBearer -Resource 'https://management.azure.com/' -TenantId $Definition.TenantId
    Assert-DriftAutomationTarget -Definition $Definition -JobId $JobId -ArmToken $armToken
    $null = Connect-MgGraph -Identity -ContextScope Process -NoWelcome -ErrorAction Stop
    Assert-MaesterDriftTenantContext -ExpectedTenantId $Definition.TenantId
    $storageToken = Get-DriftBearer -Resource 'https://storage.azure.com/' -TenantId $Definition.TenantId
    Assert-DriftIdentityClaims -Token $storageToken -Definition $Definition
    $blobResponse = Invoke-DriftArchiveBlob -Method Get -Definition $Definition -BlobPath "inputs/$($Definition.ArchiveSha256).zip" -Token $storageToken
    if ($blobResponse.StatusCode -ne 206 -or $blobResponse.Content -isnot [byte[]] -or $blobResponse.Content.Length -gt 16800000 -or
        [string]$blobResponse.Headers['Content-Range'] -cnotmatch '^bytes 0-(\d+)/(\d+)$' -or
        [long]$Matches[1] + 1 -ne $blobResponse.Content.Length -or [long]$Matches[2] -ne $blobResponse.Content.Length) {
        throw 'drift.archiveReadFailed'
    }
    $blobRequest = ${function:Invoke-DriftArchiveBlob}
    $claim = {
        param($RequestId,$Digest)
        $payload = @{ schemaVersion='1.0'; jobId=$JobId; validationId=$RequestId; archiveSha256=$Digest } | ConvertTo-Json -Compress
        $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
        $response = & $blobRequest -Method Put -Definition $Definition -BlobPath "claims/$RequestId.json" -Token $storageToken -Bytes $bytes -ContentType 'application/json'
        if ($response.StatusCode -eq 412) { return $false }
        if ($response.StatusCode -ne 201) { throw 'drift.claimWriteFailed' }
        $true
    }.GetNewClosure()
    $publish = {
        param($RequestId,$result)
        $artifacts = @(
            @{ Name='approved-drift.html'; Path=$result.OutputHtmlPath; Type='text/html' }
            @{ Name='approved-drift.json'; Path=$result.OutputJsonPath; Type='application/json' }
            @{ Name='approved-drift.md'; Path=$result.OutputMarkdownPath; Type='text/markdown' }
            @{ Name='approved-drift-summary.md'; Path=$result.OutputSummaryPath; Type='text/markdown' }
            @{ Name='pester-junit.xml'; Path=$result.JunitPath; Type='application/xml' }
        )
        foreach ($report in $artifacts) {
            if ((Get-Item -LiteralPath $report.Path).Length -gt 16777216) { throw 'drift.reportSize' }
            $bytes = [IO.File]::ReadAllBytes($report.Path)
            $response = & $blobRequest -Method Put -Definition $Definition -BlobPath "results/$RequestId/$($report.Name)" -Token $storageToken -Bytes $bytes -ContentType $report.Type
            if ($response.StatusCode -ne 201) { throw 'drift.reportWriteFailed' }
        }
        $receipt = @{schemaVersion='1.0'; jobId=$JobId; validationId=$RequestId; artifacts=@($artifacts.Name)} | ConvertTo-Json -Compress
        $response = & $blobRequest -Method Put -Definition $Definition -BlobPath "results/$RequestId/completed.json" -Token $storageToken -Bytes ([Text.Encoding]::UTF8.GetBytes($receipt)) -ContentType 'application/json'
        if ($response.StatusCode -ne 201) { throw 'drift.receiptWriteFailed' }
    }.GetNewClosure()
    $suite = Join-Path $VerifiedModules 'Maester/2.2.0/maester-tests/Maester/Drift/MT1060Drift.tests.ps1'
    $testRoot = Join-Path $PrivateRoot 'suite'
    $null = [IO.Directory]::CreateDirectory($testRoot)
    $isolatedSuite = Join-Path $testRoot 'MT1060Drift.tests.ps1'
    Copy-Item -LiteralPath $suite -Destination $isolatedSuite
    $invocation = @{
        Path = $testRoot; NonInteractive = $true; SkipGraphConnect = $true
        DisableTelemetry = $true; SkipVersionCheck = $true
        PesterConfiguration = [PesterConfiguration]@{ TestRegistry = @{ Enabled = $false } }
    }
    $parameters = @{
        ArchiveBytes = $blobResponse.Content; ExpectedArchiveSha256 = $Definition.ArchiveSha256; ExpectedApprovalSha256 = $Definition.ApprovalSha256
        ValidationId = $Definition.ValidationId; AutomationAccountResourceId = $Definition.AccountId; EnvironmentName = $Definition.Environment
        TestsPath = $testRoot; SuitePath = $isolatedSuite; MaesterInvokeParameters = $invocation; Claim = $claim; Publish = $publish
    }
    Invoke-AutomationDriftAssessment @parameters
}
