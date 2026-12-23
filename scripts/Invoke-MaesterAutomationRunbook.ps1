#Requires -Version 7.6
param(
  [Parameter(Mandatory = $false)]
  [string]$StorageAccountName,

  [Parameter(Mandatory = $false)]
  [string]$WebAppName,

  [Parameter(Mandatory = $false)]
  [string]$WebAppResourceGroupName,

  [Parameter(Mandatory = $false)]
  [string]$MailRecipient,

  [Parameter(Mandatory = $false)]
  [string]$ExportContainer = 'archive',

  [Parameter(Mandatory = $false)]
  [string]$DashboardContainer = 'latest',

  [Parameter(Mandatory = $false)]
  [string]$ApprovedDriftValidationId,

  [string]$ApprovedCustomManifestSha256,

  # Boolean is supported by Automation job parameters; opt in explicitly.
  [Parameter(Mandatory = $false)]
  [bool]$RuntimeValidationOnly = $false,

  # The validation caller requests this separately from ordinary jobs.
  [string]$ValidationJobId,
  [bool]$RequireNoMail = $false
)

# The local renderer supplies a single operator-selected job binding. Ordinary
# provision always publishes this null default, with no fresh-mail activation.
$freshMailPlan = $null
if ($null -ne $freshMailPlan -and ($RequireNoMail -or $RuntimeValidationOnly -or
    $PSBoundParameters.ContainsKey('ValidationJobId') -or
    $PSBoundParameters.ContainsKey('ApprovedDriftValidationId') -or
    $PSBoundParameters.ContainsKey('ApprovedCustomManifestSha256'))) {
  throw 'assessment.mailTrialConflict'
}

if ($RequireNoMail -or $PSBoundParameters.ContainsKey('ValidationJobId')) {
  if (-not $RequireNoMail -or $RuntimeValidationOnly -or
      $PSBoundParameters.ContainsKey('ApprovedCustomManifestSha256') -or
      $PSBoundParameters.ContainsKey('ApprovedDriftValidationId') -or
      $ValidationJobId -cnotmatch '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z') {
    throw 'assessment.validationCorrelationInvalid'
  }
  $assessmentStartedAt = [datetimeoffset]::UtcNow
}

# Also enforce at runtime: Automation hosts may not honor #Requires.
if ($PSVersionTable.PSVersion -lt [version]'7.6' -or $PSVersionTable.PSEdition -ne 'Core' -or
    [Environment]::Version.Major -lt 10) {
  throw ('The maintained runbook requires PowerShell 7.6+ Core on .NET 10+. Observed PowerShell={0}; PSEdition={1}; EnvironmentVersion={2}; EnvironmentVersionMajor={3}.' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition, [Environment]::Version, [Environment]::Version.Major)
}

# Azure Automation can share a process between runbook jobs. Keep the ordinary
# and approved paths under the same gate while they use process-wide settings.
$runtimeGate = [Threading.Mutex]::new($false, "AzdMaesterAutomationRunbook-$([Environment]::ProcessId)")
$runtimeGateHeld = $false
$runtimeModulePath = $null
$runtimePathCaptured = $false
try {
  try { $runtimeGateHeld = $runtimeGate.WaitOne([timespan]::FromMinutes(5)) }
  catch [Threading.AbandonedMutexException] {
    $runtimeGateHeld = $true
    throw 'drift.runtimeGateAbandoned'
  }
  if (-not $runtimeGateHeld) { throw 'drift.runtimeGateBusy' }
  $runtimeModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
  $runtimePathCaptured = $true

$ErrorActionPreference = 'Stop'
$ConfirmPreference = 'None'

if ($PSBoundParameters.ContainsKey('ApprovedCustomManifestSha256') -and
    $PSBoundParameters.ContainsKey('ApprovedDriftValidationId')) {
  throw 'assessment.conflictingApprovedInputs'
}

# The offline renderer replaces this one assignment in a private copy of the runbook.
$approvedCustomDefinition = $null
$approvedCustomRequested = $PSBoundParameters.ContainsKey('ApprovedCustomManifestSha256')
if ($approvedCustomRequested -ne [bool]$approvedCustomDefinition) {
  throw 'custom.explicitApprovalRequired'
}
if ($RuntimeValidationOnly -and $approvedCustomRequested) {
  throw 'custom.runtimeValidationConflict'
}
$approvedCustomPackage = $null
$approvedPrivateOutput = $null
$approvedPackageModule = $null
$verifiedModuleRoot = $null
$previousModulePath = $env:PSModulePath
try {
if ($approvedCustomRequested) {
  if ($ApprovedCustomManifestSha256 -cnotmatch '^[0-9a-f]{64}\z' -or
      $ApprovedCustomManifestSha256 -cne $approvedCustomDefinition.ManifestSha256) {
    throw 'custom.approvalOrRuntimeMismatch'
  }
  if ($approvedCustomDefinition.ManifestBase64.Length -gt 174764 -or
      $approvedCustomDefinition.ArchiveBase64.Length -gt 11184812) { throw 'custom.sizeLimit' }
  if ($env:MAESTER_FOLDER_DRIFT) { throw 'custom.ambientDriftNotAllowed' }
  $approvedPackageModule = New-Module -Name 'Maester.ApprovedAutomationCustom' -ScriptBlock $approvedCustomDefinition.Verifier
  Import-Module -ModuleInfo $approvedPackageModule -Prefix Approved
  $approvedCustomPackage = Read-ApprovedMaesterCustomPackageBytes `
    -ManifestBytes ([Convert]::FromBase64String($approvedCustomDefinition.ManifestBase64)) `
    -ArchiveBytes ([Convert]::FromBase64String($approvedCustomDefinition.ArchiveBase64)) `
    -ManifestSha256 $ApprovedCustomManifestSha256
  if ($approvedCustomPackage.Manifest.PermissionGaps.Count) { throw 'custom.unresolvedPermissions' }
  if ($StorageAccountName -and $StorageAccountName -cne $approvedCustomDefinition.StorageAccountName) {
    throw 'custom.approvedArchiveMismatch'
  }
  $StorageAccountName = $approvedCustomDefinition.StorageAccountName
}

# Azure Automation currently accepts a package contentLink with an incorrect
# contentHash. Verify the bytes again in the runbook before importing modules.
$runtimePackages = @{
  'Az.Accounts' = @{ Version = '5.5.3'; Sha256 = '5A8BE006E80A7CA66134DF1F28E0EAD93EF4BC437685B647B6720583CB58E615' }
  'Maester' = @{ Version = '2.2.0'; Sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C' }
  'Pester' = @{ Version = '6.2.0'; Sha256 = 'E6AC7418D4F12500269AACA58AE56CF1CAAFBBF1AFA2CEC334E289D1CF50A239' }
  'NuGet' = @{ Version = '1.3.3'; Sha256 = 'FCF1A37925C235159AB1C23249F016E65456EA3A36D0EA42DB85F4F15BF7C033' }
  'PackageManagement' = @{ Version = '1.4.8.1'; Sha256 = '7E1F8A75B6BC8A83D8ABFF79F6690FC1DFBD534FD3E5733D97E19BCB5954C13E' }
  'PowerShellGet' = @{ Version = '2.2.5'; Sha256 = '6B8CEBF2A464EAEB31B0A6D627355C30D9D1899DBA0CE3BDD0D4E7AFCA148673' }
  'Microsoft.Graph.Authentication' = @{ Version = '2.41.0'; Sha256 = '42E8B7A8BBA6AFD1910510D8108C1871EE5D12C5A4818CC4C36CA406369A7AFD' }
  'ExchangeOnlineManagement' = @{ Version = '3.10.1'; Sha256 = '545FB0FDF65B96ABED37F4F5B5D7DB661276DDC7DE48A742BB6E7199AB9414A3' }
  'MicrosoftTeams' = @{ Version = '8.0.0'; Sha256 = '6AA426D37913DEE78628AD36DFC26E40161702018479F110F396712E896F2882' }
}

function Assert-LockedGraphRuntimeFiles {
  param([string]$ArchivePath, [string]$Root)

  $archive = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
  try {
    $expectedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $archive.Entries) {
      if (-not $entry.Name) { continue }
      if (-not $expectedPaths.Add($entry.FullName)) { throw 'drift.graphRuntimeCacheInventory' }
    }
    $paths = @(Get-Item -LiteralPath $Root -Force -ErrorAction Stop)
    $paths += @(Get-ChildItem -LiteralPath $Root -Recurse -Force -ErrorAction Stop)
    foreach ($path in $paths) {
      if ($path.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'drift.graphRuntimeCacheInventory' }
      if ($path.PSIsContainer) { continue }
      $relative = [IO.Path]::GetRelativePath($Root, $path.FullName).Replace([IO.Path]::DirectorySeparatorChar, '/')
      if (-not $expectedPaths.Remove($relative)) { throw 'drift.graphRuntimeCacheInventory' }
      $stream = $archive.GetEntry($relative).Open()
      try { $expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) }
      finally { $stream.Dispose() }
      if ((Get-FileHash -LiteralPath $path.FullName -Algorithm SHA256).Hash -cne $expectedHash) { throw 'drift.graphRuntimeCacheDigest' }
    }
    if ($expectedPaths.Count) { throw 'drift.graphRuntimeCacheInventory' }
  }
  finally { $archive.Dispose() }
}

function Repair-MaesterRecommendationDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  $ErrorActionPreference = 'Stop'
  # The locked suite swallows denied discovery and can also lose flattened Graph results.
  # Patch only the private copy and verify the complete source before and after.
  $path = Join-Path $TestsPath 'Maester/Entra/Test-EntraRecommendations.Tests.ps1'
  $file = Get-Item -LiteralPath $path
  if ($file -isnot [IO.FileInfo] -or $file.LinkType) { throw 'assessment.recommendationSourceInvalid' }
  $source = [IO.File]::ReadAllText($path).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $encoding = [Text.UTF8Encoding]::new($false)
  $originalHash = '5EDD5EEF9CA44CFDB8CA3A7E874B412B2659F5C17E7C3AF08D1799E29F5F294D'
  $patchedHash = '55223C90250D8BDEC6DA9AC1886092C4935CD7EC670CF19B8CBB9A0CF6BB073A'
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source)))
  if ($hash -cne $originalHash) { throw 'assessment.recommendationSourceUnrecognized' }
  $beforeDiscovery = @'
BeforeDiscovery {
    try {
        $EntraRecommendationsResponse = Invoke-MtGraphRequest -DisableCache -ApiVersion beta -RelativeUri 'directory/recommendations?$expand=impactedResources' -OutputType Hashtable
        $EntraRecommendations = @($EntraRecommendationsResponse.value)
        Write-Verbose "Found $($EntraRecommendations.Count) Entra recommendations"
    } catch {
        Write-Verbose 'Authentication needed. Please call Connect-MgGraph.'
    }
}
'@
  $afterDiscovery = @'
BeforeDiscovery {
    $graph = [uri](Get-MgEnvironment -Name (Get-MgContext).Environment -ErrorAction Stop).GraphEndpoint
    if (-not $graph.IsAbsoluteUri -or $graph.Scheme -cne 'https') {
        throw 'assessment.recommendationEndpointInvalid'
    }
    $path = '/beta/directory/recommendations'
    $uri = [uri]::new($graph, $path + '?$expand=impactedResources')
    $seenPages = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $seenIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $EntraRecommendations = @(
        do {
            if (-not $seenPages.Add($uri.AbsoluteUri)) { throw 'assessment.recommendationPageRepeated' }
            $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable -ErrorAction Stop
            if ($page -isnot [Collections.IDictionary] -or $page['value'] -isnot [array]) {
                throw 'assessment.recommendationResponseInvalid'
            }
            foreach ($recommendation in $page['value']) {
                if ($recommendation -isnot [Collections.IDictionary] -or
                    $recommendation['id'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['id']) -or
                    -not $seenIds.Add($recommendation['id']) -or
                    $recommendation['displayName'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['displayName']) -or
                    $recommendation['status'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['status'])) {
                    throw 'assessment.recommendationRecordInvalid'
                }
                $recommendation
            }
            $next = $page['@odata.nextLink']
            $uri = $null
            if ($page.Contains('@odata.nextLink') -and
                ($next -isnot [string] -or -not [uri]::TryCreate($next, [UriKind]::Absolute, [ref]$uri) -or
                 $uri.Scheme -cne 'https' -or $uri.Authority -ine $graph.Authority -or
                 $uri.UserInfo -or $uri.Fragment -or $uri.AbsolutePath -cne $path)) {
                throw 'assessment.recommendationContinuationInvalid'
            }
        } while ($uri)
    )
}
'@
  $source = $source.Replace($beforeDiscovery, $afterDiscovery).Replace(
    '-ForEach $EntraRecommendations {', '-ForEach $EntraRecommendations -AllowNullOrEmptyForEach {')
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source))) -cne $patchedHash) {
    throw 'assessment.recommendationPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllText($path, $source, $encoding)
}

function Assert-Maester22EntitlementReads {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$TestsPath,
    [Parameter(Mandatory)][string]$MaesterModuleBase,
    [AllowNull()][AllowEmptyCollection()][object[]]$InvocationErrors
  )

  if (-not $InvocationErrors) { return }
  $suitePath = [IO.Path]::GetFullPath((Join-Path $TestsPath 'Maester/Entra'))
  $modulePath = [regex]::Escape((Join-Path $MaesterModuleBase 'Maester.psm1'))
  $suitePrefix = [regex]::Escape($suitePath + [IO.Path]::DirectorySeparatorChar)
  $pathOptions = if ($IsWindows) { '(?im)' } else { '(?m)' }
  $testName = 'Test-MtEntitlementManagement(?:ValidResourceRoles|DeletedGroups|InactivePolicies|OrphanedResources|ValidApprovers)'
  $wrapperFrame = "$pathOptions^at <ScriptBlock>, $suitePrefix(?<test>$testName)\.Tests\.ps1: line 3\r?$"
  $requestFrame = "$pathOptions^at (?:Invoke-MtGraphRequestCache|Invoke-MtGraphRequest), ${modulePath}: line \d+\r?$"
  $pagingFrame = "$pathOptions^at Complete-Result, ${modulePath}: line \d+\r?$"
  # These exact Maester 2.2.0 lines read a single object the test can report
  # as missing. A missing collection or continuation is incomplete evidence.
  $missingObjectLines = @{
    'Test-MtEntitlementManagementValidResourceRoles' = @(57939, 58018)
    'Test-MtEntitlementManagementDeletedGroups' = @(56733, 56786, 56793, 56854, 56860)
    'Test-MtEntitlementManagementValidApprovers' = @(57616, 57670)
  }

  foreach ($record in $InvocationErrors) {
    if ($record -isnot [Management.Automation.ErrorRecord] -or $record.ScriptStackTrace -cnotmatch $requestFrame) { continue }
    $wrapper = [regex]::Match($record.ScriptStackTrace, $wrapperFrame)
    if (-not $wrapper.Success) { continue }
    $test = $wrapper.Groups['test'].Value
    $exception = $record.Exception
    $status = if ($exception -is [Net.Http.HttpRequestException]) { $exception.StatusCode }
    if ($null -eq $status -and $exception.GetType().FullName -ceq 'Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException') {
      $status = $exception.Response?.StatusCode
    }
    if ($status -eq [Net.HttpStatusCode]::NotFound -and $missingObjectLines.ContainsKey($test) -and
        $record.ScriptStackTrace -cnotmatch $pagingFrame -and
        $record.ScriptStackTrace -cmatch "$pathOptions^at ${test}, ${modulePath}: line (?<line>\d+)\r?$" -and
        [int]$Matches.line -in $missingObjectLines[$test]) { continue }
    throw 'assessment.entitlementReadIncomplete'
  }
}

function Repair-Maester22MdiDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  $ErrorActionPreference = 'Stop'
  # Patch only the reviewed Maester 2.2.0 test in the invocation-owned copy.
  $mdi = 'Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1'
  $original = '178842316bd94c8ef400a0a7f3a64ad8f04664c84085bdd46ae49ec8d8983395'
  $effective = '2a86150f5e4323aab598e589b2874ff4f70ef6ec1eaa4479515e706acb8a06af'
  $mdiPath = Join-Path $TestsPath $mdi
  $file = Get-Item -LiteralPath $mdiPath
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $file.Length -gt 1MB) { throw 'assessment.mdiSourceInvalid' }
  $bytes = [IO.File]::ReadAllBytes($mdiPath)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $original) {
    throw 'assessment.mdiSourceUnrecognized'
  }
  $encoding = [Text.UTF8Encoding]::new($false)
  $mdiSource = $encoding.GetString($bytes)

  # Invoke-MtGraphRequest enumerates value, so its output cannot distinguish a
  # successful empty collection from an absent response. Read the same Graph
  # resource as HTTP, keeping paging and the populated test body.
  $mdiDiscovery = @'
BeforeDiscovery {
    function Stop-MdiDiscovery([string]$Reason) {
        Write-Host "custom.mdiDiagnostic reason=$Reason"
        throw "custom.mdi.$Reason"
    }

    function Assert-MdiJsonKeys([System.Text.Json.JsonElement]$Element) {
        if ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
            $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($property in $Element.EnumerateObject()) {
                if (-not $keys.Add($property.Name)) { throw 'ambiguousObject' }
                Assert-MdiJsonKeys $property.Value
            }
        } elseif ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
            foreach ($member in $Element.EnumerateArray()) { Assert-MdiJsonKeys $member }
        }
    }

    try {
        $environment = (Get-MgContext -ErrorAction Stop).Environment
        if ($environment -isnot [string] -or [string]::IsNullOrWhiteSpace($environment)) { throw 'invalidGraphEnvironment' }
        $graphEndpoint = (Get-MgEnvironment -Name $environment -ErrorAction Stop).GraphEndpoint
        $endpoint = $null
        if ($graphEndpoint -isnot [string] -or -not [uri]::TryCreate($graphEndpoint, [UriKind]::Absolute, [ref]$endpoint) -or
            $endpoint.Scheme -cne 'https' -or $endpoint.UserInfo -or $endpoint.Query -or
            $endpoint.Fragment -or $endpoint.AbsolutePath -cne '/') { throw 'invalidGraphEndpoint' }
        $path = '/beta/security/identities/healthIssues'
        $uri = [uri]::new($endpoint, $path)
    } catch {
        Stop-MdiDiscovery 'graphContext'
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $MdiAllHealthIssues = [System.Collections.Generic.List[object]]::new()
    do {
        if ($seen.Count -ge 256) { Stop-MdiDiscovery 'pageLimit' }
        if (-not $seen.Add($uri.AbsoluteUri)) { Stop-MdiDiscovery 'invalidNextLink' }
        $httpStatus = $null
        try {
            $response = Invoke-MgGraphRequest -Method GET -Uri $uri -Headers @{ ConsistencyLevel = 'eventual' } `
                -OutputType HttpResponseMessage -StatusCodeVariable httpStatus -SkipHttpErrorCheck -Verbose:$false -Debug:$false -ErrorAction Stop
        } catch [System.Net.Http.HttpRequestException], [System.OperationCanceledException], [System.TimeoutException] {
            Stop-MdiDiscovery 'transport'
        } catch {
            if ($_.CategoryInfo.Category -eq 'AuthenticationError') { Stop-MdiDiscovery 'sdkAuthentication' }
            Stop-MdiDiscovery 'request'
        }
        try {
            # The SDK can return a string for text/plain even in raw response mode.
            if ($response -is [System.Net.Http.HttpResponseMessage]) { $httpStatus = [int]$response.StatusCode }
            $reason = switch ($httpStatus) {
                200 { $null }
                401 { 'http401' }
                403 { 'http403' }
                404 { 'http404' }
                429 { 'http429' }
                { $_ -ge 500 -and $_ -le 599 } { 'http5xx' }
                $null { 'missingResponse' }
                default { 'httpUnexpected' }
            }
            if ($reason) { Stop-MdiDiscovery $reason }
            if ($response -isnot [System.Net.Http.HttpResponseMessage]) { Stop-MdiDiscovery 'invalidResponseType' }
            try { $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
            catch { Stop-MdiDiscovery 'responseRead' }
            $document = $null
            try {
                $document = [System.Text.Json.JsonDocument]::Parse($body)
                Assert-MdiJsonKeys $document.RootElement
                $page = ConvertFrom-Json -InputObject $body -AsHashtable -NoEnumerate -ErrorAction Stop
            } catch { Stop-MdiDiscovery 'invalidJson' }
            finally { if ($document) { $document.Dispose() } }
        } finally {
            if ($response -is [System.Net.Http.HttpResponseMessage]) { $response.Dispose() }
        }
        if ($page -isnot [System.Collections.IDictionary] -or $page['value'] -isnot [array]) {
            Stop-MdiDiscovery 'invalidCollection'
        }
        # The response can contain a property named Keys. Enumerate the dictionary itself.
        foreach ($key in $page.psbase.Keys) {
            if ([string]::Equals($key, 'error', [StringComparison]::OrdinalIgnoreCase) -or
                ([string]::Equals($key, '@odata.nextLink', [StringComparison]::OrdinalIgnoreCase) -and
                 -not [string]::Equals($key, '@odata.nextLink', [StringComparison]::Ordinal))) {
                Stop-MdiDiscovery 'invalidCollection'
            }
        }
        foreach ($issue in $page['value']) {
            if ($issue -isnot [System.Collections.IDictionary] -or
                $issue['displayName'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['displayName']) -or
                $issue['status'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['status']) -or
                $issue['severity'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['severity'])) {
                Stop-MdiDiscovery 'invalidIssue'
            }
            $MdiAllHealthIssues.Add($issue)
        }
        $next = $null
        if ($page.Contains('@odata.nextLink') -and
            ($page['@odata.nextLink'] -isnot [string] -or
             -not [uri]::TryCreate($page['@odata.nextLink'], [UriKind]::Absolute, [ref]$next) -or
             $next.Scheme -cne 'https' -or $next.Authority -ine $endpoint.Authority -or
             $next.AbsolutePath -cne $path -or $next.UserInfo -or $next.Fragment)) {
            Stop-MdiDiscovery 'invalidNextLink'
        }
        $uri = $next
    } while ($uri)

'@
  $mdiEmpty = @'
if ($MdiAllHealthIssues.Count -eq 0) {
    Write-Host 'custom.mdiDiagnostic reason=confirmedEmpty'
    Describe "Defender for Identity health issues" -Tag "Maester", "Defender", "MDI", "MT.1059" {
        It "MT.1059: MDI Health Issues - empty collection" -Tag "MT.1059" {
            Add-MtTestResultDetail -SkippedBecause Custom -SkippedCustomReason 'Microsoft Graph returned an empty Defender for Identity health issues collection.'
        }
    }
}
'@
  $bodyStart = $mdiSource.IndexOf('    $MdiHealthIssues =', [StringComparison]::Ordinal)
  $crlf = "`r`n"
  $mdiBody = $mdiSource.Substring($bodyStart).Replace('-ForEach $MdiHealthIssuesGrouped {',
    '-ForEach $MdiHealthIssuesGrouped -AllowNullOrEmptyForEach:($MdiAllHealthIssues.Count -eq 0) {')
  $resultStart = '        #region Add detailed test description'
  $unknownStatus = @'
        # Graph can return a future status. Preserve a genuine open finding, but
        # do not report an issue resolved when its only unresolved state is unknown.
        if ('Open' -notin $_.Group.status -and
            @($_.Group.status | Where-Object { $_ -notin @('Open', 'Closed', 'Dismissed', 'Suppressed') }).Count -gt 0) {
            Add-MtTestResultDetail -SkippedBecause Custom -SkippedCustomReason 'Microsoft Graph returned an unrecognized Defender for Identity health issue status.'
            return
        }

'@
  $mdiBody = $mdiBody.Replace($resultStart, $unknownStatus.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf + $resultStart)
  $mdiSource = $mdiDiscovery.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf + $mdiBody +
    $crlf + $mdiEmpty.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf

  $patched = $encoding.GetBytes($mdiSource)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($patched)) -ine $effective) {
    throw 'assessment.mdiPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllBytes($mdiPath, $patched)
}

function Repair-Maester22WhatIfDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  # Maester 2.2.0 emits a scalar for a single user. Its bundled CA What-If
  # discovery calls IndexOf on those results. Keep every test and API call;
  # Normalize the five collection assignments in this exact locked file. Pester
  # 6.2 must also explicitly allow empty data on these two contexts; other
  # discovery failures and all real user cases remain enabled.
  $ErrorActionPreference = 'Stop'
  $path = Join-Path $TestsPath 'Maester/Entra/Test-ConditionalAccessWhatIf.Tests.ps1'
  $file = Get-Item -LiteralPath $path -ErrorAction Stop
  if ($file -isnot [IO.FileInfo] -or $file.LinkType) { throw 'assessment.whatIfSourceInvalid' }
  $source = [IO.File]::ReadAllText($path).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $originalHash = '4EAFA3104AA711BB186E0633AC1EF8BA9074F9160AF8573D35570559B03BA384'
  $patchedHash = '0E54A2CD565BEFEF542D2F31AAB002A007108D8A04878791AE905A59DB1BF31C'
  $encoding = [Text.UTF8Encoding]::new($false)
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source)))
  if ($hash -cne $originalHash) { throw 'assessment.whatIfSourceUnrecognized' }
  $before = @'
BeforeDiscovery {
    try {
        $EntraIDPlan = Get-MtLicenseInformation -Product 'EntraID'
        $RegularUsers = Get-MtUser -Count 5 -UserType 'Member'
        $AdminUsers = Get-MtUser -Count 5 -UserType 'Admin'
        $EmergencyAccessUsers = Get-MtUser -Count 5 -UserType 'EmergencyAccess'
        # Remove emergency access users from regular users
        $RegularUsers = $RegularUsers | Where-Object { $_.id -notin $EmergencyAccessUsers.id }
        # Remove emergency access users from admin users
        $AdminUsers = $AdminUsers | Where-Object { $_.id -notin $EmergencyAccessUsers.id }
        Write-Verbose "EntraIDPlan: $EntraIDPlan"
        Write-Verbose "RegularUsers: $($RegularUsers.id)"
        Write-Verbose "AdminUsers: $($AdminUsers.id)"
    } catch {
        $EntraIDPlan = "NotConnected"
    }
}
'@
  $after = @'
BeforeDiscovery {
    $WhatIfDiscoveryComplete = $false
    $RegularUsers = @()
    $EmergencyAccessUsers = @()
    $EntraIDPlan = Get-MtLicenseInformation -Product 'EntraID' -ErrorAction Stop
    $memberCandidates = @(Get-MtUser -Count 5 -UserType 'Member' -ErrorAction Stop -WarningVariable memberWarnings)
    $adminCandidates = @(Get-MtUser -Count 5 -UserType 'Admin' -ErrorAction Stop -WarningVariable adminWarnings)
    $emergencyCandidates = @(Get-MtUser -Count 5 -UserType 'EmergencyAccess' -ErrorAction Stop -WarningVariable emergencyWarnings)
    if ($memberWarnings.Count -or $adminWarnings.Count -or $emergencyWarnings.Count) {
        throw 'assessment.whatIfDiscoveryIncomplete'
    }

    $EmergencyAccessUsers = $emergencyCandidates
    $RegularUsers = @($memberCandidates | Where-Object { $_.id -notin $EmergencyAccessUsers.id })
    $AdminUsers = @($adminCandidates | Where-Object { $_.id -notin $EmergencyAccessUsers.id })
    Write-Verbose "EntraIDPlan: $EntraIDPlan"
    Write-Verbose "RegularUsers: $($RegularUsers.id)"
    $WhatIfDiscoveryComplete = $true
    Write-Verbose "AdminUsers: $($AdminUsers.id)"
}
'@
  $describe = "Describe 'Maester/Entra' -Tag 'CA', 'CAWhatIf', 'LongRunning', 'Maester' {"
  $source = $source.Replace($before, $after).Replace(
    $describe, ($describe + "`n    " + 'if (-not $WhatIfDiscoveryComplete) { return }')).Replace(
    '-ForEach @( $RegularUsers ) {', '-ForEach @( $RegularUsers ) -AllowNullOrEmptyForEach {').Replace(
    '-ForEach @( $EmergencyAccessUsers ) {', '-ForEach @( $EmergencyAccessUsers ) -AllowNullOrEmptyForEach {')
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source))) -cne $patchedHash) {
    throw 'assessment.whatIfPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllText($path, $source, $encoding)
}

function Copy-MaesterRecommendationSuite {
  param([Parameter(Mandatory)][string]$SourcePath, [Parameter(Mandatory)][string]$StageRoot)

  $source = Get-Item -LiteralPath $SourcePath -ErrorAction Stop
  if ($source.LinkType -or (Get-ChildItem -LiteralPath $SourcePath -Recurse -Force -ErrorAction Stop |
      Where-Object LinkType | Select-Object -First 1)) {
    throw 'assessment.recommendationSuiteContainsLink'
  }
  $testPath = Join-Path $StageRoot 'maester-tests'
  Copy-Item -LiteralPath $SourcePath -Destination $testPath -Recurse -Force -ErrorAction Stop
  Repair-MaesterRecommendationDiscovery -TestsPath $testPath
  Repair-Maester22MdiDiscovery -TestsPath $testPath
  Repair-Maester22WhatIfDiscovery -TestsPath $testPath
  $testPath
}

function Import-LockedRuntimeModule {
  param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][hashtable]$PackageLock,
    [Parameter(Mandatory)][string]$DestinationRoot,
    [string]$PackageDirectory,
    [switch]$PassThru
  )

  if (-not $PackageLock.ContainsKey($Name)) { throw "Runtime package '$Name' is not locked." }
  $version = [string]$PackageLock[$Name].Version
  $expectedHash = [string]$PackageLock[$Name].Sha256
  if ($Name -notmatch '^[A-Za-z][A-Za-z0-9.-]*$' -or $version -notmatch '^\d+(\.\d+){1,3}$' -or
      $expectedHash -notmatch '^[A-Fa-f0-9]{64}$') { throw "Invalid runtime package lock for '$Name'." }

  # Graph keeps its assembly resolver for the lifetime of the sandbox.
  # Keep only the verified SDK code at a stable path across runbook jobs.
  $sharedKey = $null
  $existing = $false
  $importStarted = $false
  if ($Name -ceq 'Microsoft.Graph.Authentication' -and -not $PackageDirectory) {
    $sharedKey = "AzdMaesterGraphRuntime:${version}:$expectedHash"
    $cachedRuntime = [AppDomain]::CurrentDomain.GetData($sharedKey)
    if ($cachedRuntime) {
      if (-not $cachedRuntime.Ready) { throw 'drift.graphRuntimeCacheImportFailed' }
      $DestinationRoot = $cachedRuntime.Root
      $existing = $true
    }
    else {
      $DestinationRoot = [IO.Directory]::CreateTempSubdirectory('maester-verified-graph-').FullName
    }
  }

  $target = Join-Path (Join-Path $DestinationRoot $Name) $version
  try {
    if ($sharedKey -and -not $existing) {
      if ($IsWindows) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($sid)
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Set-Acl -LiteralPath $DestinationRoot -AclObject $acl -ErrorAction Stop
      }
      else {
        [IO.File]::SetUnixFileMode($DestinationRoot, [IO.UnixFileMode]448)
      }
    }
    $packagePath = if ($PackageDirectory) { Join-Path $PackageDirectory "$Name.$version.nupkg" }
      else { Join-Path $DestinationRoot "$Name.$version.nupkg" }
    if (-not $PackageDirectory -and -not $existing) {
      Invoke-WebRequest -Uri "https://www.powershellgallery.com/api/v2/package/$Name/$version" -OutFile $packagePath -ErrorAction Stop
    }
    if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) { throw "Locked runtime package '$Name/$version' is missing." }
    if ((Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash -ne $expectedHash) {
      throw "Locked runtime package '$Name/$version' failed SHA-256 verification."
    }
    if (-not $existing) {
      New-Item -ItemType Directory -Path $target -Force | Out-Null
      [IO.Compression.ZipFile]::ExtractToDirectory($packagePath, $target)
    }
    if ($sharedKey) {
      foreach ($itemPath in @($DestinationRoot, (Split-Path -Parent $target), $packagePath)) {
        if ((Get-Item -LiteralPath $itemPath -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) {
          throw 'drift.graphRuntimeCacheInventory'
        }
      }
      Assert-LockedGraphRuntimeFiles -ArchivePath $packagePath -Root $target
    }
    $manifest = Join-Path $target "$Name.psd1"
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw "Locked runtime package '$Name/$version' has no manifest." }
    $importStarted = $true
    if ($sharedKey -and -not $existing) {
      [AppDomain]::CurrentDomain.SetData($sharedKey, @{Root=$DestinationRoot; Ready=$false})
    }
    $imported = Import-Module -Name $manifest -Force -PassThru -ErrorAction Stop |
      Where-Object { $_.Name -eq $Name -and $_.ModuleBase -eq $target -and $_.Version -eq [version]$version }
    if (-not $imported) { throw "Locked runtime package '$Name/$version' was not imported from its verified path." }
  }
  catch {
    if ($sharedKey -and -not $existing -and -not $importStarted) {
      Remove-Item -LiteralPath $DestinationRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    elseif (-not $sharedKey -and (Test-Path -LiteralPath $target)) {
      Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    throw
  }
  if ($sharedKey) { [AppDomain]::CurrentDomain.SetData($sharedKey, @{Root=$DestinationRoot; Ready=$true}) }
  elseif (-not $PackageDirectory) { Remove-Item -LiteralPath $packagePath -Force }
  if ($PassThru) { $imported }
}

# The drift renderer fills only this definition marker in its separate runbook.
$approvedDriftDefinition = $null
if ($PSBoundParameters.ContainsKey('ApprovedDriftValidationId') -or $null -ne $approvedDriftDefinition) {
  if ($RuntimeValidationOnly) { throw 'drift.runtimeValidationConflict' }
  if ($null -eq $approvedDriftDefinition -or
      $ApprovedDriftValidationId -cne $approvedDriftDefinition.ValidationId) {
    throw 'drift.explicitApprovedRequestRequired'
  }
  $metadata = Get-Variable -Name PSPrivateMetadata -ValueOnly -ErrorAction SilentlyContinue
  $jobId = if ($metadata -and $metadata.JobId) { [string]$metadata.JobId.Guid } else { '' }
  if ($jobId -cne $approvedDriftDefinition.JobId) { throw 'drift.jobTargetMismatch' }

  $previousModulePath = $env:PSModulePath
  $private = [IO.Directory]::CreateTempSubdirectory('maester-approved-automation-job-').FullName
  try {
    if ($IsWindows) {
      $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $acl = [Security.AccessControl.DirectorySecurity]::new()
      $acl.SetOwner($sid)
      $acl.SetAccessRuleProtection($true, $false)
      $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
      Set-Acl -LiteralPath $private -AclObject $acl -ErrorAction Stop
    }
    else {
      [IO.File]::SetUnixFileMode($private, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
    }
    $driftModules = Join-Path $private 'runtime'
    $null = [IO.Directory]::CreateDirectory($driftModules)
    $env:PSModulePath = "$driftModules$([IO.Path]::PathSeparator)$previousModulePath"
    foreach ($name in @('Maester.DriftInputs.psm1','Maester.DriftRun.psm1','Maester.AutomationDrift.psm1','Maester.AutomationDriftJob.ps1')) {
      $encoded = $approvedDriftDefinition.Sources[$name]
      [IO.File]::WriteAllBytes((Join-Path $private $name), [Convert]::FromBase64String($encoded))
    }
    foreach ($name in @('Az.Accounts','Microsoft.Graph.Authentication','Pester','Maester')) {
      Import-LockedRuntimeModule -Name $name -PackageLock $runtimePackages -DestinationRoot $driftModules
    }
    Import-Module (Join-Path $private 'Maester.DriftRun.psm1') -Scope Local -ErrorAction Stop
    Import-Module (Join-Path $private 'Maester.AutomationDrift.psm1') -Scope Local -ErrorAction Stop
    . (Join-Path $private 'Maester.AutomationDriftJob.ps1')
    Invoke-VerifiedAutomationDriftJob -Definition $approvedDriftDefinition -JobId $jobId -PrivateRoot $private -VerifiedModules $driftModules
  }
  finally {
    $env:PSModulePath = $previousModulePath
    foreach ($module in @(Get-Module | Where-Object { $_.Path -and $_.Path.StartsWith($private + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal) })) {
      Remove-Module -ModuleInfo $module -Force -ErrorAction Stop
    }
    Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction Stop
  }
  return
}

$verifiedModuleRoot = Join-Path ([IO.Path]::GetTempPath()) "maester-verified-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $verifiedModuleRoot -Force | Out-Null
$env:PSModulePath = "$verifiedModuleRoot$([IO.Path]::PathSeparator)$env:PSModulePath"

function ConvertTo-BoolOrDefault {
  param(
    [Parameter(Mandatory = $false)]
    [string]$Value,
    [Parameter(Mandatory = $true)]
    [bool]$Default
  )

  if ([string]::IsNullOrWhiteSpace($Value)) {
    return $Default
  }

  switch ($Value.Trim().ToLower()) {
    'true' { return $true }
    'false' { return $false }
    default { return $Default }
  }
}

function Get-PlainToken {
  param([Parameter(Mandatory = $true)][string]$ResourceUrl, [string]$ExpectedTenantId)

  $tokenParameters = @{ ResourceUrl = $ResourceUrl; AsSecureString = $true; ErrorAction = 'Stop' }
  if ($ExpectedTenantId) { $tokenParameters.TenantId = $ExpectedTenantId }
  $tokenResponse = Get-AzAccessToken @tokenParameters
  $ssPtr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($tokenResponse.Token)
  try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ssPtr) }
  finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ssPtr) }
}

function Assert-ApprovedAutomationReportTarget {
  param([string]$TenantId, [string]$SubscriptionId, [string]$StorageAccountResourceId)
  $armToken = Get-PlainToken -ResourceUrl 'https://management.azure.com/' -ExpectedTenantId $TenantId
  $headers = @{ Authorization = "Bearer $armToken" }
  $subscriptionUri = "https://management.azure.com/subscriptions/${SubscriptionId}?api-version=2022-12-01"
  $selected = Invoke-RestMethod -Method Get -Uri $subscriptionUri -Headers $headers
  if ($selected.subscriptionId -ne $SubscriptionId -or $selected.tenantId -ne $TenantId -or $selected.state -cne 'Enabled') {
    throw 'custom.subscriptionTargetMismatch'
  }
  $archiveUri = "https://management.azure.com${StorageAccountResourceId}?api-version=2023-05-01"
  $storage = Invoke-RestMethod -Method Get -Uri $archiveUri -Headers $headers
  if ($storage.id -ne $StorageAccountResourceId -or $storage.properties.allowBlobPublicAccess -isnot [bool] -or
      $storage.properties.allowBlobPublicAccess) { throw 'custom.approvedArchiveMismatch' }
}

function ConvertFrom-MaesterMailTimestamp {
  param($Value)

  if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime() }
  if ($Value -is [datetime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) { return ([datetimeoffset]$Value).ToUniversalTime() }
  $parsed = [datetimeoffset]::MinValue
  if ($Value -isnot [string] -or $Value -cnotmatch '(Z|[+-][0-9]{2}:[0-9]{2})\z' -or
      -not [datetimeoffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
    throw 'assessment.mailFreshnessUnverified'
  }
  return $parsed.ToUniversalTime()
}

function Get-MaesterFreshMailToken {
  param([string]$Resource, [string]$TenantId, [string]$PrincipalId)

  $audiences = @{
    'https://management.azure.com/' = @('https://management.azure.com', 'https://management.core.windows.net')
    'https://storage.azure.com/' = @('https://storage.azure.com')
    'https://graph.microsoft.com/' = @('https://graph.microsoft.com', '00000003-0000-0000-c000-000000000000')
  }
  try {
    # This is a fail-closed identity consistency check on a token acquired directly
    # from the process's managed credential. The respective API validates the token.
    $token = Get-PlainToken -ResourceUrl $Resource -ExpectedTenantId $TenantId
    $sections = $token -split '\.'
    if ($sections.Count -ne 3 -or $sections[1] -cnotmatch '\A[A-Za-z0-9_-]{1,16384}\z') { throw 'Opaque token' }
    $claimsSegment = $sections[1].Replace('-', '+').Replace('_', '/')
    $claimsSegment += '=' * ((4 - $claimsSegment.Length % 4) % 4)
    $claims = ConvertFrom-Json -AsHashtable -DateKind String -InputObject ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($claimsSegment)))
    if ($claims -isnot [Collections.IDictionary] -or $claims.aud -isnot [string] -or
        $claims.aud.TrimEnd('/') -cnotin $audiences[$Resource] -or
        $claims.tid -isnot [string] -or $claims.tid -ine $TenantId -or
        $claims.oid -isnot [string] -or $claims.oid -ine $PrincipalId -or
        $claims.Contains('scp') -or
        ($Resource -ceq 'https://graph.microsoft.com/' -and ($claims.roles -isnot [array] -or 'Mail.Send' -cnotin $claims.roles))) {
      throw 'Unexpected credential binding'
    }
    return $token
  }
  catch { throw 'assessment.mailIdentityUnverified' }
}

function Assert-MaesterFreshMailJob {
  param([hashtable]$Plan, [string]$Recipient)

  $metadata = Get-Variable -Name PSPrivateMetadata -ValueOnly -ErrorAction SilentlyContinue
  $actual = [guid]::Empty
  $now = [datetimeoffset]::UtcNow
  $activation = ConvertFrom-MaesterMailTimestamp $Plan.ActivatedUtc
  $expires = ConvertFrom-MaesterMailTimestamp $Plan.ExpiresUtc
  if (-not $metadata -or -not $metadata.JobId -or
      -not [guid]::TryParse([string]$metadata.JobId.Guid, [ref]$actual) -or
      $actual.ToString('D') -cne $Plan.JobId -or $activation -gt $now -or $expires -le $now -or
      $expires -gt $activation.AddHours(1) -or $Recipient -cne $Plan.Recipient) {
    throw 'assessment.mailFreshnessUnverified'
  }

  $armContext = Get-AzContext -ErrorAction Stop
  $graphContext = Get-MgContext -ErrorAction Stop
  if ($armContext.Account.Type -cne 'ManagedService' -or $armContext.Tenant.Id -ne $Plan.TenantId -or
      $graphContext.AuthType -cne 'ManagedIdentity' -or $graphContext.Environment -cne 'Global' -or
      $graphContext.TenantId -ne $Plan.TenantId) {
    throw 'assessment.mailIdentityUnverified'
  }
  try {
    $headers = @{ Authorization = 'Bearer ' + (Get-MaesterFreshMailToken -Resource 'https://management.azure.com/' -TenantId $Plan.TenantId -PrincipalId $Plan.PrincipalId) }
    $origin = 'https://management.azure.com'
    $jobPath = "$($Plan.AutomationAccountId)/jobs/$($Plan.JobId)"
    $job = Invoke-RestMethod -Method Get -Uri "${origin}${jobPath}?api-version=2023-11-01" -Headers $headers -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 30
    $storage = Invoke-RestMethod -Method Get -Uri "$origin$($Plan.StorageAccountId)?api-version=2023-05-01" -Headers $headers -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 30
    $account = Invoke-RestMethod -Method Get -Uri "$origin$($Plan.AutomationAccountId)?api-version=2023-11-01" -Headers $headers -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 30
    $created = ConvertFrom-MaesterMailTimestamp $job.properties.creationTime
    $storageCreated = ConvertFrom-MaesterMailTimestamp $storage.properties.creationTime
    if ($job -isnot [pscustomobject] -or $job.id -isnot [string] -or $job.properties.jobId -isnot [string] -or
        -not [string]::Equals($job.id, $jobPath, [StringComparison]::OrdinalIgnoreCase) -or
        -not [string]::Equals($job.properties.jobId, $Plan.JobId, [StringComparison]::OrdinalIgnoreCase) -or
        $job.properties.runbook.name -cne "maester-mail-$($Plan.JobId)" -or
        $job.properties.status -cne 'Running' -or $created -lt $activation -or $created -gt $now -or
        $storage -isnot [pscustomobject] -or $storage.id -isnot [string] -or
        -not [string]::Equals($storage.id, $Plan.StorageAccountId, [StringComparison]::OrdinalIgnoreCase) -or
        $storageCreated -ne (ConvertFrom-MaesterMailTimestamp $Plan.StorageCreatedUtc) -or
        $storage.properties.allowBlobPublicAccess -isnot [bool] -or $storage.properties.allowBlobPublicAccess -or
        $account -isnot [pscustomobject] -or $account.id -isnot [string] -or
        -not [string]::Equals($account.id, $Plan.AutomationAccountId, [StringComparison]::OrdinalIgnoreCase) -or
        $account.identity.tenantId -ne $Plan.TenantId -or $account.identity.principalId -ne $Plan.PrincipalId -or
        $account.identity.type -cnotin @('SystemAssigned', 'SystemAssigned, UserAssigned')) {
      throw 'assessment.mailFreshnessUnverified'
    }
  }
  catch { throw 'assessment.mailFreshnessUnverified' }
  return $expires
}

function New-MaesterMailClaim {
  param([string]$AccountName, [guid]$JobId, [string]$TenantId, [string]$PrincipalId)

  # Keep claims in the maintained private latest container, outside archive expiry.
  $claimPath = "https://$AccountName.blob.core.windows.net/latest/mail-claims/azure-automation/$($JobId.ToString('D')).json"
  try {
    $headers = @{
      Authorization = 'Bearer ' + (Get-MaesterFreshMailToken -Resource 'https://storage.azure.com/' -TenantId $TenantId -PrincipalId $PrincipalId)
      'x-ms-version' = '2023-11-03'
      'x-ms-date' = [datetime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    $createHeaders = $headers.Clone()
    $createHeaders['If-None-Match'] = '*'
    $createHeaders['x-ms-blob-type'] = 'BlockBlob'
    $createHeaders['x-ms-meta-maesterclaim'] = 'v1'
    $created = Invoke-WebRequest -Method Put -Uri $claimPath -Headers $createHeaders -ContentType 'application/json' -Body '{"schemaVersion":1,"state":"reserved"}' -SkipHttpErrorCheck -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 30
    $errorHeader = $created.Headers['x-ms-error-code']
    if ($created.StatusCode -is [int] -and $created.StatusCode -eq 201 -and $null -eq $errorHeader) {
      return $true
    }
    $errorCodes = @($errorHeader)
    if ($created.StatusCode -is [int] -and $errorCodes.Count -eq 1 -and $errorCodes[0] -is [string] -and
        (($created.StatusCode -eq 412 -and $errorCodes[0] -ceq 'ConditionNotMet') -or
         ($created.StatusCode -eq 409 -and $errorCodes[0] -ceq 'BlobAlreadyExists'))) {
      $existing = Invoke-WebRequest -Method Head -Uri $claimPath -Headers $headers -SkipHttpErrorCheck -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 30
      $markers = @($existing.Headers['x-ms-meta-maesterclaim'])
      if ($existing.StatusCode -is [int] -and $existing.StatusCode -eq 200 -and
          $null -eq $existing.Headers['x-ms-error-code'] -and
          $markers.Count -eq 1 -and $markers[0] -is [string] -and $markers[0] -ceq 'v1') {
        return $false
      }
    }
  }
  catch { throw 'assessment.mailClaimUnverified' }
  throw 'assessment.mailClaimUnverified'
}

function Invoke-MaesterFreshMail {
  param([hashtable]$Plan, [string]$Recipient, [psobject]$Assessment)

  $expires = Assert-MaesterFreshMailJob -Plan $Plan -Recipient $Recipient
  try {
    $body = Send-MtMail -MaesterResults $Assessment -Recipient $Recipient -UserId $Recipient `
      -Subject 'Maester Test Results' -CreateBodyOnly -Verbose:$false -ErrorAction Stop
    if ($body -isnot [hashtable] -or $body.saveToSentItems -cne 'false') { throw 'Unexpected mail template output.' }
    $body.saveToSentItems = $false
    $json = $body | ConvertTo-Json -Depth 15 -Compress -WarningAction Stop
    $token = Get-MaesterFreshMailToken -Resource 'https://graph.microsoft.com/' -TenantId $Plan.TenantId -PrincipalId $Plan.PrincipalId
    if ([string]::IsNullOrWhiteSpace($token)) { throw 'Missing Graph token.' }
  }
  catch { throw 'assessment.mailPreparationFailed' }
  if ([datetimeoffset]::UtcNow -ge $expires) { throw 'assessment.mailFreshnessUnverified' }

  $storageName = ($Plan.StorageAccountId -split '/')[-1]
  if (-not (New-MaesterMailClaim -AccountName $storageName -JobId $Plan.JobId -TenantId $Plan.TenantId -PrincipalId $Plan.PrincipalId)) {
    Write-Output 'Maester mail claim already exists. Delivery remains unverified.'
    return
  }
  if ([datetimeoffset]::UtcNow -ge $expires) { throw 'assessment.mailFreshnessUnverified' }

  # Keep the reservation on every outcome. This call has no application retries.
  $userId = [uri]::EscapeDataString($Recipient)
  try {
    $response = Invoke-WebRequest -Method Post -Uri "https://graph.microsoft.com/v1.0/users/$userId/sendMail" `
      -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body $json `
      -SkipHttpErrorCheck -MaximumRedirection 0 -MaximumRetryCount 0 -TimeoutSec 30
    if ($response.StatusCode -isnot [int] -or $response.StatusCode -ne 202) { throw 'Mail submit was not acknowledged.' }
  }
  catch { throw 'assessment.mailDispatchFailed' }
  Write-Output 'Maester mail submission acknowledged. Delivery remains unverified.'
}

function Set-BlobContent {
  param(
    [Parameter(Mandatory = $true)][string]$AccountName,
    [Parameter(Mandatory = $true)][string]$Container,
    [Parameter(Mandatory = $true)][string]$BlobName,
    [Parameter(Mandatory = $true)][string]$SourcePath,
    [Parameter(Mandatory = $true)][string]$StorageToken,
    [Parameter(Mandatory = $true)][string]$ContentType,
    [string]$AccessTier = 'Cool',
    [string]$ContentEncoding,
    [switch]$CreateOnly
  )

  $uri = "https://$AccountName.blob.core.windows.net/$Container/$BlobName"
  $headers = @{
    'Authorization' = "Bearer $StorageToken"
    'x-ms-version' = '2021-12-02'
    'x-ms-date' = [datetime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    'x-ms-blob-type' = 'BlockBlob'
    'x-ms-access-tier' = $AccessTier
  }

  if (-not [string]::IsNullOrWhiteSpace($ContentEncoding)) {
    $headers['x-ms-blob-content-encoding'] = $ContentEncoding
  }

  if ($CreateOnly) { $headers['If-None-Match'] = '*' }
  Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -InFile $SourcePath -ContentType $ContentType | Out-Null
}

function Compress-GzipFile {
  param(
    [Parameter(Mandatory = $true)][string]$InputPath,
    [Parameter(Mandatory = $true)][string]$OutputPath
  )

  $inputStream = [System.IO.File]::OpenRead($InputPath)
  try {
    $outputStream = [System.IO.File]::Create($OutputPath)
    try {
      $gzipStream = [System.IO.Compression.GzipStream]::new($outputStream, [System.IO.Compression.CompressionMode]::Compress)
      try {
        $inputStream.CopyTo($gzipStream)
      }
      finally {
        $gzipStream.Dispose()
      }
    }
    finally {
      $outputStream.Dispose()
    }
  }
  finally {
    $inputStream.Dispose()
  }
}

function Publish-WebAppContent {
  param(
    [Parameter(Mandatory = $true)][string]$AppName,
    [Parameter(Mandatory = $true)][string]$AppResourceGroupName,
    [Parameter(Mandatory = $true)][string]$SourcePath
  )

  # Use ARM bearer token for Kudu VFS API (works with SCM basic auth disabled)
  $armToken = Get-PlainToken -ResourceUrl 'https://management.azure.com/'
  $kuduHeaders = @{
    'Authorization' = "Bearer $armToken"
    'If-Match'      = '*'
  }

  $kuduUri = "https://$AppName.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html"
  Invoke-RestMethod -Method Put -Uri $kuduUri -Headers $kuduHeaders -InFile $SourcePath -ContentType 'text/html' -ErrorAction Stop | Out-Null

  Write-Output "Published latest report to Web App '$AppName' as index.html"
}

Write-Output "Starting Maester automation runbook at $(Get-Date -Format 'u')"

$defaultModuleReceipts = @(foreach ($name in @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')) {
  $module = Import-LockedRuntimeModule -Name $name -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot -PassThru
  [pscustomobject]@{
    Name = $module.Name
    Version = $module.Version.ToString()
    Path = $module.Path
    ModuleBase = $module.ModuleBase
  }
})

if ($RuntimeValidationOnly) {
  # JSON remains inspectable in Automation output streams. This attests only the
  # seven verified default imports, never optional workloads or managed identity.
  [pscustomobject]@{
    Kind = 'Maester.RuntimeValidation'
    SchemaVersion = 1
    PowerShellVersion = $PSVersionTable.PSVersion.ToString()
    DotNetVersion = [Environment]::Version.ToString()
    Modules = $defaultModuleReceipts
  } | ConvertTo-Json -Depth 5 -Compress
  return
}

if ($RequireNoMail) {
  $assessmentModules = [ordered]@{}
  foreach ($module in $defaultModuleReceipts) { $assessmentModules[$module.Name] = $module.Version }
}

if ($approvedCustomRequested) {
  Disable-AzContextAutosave -Scope Process | Out-Null
  Connect-AzAccount -Identity -Tenant $approvedCustomPackage.Manifest.TenantId `
    -Subscription $approvedCustomPackage.Manifest.SubscriptionId -Scope Process -ErrorAction Stop | Out-Null
  Connect-MgGraph -Identity -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Null
  $armContext = Get-AzContext -ErrorAction Stop
  $graphContext = Get-MgContext -ErrorAction Stop
  if ($armContext.Account.Type -cne 'ManagedService' -or $graphContext.AuthType -cne 'ManagedIdentity' -or
      $graphContext.TokenCredentialType -cne 'ManagedIdentity') { throw 'custom.managedIdentityRequired' }
  Assert-ApprovedMaesterCustomTarget $approvedCustomPackage $graphContext.TenantId $armContext.Tenant.Id $armContext.Subscription.Id
}
elseif ($null -ne $freshMailPlan) {
  Disable-AzContextAutosave -Scope Process | Out-Null
  $subscription = ($freshMailPlan.AutomationAccountId -split '/')[2]
  Connect-AzAccount -Identity -Tenant $freshMailPlan.TenantId -Subscription $subscription -Scope Process -ErrorAction Stop | Out-Null
  Connect-MgGraph -Identity -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Null
}
else {
  Connect-AzAccount -Identity | Out-Null
  Connect-MgGraph -Identity -NoWelcome | Out-Null
}

$tenantId = $null
try {
  $ctx = Get-MgContext
  if ($ctx -and $ctx.TenantId) {
    $tenantId = $ctx.TenantId
  }
}
catch {
}

$includeExchange = $false
$includeTeams = $false
$includeAzure = $false

try {
  $includeExchange = ConvertTo-BoolOrDefault -Value (Get-AutomationVariable -Name 'IncludeExchange') -Default $false
}
catch {
}

try {
  $includeTeams = ConvertTo-BoolOrDefault -Value (Get-AutomationVariable -Name 'IncludeTeams') -Default $false
}
catch {
}

try {
  $includeAzure = ConvertTo-BoolOrDefault -Value (Get-AutomationVariable -Name 'IncludeAzure') -Default $false
}
catch {
}

$moera = $null
if ($includeExchange) {
  Write-Output 'IncludeExchange enabled. Attempting Exchange Online connection using managed identity.'
  if ($RequireNoMail) {
    $module = Import-LockedRuntimeModule -Name 'ExchangeOnlineManagement' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot -PassThru
    $assessmentModules[$module.Name] = $module.Version.ToString()
  }
  else {
    Import-LockedRuntimeModule -Name 'ExchangeOnlineManagement' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot
  }
  try {

    # Resolve tenant initial domain (MOERA) for Organization parameter
    try {
      $domains = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/domains'
      if ($domains -and $domains.value) {
        $initial = @($domains.value | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
        if ($initial -and $initial.id) {
          $moera = $initial.id
        }
      }
    }
    catch {
      Write-Warning ("Could not resolve tenant initial domain for Exchange. Error: {0}" -f $_.Exception.Message)
    }

    # Retry Exchange connection with backoff to handle permission replication delays.
    # Exchange.ManageAsApp and directory roles can take 5-30+ minutes to propagate.
    $exoConnected = $false
    $exoMaxAttempts = 3
    $exoRetryDelay = 30
    for ($exoAttempt = 1; $exoAttempt -le $exoMaxAttempts; $exoAttempt++) {
      try {
        try {
          Connect-ExchangeOnline -ManagedIdentity -ShowBanner:$false | Out-Null
        }
        catch {
          if ($moera) {
            Connect-ExchangeOnline -ManagedIdentity -Organization $moera -ShowBanner:$false | Out-Null
          }
          else {
            throw
          }
        }
        $exoConnected = $true
        break
      }
      catch {
        if ($exoAttempt -lt $exoMaxAttempts) {
          Write-Warning ("Exchange Online connection attempt {0}/{1} failed: {2}. Retrying in {3}s (permissions may still be replicating)..." -f $exoAttempt, $exoMaxAttempts, $_.Exception.Message, $exoRetryDelay)
          Start-Sleep -Seconds $exoRetryDelay
          $exoRetryDelay = [Math]::Min($exoRetryDelay * 2, 120)
        }
        else {
          throw
        }
      }
    }

    if ($exoConnected) {
      Write-Output 'Exchange Online connection established.'

      # Connect to Security & Compliance PowerShell (IPPS) using managed identity
      try {
        $ippsConnectionUri = 'https://ps.compliance.protection.outlook.com/powershell-liveid/'
        $ippsConnectArgs = @{
          ManagedIdentity = $true
          ConnectionUri   = $ippsConnectionUri
          ShowBanner      = $false
        }
        if ($moera) {
          $ippsConnectArgs['Organization'] = $moera
        }
        Connect-ExchangeOnline @ippsConnectArgs | Out-Null
        Write-Output 'Security & Compliance (IPPS) connection established.'
      }
      catch {
        Write-Warning ("Security & Compliance (IPPS) connection failed. Compliance-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
      }
    }
  }
  catch {
    Write-Warning ("Exchange Online connection failed. Exchange-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
  }
}

if ($includeTeams) {
  if ($RequireNoMail) {
    $module = Import-LockedRuntimeModule -Name 'MicrosoftTeams' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot -PassThru
    $assessmentModules[$module.Name] = $module.Version.ToString()
  }
  else {
    Import-LockedRuntimeModule -Name 'MicrosoftTeams' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot
  }
  Write-Output 'IncludeTeams enabled. Attempting Microsoft Teams connection using managed identity.'

  # Retry Teams connection with backoff to handle Entra directory role replication delays.
  $teamsMaxAttempts = 3
  $teamsRetryDelay = 30
  for ($teamsAttempt = 1; $teamsAttempt -le $teamsMaxAttempts; $teamsAttempt++) {
    try {
      try {
        Connect-MicrosoftTeams -Identity | Out-Null
      }
      catch {
        if ($tenantId) {
          Connect-MicrosoftTeams -Identity -TenantId $tenantId | Out-Null
        }
        else {
          throw
        }
      }
      Write-Output 'Microsoft Teams connection established.'
      break
    }
    catch {
      if ($teamsAttempt -lt $teamsMaxAttempts) {
        Write-Warning ("Microsoft Teams connection attempt {0}/{1} failed: {2}. Retrying in {3}s (permissions may still be replicating)..." -f $teamsAttempt, $teamsMaxAttempts, $_.Exception.Message, $teamsRetryDelay)
        Start-Sleep -Seconds $teamsRetryDelay
        $teamsRetryDelay = [Math]::Min($teamsRetryDelay * 2, 120)
      }
      else {
        Write-Warning ("Microsoft Teams connection failed after {0} attempts. Teams-related tests will be skipped. Last error: {1}" -f $teamsMaxAttempts, $_.Exception.Message)
      }
    }
  }
}

if ($includeAzure) {
  Write-Output 'IncludeAzure enabled. Azure connection is already established via Connect-AzAccount -Identity.'
}

if (-not $StorageAccountName) {
  try {
    $StorageAccountName = Get-AutomationVariable -Name 'StorageAccountName'
  }
  catch {
    Write-Warning "Automation variable 'StorageAccountName' not found. Results will stay in temporary storage only."
  }
}

if (-not $WebAppName) {
  try {
    $WebAppName = Get-AutomationVariable -Name 'WebAppName'
    if ([string]::IsNullOrWhiteSpace($WebAppName)) {
      $WebAppName = $null
    }
  }
  catch {
    Write-Verbose "Automation variable 'WebAppName' not found. Web App publishing disabled."
  }
}

if (-not $WebAppResourceGroupName) {
  try {
    $WebAppResourceGroupName = Get-AutomationVariable -Name 'WebAppResourceGroupName'
    if ([string]::IsNullOrWhiteSpace($WebAppResourceGroupName)) {
      $WebAppResourceGroupName = $null
    }
  }
  catch {
    Write-Verbose "Automation variable 'WebAppResourceGroupName' not found. Web App publishing disabled."
  }
}

if (-not $MailRecipient) {
  try {
    $MailRecipient = Get-AutomationVariable -Name 'MailRecipient'
    if ([string]::IsNullOrWhiteSpace($MailRecipient)) {
      $MailRecipient = $null
    }
  }
  catch {
    Write-Verbose "Automation variable 'MailRecipient' not found. Email notifications disabled."
  }
}

if ($RequireNoMail -and -not [string]::IsNullOrWhiteSpace($MailRecipient)) {
  throw 'assessment.mailMustBeDisabled'
}

$maesterModule = Get-Module -Name Maester |
  Where-Object { $_.Version -eq [version]'2.2.0' -and $_.Path.StartsWith($verifiedModuleRoot, [StringComparison]::OrdinalIgnoreCase) } |
  Select-Object -First 1
if (-not $maesterModule) {
  throw 'Maester module version 2.2.0 was not found after import.'
}

$moduleRoot = Split-Path -Path $maesterModule.Path -Parent
$testsCandidates = @(
  (Join-Path -Path $moduleRoot -ChildPath 'maester-tests')
  (Join-Path -Path $moduleRoot -ChildPath 'tests')
)

$testsPath = $null
foreach ($candidate in $testsCandidates) {
  if (-not (Test-Path -Path $candidate -PathType Container)) {
    continue
  }

  $testFile = Get-ChildItem -Path $candidate -Recurse -Filter '*.Tests.ps1' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($testFile) {
    $testsPath = $candidate
    break
  }
}

if (-not $testsPath) {
  throw "Could not locate Maester test files under module path '$moduleRoot'."
}

Write-Output "Using Maester test path: $testsPath"

if ($approvedCustomRequested) {
  $expectedTenant = $approvedCustomPackage.Manifest.TenantId
  $subscriptionId = $approvedCustomPackage.Manifest.SubscriptionId
  $archiveResourceId = $approvedCustomDefinition.StorageAccountResourceId
  Assert-ApprovedAutomationReportTarget -TenantId $expectedTenant -SubscriptionId $subscriptionId -StorageAccountResourceId $archiveResourceId

  $approvedPrivateOutput = New-ApprovedMaesterCustomPrivateRoot
  $config = [PesterConfiguration]@{ TestRegistry = @{ Enabled = $false } }
  $assessment = Invoke-ApprovedMaesterAutomationCustomAssessment -Package $approvedCustomPackage -BuiltInTestsPath $testsPath -InvokeParameters @{
    OutputFolder = $approvedPrivateOutput
    PesterConfiguration = $config
    NonInteractive = $true
    SkipGraphConnect = $true
  }
  $archiveName = "maester-custom-$ApprovedCustomManifestSha256-$([guid]::NewGuid().ToString('N')).html.gz"
  $gzipPath = Join-Path $approvedPrivateOutput $archiveName
  Compress-GzipFile -InputPath $assessment.ReportPath -OutputPath $gzipPath
  $storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/' -ExpectedTenantId $expectedTenant
  Assert-ApprovedAutomationReportTarget -TenantId $expectedTenant -SubscriptionId $subscriptionId -StorageAccountResourceId $archiveResourceId
  Set-BlobContent -AccountName $StorageAccountName -Container 'archive' -BlobName $archiveName -SourcePath $gzipPath `
    -StorageToken $storageToken -ContentType 'application/gzip' -ContentEncoding gzip -CreateOnly
  [IO.Directory]::Delete($approvedPrivateOutput, $true)
  $approvedPrivateOutput = $null
  [ordered]@{
    status = 'Archived'
    archiveBlob = $archiveName
    manifestSha256 = $ApprovedCustomManifestSha256
    archiveSha256 = $assessment.Evidence.ArchiveSha256
    sourceRevision = $assessment.Evidence.SourceRevision
    executed = $assessment.Evidence.ExecutedCount
    findings = $assessment.FailedCount
  } | ConvertTo-Json -Compress | Write-Output
  return
}

$tempRoot = Join-Path -Path $env:TEMP -ChildPath ("maester-{0}-{1}" -f (Get-Date -Format 'yyyyMMddHHmmss'), [guid]::NewGuid().ToString('N'))
New-Item -Path $tempRoot -ItemType Directory -Force | Out-Null
Write-Output "Running Invoke-Maester from test path '$testsPath'"

$junitPath = Join-Path $tempRoot 'pester-junit.xml'
$outputHtmlPath = Join-Path $tempRoot 'assessment.html'
if ((Test-Path -LiteralPath $junitPath) -or (Test-Path -LiteralPath $outputHtmlPath)) {
  throw 'assessment.outputAlreadyExists'
}
$pesterConfig = [PesterConfiguration]@{
  TestRegistry = @{
    Enabled = $false
  }
  TestResult = @{
    Enabled = $true
    OutputFormat = 'JUnitXml'
    OutputPath = $junitPath
    OutputEncoding = 'UTF8'
  }
}

$maesterInvokeParameters = @{
  OutputFolder        = $tempRoot
  OutputFolderFileName = 'assessment'
  NonInteractive      = $true
  DisableTelemetry    = $true
  PassThru            = $true
  PesterConfiguration = $pesterConfig
}

$previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
$assessmentInvocationErrors = @()
$recommendationStage = $null
try {
  $recommendationStage = [IO.Directory]::CreateTempSubdirectory('maester-recommendations-').FullName
  $testsPath = Copy-MaesterRecommendationSuite -SourcePath $testsPath -StageRoot $recommendationStage
  $maesterInvokeParameters['Path'] = $testsPath
  # Drift is not an enabled host feature; exclude it before discovery.
  $pesterConfig.Run.ExcludePath = @((Join-Path $testsPath 'Maester/Drift/MT1060Drift.tests.ps1'))
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [System.Management.Automation.Language.NullString]::Value, 'Process')
  $ErrorActionPreference = 'Continue'
  # Capture emitted errors. ErrorVariable also captures handled Pester assertions.
  $maesterOutput = @(Invoke-Maester @maesterInvokeParameters -ErrorVariable assessmentInvocationErrors 2>&1)
}
catch {
  throw "Invoke-Maester failed: $($_.Exception.Message)"
}
finally {
  $ErrorActionPreference = 'Stop'
  $restoreDriftRoot = if ($null -eq $previousDriftRoot) {
    [System.Management.Automation.Language.NullString]::Value
  } else {
    $previousDriftRoot
  }
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoreDriftRoot, 'Process')

  if ($null -ne $recommendationStage) {
    Remove-Item -LiteralPath $recommendationStage -Recurse -Force -ErrorAction Stop
  }

  # Match the request site in the verified private suite. The engine gate covers other discovery errors.
  $entraSuiteDirectory = [IO.Path]::GetFullPath((Join-Path $testsPath 'Maester/Entra'))
  $regexOptions = if ($IsWindows) { '(?im)' } else { '(?m)' }
  $entraCallSite = $regexOptions + [regex]::Escape(", ${entraSuiteDirectory}$([IO.Path]::DirectorySeparatorChar)")
  $requestSite = $entraCallSite + 'Test-EntraRecommendations\.Tests\.ps1: line 13\r?$'
  if (@($assessmentInvocationErrors | Where-Object {
    $_ -is [Management.Automation.ErrorRecord] -and $_.ScriptStackTrace -cmatch $requestSite
  }).Count -gt 0) {
    throw 'assessment.recommendationDiscoveryRequestFailed'
  }
  # Some entitlement controls catch denied reads and still emit ordinary-looking details.
  # Use the locked test call site and typed HTTP status, preserving actual not-found findings.
  $entitlementCallSite = $entraCallSite + 'Test-MtEntitlementManagement(?:DeletedGroups|InactivePolicies|OrphanedResources|ValidApprovers|ValidResourceRoles)\.Tests\.ps1: line 3\r?$'
  foreach ($requestError in $assessmentInvocationErrors) {
    if ($requestError -isnot [Management.Automation.ErrorRecord] -or $requestError.ScriptStackTrace -cnotmatch $entitlementCallSite) {
      continue
    }
    $exception = $requestError.Exception
    if ($exception -isnot [Net.Http.HttpRequestException]) { continue }
    $status = $exception.StatusCode
    if ($null -eq $status -and $exception.GetType().FullName -ceq 'Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException') {
      $status = $exception.Response?.StatusCode
    }
    if ($status -in [Net.HttpStatusCode]::Unauthorized, [Net.HttpStatusCode]::Forbidden) {
      throw 'assessment.entitlementAuthorizationFailed'
    }
  }
  Assert-Maester22EntitlementReads -TestsPath $testsPath -MaesterModuleBase $maesterModule.ModuleBase -InvocationErrors $assessmentInvocationErrors
}
if (@($maesterOutput | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count -gt 0) {
  throw 'assessment.invocationErrors'
}

# Maester can leave an HTML report even when its test run is incomplete.
$assessments = @($maesterOutput | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Tests'] })
if ($assessments.Count -ne 1) { throw 'assessment.resultMissingOrAmbiguous' }
$assessment = $assessments[0]
if ($assessment.EndOfJson -cne 'EndOfJson' -or [string]$assessment.CurrentVersion -cne '2.2.0') { throw 'assessment.resultInvalid' }
$tests = @($assessment.Tests)
if ($tests.Count -ne $assessment.TotalCount -or ($assessment.PassedCount + $assessment.FailedCount) -le 0) {
  throw 'assessment.countMismatch'
}
$classified = 0
foreach ($state in 'Passed','Failed','Error','Investigate','Skipped','NotRun') {
  $count = @($tests | Where-Object Result -CEQ $state).Count
  if ($assessment.($state + 'Count') -ne $count) { throw 'assessment.countMismatch' }
  $classified += $count
}
if ($classified -ne $tests.Count) { throw 'assessment.resultInvalid' }
if ($assessment.ErrorCount -gt 0) { throw 'assessment.maesterErrors' }
foreach ($test in $tests) {
  if (-not $test.PSObject.Properties['ErrorRecord']) { throw 'assessment.errorRecordsMissing' }
  $records = @($test.ErrorRecord | Where-Object { $null -ne $_ })
  $allowed = switch ($test.Result) {
    'Failed' { @('PesterAssertionFailed') }
    'Skipped' { @('PesterTestSkipped') }
    'Investigate' { @('PesterAssertionFailed','PesterTestSkipped','PesterTestInconclusive') }
    default { @() }
  }
  if ($test.Result -ceq 'Failed' -and $records.Count -eq 0) { throw 'assessment.unclassifiedFailure' }
  if ($test.Result -ceq 'Failed') {
    # These locked checks write policy details after evaluating the setting.
    # A failed Pester assertion alone cannot establish that the read completed.
    $testId = $test.PSObject.Properties['Id']?.Value
    if ($testId -is [string] -and $testId -cmatch '\AMT\.(?:1024(?:\.[A-Za-z0-9_.-]+)?|1070|110[6-9]|1110)\z') {
      $detail = $test.PSObject.Properties['ResultDetail']?.Value
      if ($detail -isnot [Collections.IDictionary] -or $detail.TestResult -isnot [string] -or
          [string]::IsNullOrWhiteSpace($detail.TestResult) -or
          -not [string]::IsNullOrEmpty($detail.TestSkipped) -or
          -not [string]::IsNullOrEmpty($detail.SkippedReason)) {
        throw 'assessment.unverifiedPolicyFinding'
      }
    }
  }
  foreach ($record in $records) {
    if ($record.FullyQualifiedErrorId -cnotin $allowed) { throw 'assessment.unclassifiedFailure' }
  }
}

# Pester records discovery and container errors outside the rows returned by Maester.
$reader = $null
try {
  $settings = [Xml.XmlReaderSettings]::new()
  $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
  $settings.XmlResolver = $null
  $settings.MaxCharactersInDocument = 16777216
  $reader = [Xml.XmlReader]::Create($junitPath, $settings)
  $document = [Xml.XmlDocument]::new()
  $document.XmlResolver = $null
  $document.Load($reader)
  $root = $document.DocumentElement
  if ($null -eq $root -or $root.get_Name() -cne 'testsuites') { throw 'assessment.junitInvalid' }
  $junit = @{}
  foreach ($name in 'tests','errors','failures','disabled') {
    $number = 0
    $value = $root.GetAttribute($name)
    if ($value -cnotmatch '^(0|[1-9][0-9]*)\z' -or -not [int]::TryParse($value, [ref]$number)) {
      throw 'assessment.junitInvalid'
    }
    $junit[$name] = $number
  }
}
catch { throw 'assessment.junitInvalid' }
finally { if ($null -ne $reader) { $reader.Dispose() } }
if ($junit.errors -ne 0) { throw 'assessment.junitErrors' }

# Maester can reclassify a Pester failure or skip as Investigate.
$investigateFailures = $junit.failures - $assessment.FailedCount
$investigateDisabled = $junit.disabled - $assessment.SkippedCount - $assessment.NotRunCount
if ($junit.tests -ne $assessment.TotalCount -or $investigateFailures -lt 0 -or $investigateDisabled -lt 0 -or
    ($investigateFailures + $investigateDisabled) -gt $assessment.InvestigateCount -or
    ($junit.failures + $junit.disabled) -gt $junit.tests) {
  throw 'assessment.junitCountMismatch'
}
$generatedHtml = @(Get-ChildItem -LiteralPath $tempRoot -Recurse -Filter '*.html' -File)
if ([string]::IsNullOrWhiteSpace($assessment.OutputFiles.OutputHtmlFile) -or
    [IO.Path]::GetFullPath($assessment.OutputFiles.OutputHtmlFile) -cne [IO.Path]::GetFullPath($outputHtmlPath) -or
    $generatedHtml.Count -ne 1 -or $generatedHtml[0].FullName -cne $outputHtmlPath -or $generatedHtml[0].Length -le 0) {
  throw 'assessment.reportOutputInvalid'
}

if ($RequireNoMail) {
  # The ordinary health gate above has checked every row and raw Pester JUnit.
  # Qualification additionally proves that the two locked core cases executed.
  $core = [ordered]@{}
  $corePaths = [ordered]@{
    'MT.1068' = 'Maester/Entra/Test-MtTenantCreationRestricted.Tests.ps1'
    'MT.1069' = 'Maester/Entra/Test-MtSecurityGroupCreationRestricted.Tests.ps1'
  }
  $pathComparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  foreach ($id in $corePaths.Keys) {
    $matches = @($tests | Where-Object { $_.Id -is [string] -and [string]::Equals($_.Id, $id, [StringComparison]::Ordinal) })
    $expectedPath = [IO.Path]::GetFullPath((Join-Path $testsPath $corePaths[$id]))
    if ($matches.Count -ne 1 -or $matches[0].Result -cnotin @('Passed', 'Failed') -or
        $matches[0].ScriptBlockFile -isnot [string] -or [string]::IsNullOrWhiteSpace($matches[0].ScriptBlockFile) -or
        -not [string]::Equals([IO.Path]::GetFullPath($matches[0].ScriptBlockFile), $expectedPath, $pathComparison)) {
      throw 'assessment.coreNotExecuted'
    }
    $core[$id] = $matches[0].Result
  }
  $counts = [ordered]@{ TotalCount = $tests.Count }
  foreach ($state in 'Passed','Failed','Error','Investigate','Skipped','NotRun') {
    $counts[$state + 'Count'] = @($tests | Where-Object Result -CEQ $state).Count
  }
  $assessmentEvidence = [ordered]@{
    Outcome = 'Completed'; Counts = $counts; CoreCases = $core
    JunitErrors = $junit.errors; JunitTests = $junit.tests
    ReportSha256 = (Get-FileHash -LiteralPath $outputHtmlPath -Algorithm SHA256).Hash.ToLowerInvariant()
    JunitSha256 = (Get-FileHash -LiteralPath $junitPath -Algorithm SHA256).Hash.ToLowerInvariant()
  }
  $publication = [ordered]@{ Archive = 'Disabled'; Latest = 'Disabled'; WebApp = 'Disabled'; Mail = 'Disabled' }
}

if ($null -ne $freshMailPlan) {
  Invoke-MaesterFreshMail -Plan $freshMailPlan -Recipient $MailRecipient -Assessment $assessment
  return
}

if (-not [string]::IsNullOrWhiteSpace($MailRecipient)) {
  # Keep Maester's sender and envelope, but submit only after assessment validation.
  try {
    $mailOutput = @(Send-MtMail -MaesterResults $assessment -Recipient $MailRecipient -UserId $MailRecipient -ErrorAction Stop 2>&1)
  }
  catch {
    throw 'assessment.mailDispatchFailed'
  }
  if ($mailOutput.Where({ $_ -is [Management.Automation.ErrorRecord] }, 'First').Count) {
    throw 'assessment.mailDispatchFailed'
  }
}

Write-Output 'Invoke-Maester execution completed.'
Write-Output "Using generated HTML report: $outputHtmlPath"
Write-Output "Maester run completed. Report generated successfully."

# ──────────────────────────────────────────────
# Upload results to storage
# ──────────────────────────────────────────────

if (-not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
  $storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
  $timestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'

  $datedArchiveBlob = "maester-report-$timestamp.html.gz"
  $compressedArchivePath = Join-Path -Path $tempRoot -ChildPath $datedArchiveBlob
  try {
    Compress-GzipFile -InputPath $outputHtmlPath -OutputPath $compressedArchivePath
    Set-BlobContent -AccountName $StorageAccountName -Container $ExportContainer -BlobName $datedArchiveBlob -SourcePath $compressedArchivePath -StorageToken $storageToken -ContentType 'application/gzip' -AccessTier 'Cool' -ContentEncoding 'gzip'
    Write-Output "Uploaded archived report (gzip): $datedArchiveBlob"
    if ($RequireNoMail) { $publication.Archive = 'Published' }
  }
  catch {
    Write-Warning "Archive upload failed: $($_.Exception.Message)"
    if ($RequireNoMail) { $publication.Archive = 'Failed' }
  }

  try {
    Set-BlobContent -AccountName $StorageAccountName -Container $DashboardContainer -BlobName 'latest.html' -SourcePath $outputHtmlPath -StorageToken $storageToken -ContentType 'text/html' -AccessTier 'Cool'
    Write-Output "Uploaded latest report pointer: latest.html"
    if ($RequireNoMail) { $publication.Latest = 'Published' }
  }
  catch {
    throw "Latest report upload failed: $($_.Exception.Message)"
  }
}

# ──────────────────────────────────────────────
# Publish to web app (optional)
# ──────────────────────────────────────────────

if (-not [string]::IsNullOrWhiteSpace($WebAppName) -and -not [string]::IsNullOrWhiteSpace($WebAppResourceGroupName)) {
  Publish-WebAppContent -AppName $WebAppName -AppResourceGroupName $WebAppResourceGroupName -SourcePath $outputHtmlPath
  if ($RequireNoMail) { $publication.WebApp = 'Published' }
}
elseif (-not [string]::IsNullOrWhiteSpace($WebAppName)) {
  if ($RequireNoMail) { $publication.WebApp = 'IncompleteConfiguration' }
  Write-Warning "WebAppName is set to '$WebAppName' but WebAppResourceGroupName is missing. Skipping Web App content publish."
}

Write-Output "Runbook finished at $(Get-Date -Format 'u')"

if ($RequireNoMail) {
  # Azure's job-scoped output and content APIs bind this caller correlation.
  $receipt = [ordered]@{
    SchemaVersion = 1; Kind = 'MaesterAutomationAssessment'; RequestedJobId = $ValidationJobId
    StartedAt = $assessmentStartedAt.ToString('o'); CompletedAt = [datetimeoffset]::UtcNow.ToString('o')
    Runtime = [ordered]@{
      PowerShell = $PSVersionTable.PSVersion.ToString(); DotNet = [Environment]::Version.ToString()
      Edition = $PSVersionTable.PSEdition; Modules = $assessmentModules
    }
    Assessment = $assessmentEvidence; Publication = $publication
  }
  Write-Output ('MAESTER_ASSESSMENT_RECEIPT_V1:' + ($receipt | ConvertTo-Json -Depth 8 -Compress))
}
}
finally {
  if ($approvedCustomRequested) {
    $env:PSModulePath = $previousModulePath
    try {
      if ($approvedPrivateOutput) { [IO.Directory]::Delete($approvedPrivateOutput, $true) }
    }
    finally {
      if ($approvedPackageModule) { Remove-Module -ModuleInfo $approvedPackageModule -Force }
    }
  }
}

}
finally {
  try {
    if ($runtimePathCaptured) {
      $restorePath = if ($null -eq $runtimeModulePath) { [Management.Automation.Language.NullString]::Value } else { $runtimeModulePath }
      [Environment]::SetEnvironmentVariable('PSModulePath', $restorePath, 'Process')
    }
  }
  finally {
    if ($runtimeGateHeld) { $runtimeGate.ReleaseMutex() }
    $runtimeGate.Dispose()
  }
}
