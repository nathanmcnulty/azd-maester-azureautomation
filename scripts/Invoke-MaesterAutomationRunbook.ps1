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
  [string]$ValidationJobId,

  [Parameter(Mandatory = $false)]
  [bool]$RuntimeValidationOnly = $false,

  [Parameter(Mandatory = $false)]
  [string[]]$TestId,

  [Parameter(Mandatory = $false)]
  [string[]]$Tag
)

$ErrorActionPreference = 'Stop'
$ConfirmPreference = 'None'

# Azure Automation hosts may not enforce #Requires; validate the host explicitly.
# Accept stable PowerShell 7.6+ Core on .NET 10+ or the exact observed Automation
# preview host (7.6.0-preview.5 on .NET 10), rejecting all other prereleases.
$isStableRuntime = [string]::IsNullOrEmpty($PSVersionTable.PSVersion.PreReleaseLabel) -and
  $PSVersionTable.PSVersion -ge [version]'7.6'
$isObservedServiceRuntime = $PSVersionTable.PSVersion.ToString() -ceq '7.6.0-preview.5' -and
  [Environment]::Version.Major -eq 10
if ((-not $isStableRuntime -and -not $isObservedServiceRuntime) -or
    $PSVersionTable.PSEdition -ne 'Core' -or
    [Environment]::Version.Major -lt 10) {
  throw ('The maintained runbook requires PowerShell 7.6+ Core on .NET 10+ (stable releases, or exactly 7.6.0-preview.5 on .NET 10). Observed PowerShell={0}; PSEdition={1}; EnvironmentVersion={2}; EnvironmentVersionMajor={3}.' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition, [Environment]::Version, [Environment]::Version.Major)
}

if (-not [string]::IsNullOrWhiteSpace($ValidationJobId)) {
  $parsedJobId = [guid]::Empty
  if (-not [guid]::TryParse($ValidationJobId, [ref]$parsedJobId) -or $parsedJobId -eq [guid]::Empty) {
    throw 'ValidationJobId must be a non-empty GUID.'
  }
  $ValidationJobId = $parsedJobId.ToString()
}

# Azure Automation currently accepts a package contentLink with an incorrect
# contentHash. Verify the bytes again in the runbook before importing modules.
$runtimePackages = @{
  'Az.Accounts' = @{ Version = '5.5.3'; Sha256 = '5A8BE006E80A7CA66134DF1F28E0EAD93EF4BC437685B647B6720583CB58E615' }
  'Maester' = @{ Version = '3.0.0'; Sha256 = '56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10' }
  'NuGet' = @{ Version = '1.3.3'; Sha256 = 'FCF1A37925C235159AB1C23249F016E65456EA3A36D0EA42DB85F4F15BF7C033' }
  'PackageManagement' = @{ Version = '1.4.8.1'; Sha256 = '7E1F8A75B6BC8A83D8ABFF79F6690FC1DFBD534FD3E5733D97E19BCB5954C13E' }
  'PowerShellGet' = @{ Version = '2.2.5'; Sha256 = '6B8CEBF2A464EAEB31B0A6D627355C30D9D1899DBA0CE3BDD0D4E7AFCA148673' }
  'Microsoft.Graph.Authentication' = @{ Version = '2.41.0'; Sha256 = '42E8B7A8BBA6AFD1910510D8108C1871EE5D12C5A4818CC4C36CA406369A7AFD' }
  'ExchangeOnlineManagement' = @{ Version = '3.10.1'; Sha256 = '545FB0FDF65B96ABED37F4F5B5D7DB661276DDC7DE48A742BB6E7199AB9414A3' }
  'MicrosoftTeams' = @{ Version = '8.0.0'; Sha256 = '6AA426D37913DEE78628AD36DFC26E40161702018479F110F396712E896F2882' }
}

function Import-LockedRuntimeModule {
  param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][hashtable]$PackageLock,
    [Parameter(Mandatory)][string]$DestinationRoot,
    [string]$PackageDirectory
  )

  if (-not $PackageLock.ContainsKey($Name)) { throw "Runtime package '$Name' is not locked." }
  $version = [string]$PackageLock[$Name].Version
  $expectedHash = [string]$PackageLock[$Name].Sha256
  if ($Name -notmatch '^[A-Za-z][A-Za-z0-9.-]*$' -or $version -notmatch '^\d+(\.\d+){1,3}$' -or
      $expectedHash -notmatch '^[A-Fa-f0-9]{64}$') { throw "Invalid runtime package lock for '$Name'." }

  $packagePath = if ($PackageDirectory) { Join-Path $PackageDirectory "$Name.$version.nupkg" }
    else { Join-Path $DestinationRoot "$Name.$version.nupkg" }
  if (-not $PackageDirectory) {
    Invoke-WebRequest -Uri "https://www.powershellgallery.com/api/v2/package/$Name/$version" -OutFile $packagePath -ErrorAction Stop
  }
  if (-not (Test-Path -LiteralPath $packagePath -PathType Leaf)) { throw "Locked runtime package '$Name/$version' is missing." }
  if ((Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash -ne $expectedHash) {
    throw "Locked runtime package '$Name/$version' failed SHA-256 verification."
  }

  $target = Join-Path (Join-Path $DestinationRoot $Name) $version
  New-Item -ItemType Directory -Path $target -Force | Out-Null
  try {
    [IO.Compression.ZipFile]::ExtractToDirectory($packagePath, $target)
    $manifest = Join-Path $target "$Name.psd1"
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw "Locked runtime package '$Name/$version' has no manifest." }
    $imported = Import-Module -Name $manifest -Force -PassThru -ErrorAction Stop |
      Where-Object { $_.Name -eq $Name -and $_.ModuleBase -eq $target -and $_.Version -eq [version]$version }
    if (-not $imported) { throw "Locked runtime package '$Name/$version' was not imported from its verified path." }
  }
  catch {
    Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    throw
  }
  if (-not $PackageDirectory) { Remove-Item -LiteralPath $packagePath -Force }
}

function Assert-MaesterNativeAssessmentResult {
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$RawOutput,
    [Parameter(Mandatory)][string]$OutputHtmlPath,
    [Parameter(Mandatory)][string]$OutputJsonPath,
    [Parameter(Mandatory)][string]$OutputJunitPath,
    [string[]]$RequestedTestIds = @(),
    [string[]]$EnabledWorkloads = @('Entra'),
    [hashtable]$WorkloadConnections = @{ Entra = $true }
  )

  $ordinal = [StringComparer]::Ordinal
  $objectType = [System.Management.Automation.PSCustomObject]
  $validStatuses = [Collections.Generic.HashSet[string]]::new(
    [string[]]@('Passed', 'Failed', 'Error', 'Skipped', 'NotRun', 'Investigate'),
    $ordinal
  )
  $executedStatuses = [Collections.Generic.HashSet[string]]::new(
    [string[]]@('Passed', 'Failed', 'Investigate'),
    $ordinal
  )
  $validFormats = [Collections.Generic.HashSet[string]]::new([string[]]@('Native', 'Pester'), $ordinal)

  function ConvertFrom-StrictMaesterReport {
    param($Report, [string]$Source)
    if ($null -eq $Report -or $Report.GetType() -ne $objectType) {
      throw "Maester $Source report root must be a PSCustomObject."
    }
    if ($Report.CatalogVersion -isnot [string] -or -not $ordinal.Equals($Report.CatalogVersion, '3.0.0') -or
        $Report.SchemaVersion -isnot [string] -or -not $ordinal.Equals($Report.SchemaVersion, '2.1')) {
      throw "Expected one Maester 3.0.0 $Source result with report schema 2.1."
    }
    $selProp = $Report.PSObject.Properties['Selection']
    if ($selProp -and $null -ne $selProp.Value) {
      if ($selProp.Value.GetType() -ne $objectType) {
        throw "Maester $Source Selection must be a PSCustomObject."
      }
      $dryRunProp = $selProp.Value.PSObject.Properties['DryRun']
      if ($dryRunProp -and ($dryRunProp.Value -isnot [bool] -or $dryRunProp.Value)) {
        throw "Maester $Source Selection.DryRun must be false."
      }
    }

    $tests = $Report.Tests
    if ($tests -isnot [array] -or $tests.Rank -ne 1 -or $tests.Length -eq 0) {
      throw "Maester $Source returned an empty or invalid test inventory."
    }

    $counts = [ordered]@{
      TotalCount       = [int]$tests.Length
      PassedCount      = 0
      FailedCount      = 0
      ErrorCount       = 0
      SkippedCount     = 0
      NotRunCount      = 0
      InvestigateCount = 0
    }
    $rowsById = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    for ($i = $tests.GetLowerBound(0); $i -le $tests.GetUpperBound(0); $i++) {
      $row = $tests.GetValue($i)
      if ($null -eq $row -or $row.GetType() -ne $objectType) {
        throw "Maester $Source returned an invalid test row."
      }
      if ($row.Id -isnot [string] -or [string]::IsNullOrWhiteSpace($row.Id) -or
          $row.Result -isnot [string] -or -not $validStatuses.Contains($row.Result) -or
          -not $row.PSObject.Properties['ReasonCode'] -or
          ($null -ne $row.ReasonCode -and $row.ReasonCode -isnot [string]) -or
          -not $rowsById.TryAdd($row.Id, $row)) {
        throw "Maester $Source returned an invalid or duplicate test row."
      }
      $fmtProp = $row.PSObject.Properties['Format']
      if ($fmtProp -and $null -ne $fmtProp.Value -and ($fmtProp.Value -isnot [string] -or -not $validFormats.Contains($fmtProp.Value))) {
        throw "Maester $Source returned an invalid test row Format."
      }
      $counts["$($row.Result)Count"] = [int]$counts["$($row.Result)Count"] + 1
    }

    foreach ($countName in $counts.Keys) {
      $prop = $Report.PSObject.Properties[$countName]
      $val = if ($null -ne $prop) { $prop.Value } else { $null }
      if (($val -isnot [int] -and $val -isnot [long]) -or $val -ne $counts[$countName]) {
        throw "Maester $Source $countName must be an integer matching the decoded rows (expected $($counts[$countName]))."
      }
    }

    [pscustomobject]@{
      Counts = $counts
      Rows   = $rowsById
    }
  }

  function Assert-StrictReportMatch {
    param($Expected, $Actual, [string]$Source)
    if ($Actual.Rows.Count -ne $Expected.Rows.Count) {
      throw "Maester $Source rows disagree with the returned result."
    }
    foreach ($row in $Actual.Rows.Values) {
      $ref = $null
      if (-not $Expected.Rows.TryGetValue($row.Id, [ref]$ref) -or
          -not $ordinal.Equals($row.Id, $ref.Id) -or
          -not $ordinal.Equals($row.Result, $ref.Result) -or
          (($null -eq $row.ReasonCode) -xor ($null -eq $ref.ReasonCode)) -or
          ($null -ne $row.ReasonCode -and -not $ordinal.Equals($row.ReasonCode, $ref.ReasonCode))) {
        throw "Maester $Source rows disagree with the returned result for '$($row.Id)'."
      }
    }
  }

  function Resolve-RowWorkload {
    param($Row)
    $block = if ($Row.PSObject.Properties['Block'] -and $Row.Block -is [string]) { $Row.Block } else { '' }
    $tags = if ($Row.PSObject.Properties['Tag'] -and $null -ne $Row.Tag) { @($Row.Tag | ForEach-Object { [string]$_ }) } else { @() }
    $joined = ($block + ' ' + ($tags -join ' ')).Trim()
    if ($joined -match '(?i)\b(Exchange|EXO|ExchangeOnline|Defender|Compliance|IPPS)\b') { return 'Exchange' }
    if ($joined -match '(?i)\b(Teams|MicrosoftTeams)\b') { return 'Teams' }
    if ($joined -match '(?i)\b(Azure|CIS\.Azure)\b') { return 'Azure' }
    return 'Entra'
  }

  $invocationErrors = @($RawOutput | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
  $results = @($RawOutput | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] })
  if ($invocationErrors.Count -gt 0) {
    throw "Maester emitted $($invocationErrors.Count) invocation errors."
  }
  if ($results.Count -ne 1) {
    throw 'Expected one Maester 3.0.0 result with report schema 2.1.'
  }

  foreach ($artifactPath in @($OutputHtmlPath, $OutputJsonPath, $OutputJunitPath)) {
    if (-not (Test-Path -LiteralPath $artifactPath -PathType Leaf)) {
      throw "Maester did not generate a nonempty artifact at '$artifactPath'."
    }
    $item = Get-Item -LiteralPath $artifactPath
    if ($item -isnot [IO.FileInfo] -or $item.LinkType -or $item.Length -le 0) {
      throw "Maester did not generate a nonempty artifact at '$artifactPath'."
    }
  }

  $result = $results[0]
  $parsedResult = ConvertFrom-StrictMaesterReport -Report $result -Source 'pass-through'

  $jsonObject = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $OutputJsonPath -Raw) -NoEnumerate -ErrorAction Stop
  $parsedJson = ConvertFrom-StrictMaesterReport -Report $jsonObject -Source 'JSON'
  Assert-StrictReportMatch -Expected $parsedResult -Actual $parsedJson -Source 'JSON'

  $pesterMissingRows = @($parsedResult.Rows.Values | Where-Object { $null -ne $_.ReasonCode -and $ordinal.Equals($_.ReasonCode, 'PesterNotAvailable') })
  if ($pesterMissingRows.Count -gt 0) {
    throw "Maester recorded $($pesterMissingRows.Count) PesterNotAvailable errors (Pester is not installed in the native 3.0.0 runtime)."
  }
  if ([int]$parsedResult.Counts.ErrorCount -gt 0) {
    throw "Maester recorded $($parsedResult.Counts.ErrorCount) test execution errors."
  }
  $completedTotal = [int]$parsedResult.Counts.PassedCount + [int]$parsedResult.Counts.FailedCount + [int]$parsedResult.Counts.InvestigateCount
  if ($completedTotal -eq 0) {
    throw 'Maester completed no assessment tests.'
  }
  if (Get-Module -Name Pester) {
    throw 'Pester loaded during native Maester 3.0.0 execution.'
  }

  # Bind the HTML artifact to the validated run: require a single embedded report-data element
  # whose Base64 UTF-8 JSON payload strictly matches the validated report rows and counts.
  $htmlText = Get-Content -LiteralPath $OutputHtmlPath -Raw -Encoding utf8
  $reportDataMatches = [regex]::Matches($htmlText, '<script\b[^>]*\bid\s*=\s*["'']report-data["''][^>]*>(?<data>[^<]+)</script>', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
  if ($reportDataMatches.Count -ne 1) {
    throw 'Maester HTML report is missing a unique embedded report-data payload.'
  }
  $encodedReportData = $reportDataMatches[0].Groups['data'].Value.Trim()
  try {
    $decodedHtmlJson = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encodedReportData))
    $htmlReportObject = ConvertFrom-Json -InputObject $decodedHtmlJson -NoEnumerate -ErrorAction Stop
  }
  catch {
    throw "Maester HTML report embedded report-data payload could not be decoded: $($_.Exception.Message)"
  }
  $parsedHtml = ConvertFrom-StrictMaesterReport -Report $htmlReportObject -Source 'HTML'
  Assert-StrictReportMatch -Expected $parsedResult -Actual $parsedHtml -Source 'HTML'

  # When running with the real pinned Maester 3.0.0 module, also verify exact template rendering
  # and JUnit XML writer agreement (Container #69 pattern).
  $maesterMod = Get-Module -Name Maester | Where-Object { $_.Version -eq [version]'3.0.0' } | Select-Object -First 1
  if ($maesterMod) {
    $templatePath = Join-Path $maesterMod.ModuleBase 'assets/ReportTemplate.html'
    if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf) -or
        (Get-FileHash -LiteralPath $templatePath -Algorithm SHA256).Hash -cne '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22') {
      throw 'Maester 3.0.0 ReportTemplate.html failed integrity verification.'
    }
    if (Get-Command -Name 'Maester\Get-MtHtmlReport' -ErrorAction SilentlyContinue) {
      $expectedHtml = Maester\Get-MtHtmlReport -MaesterResults $result -RedactUserIdentity None
      $expectedHtmlHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expectedHtml + [Environment]::NewLine)))
      $actualHtmlHash = (Get-FileHash -LiteralPath $OutputHtmlPath -Algorithm SHA256).Hash
      if ($actualHtmlHash -cne $expectedHtmlHash) {
        throw 'Maester HTML report bytes disagree with the validated run.'
      }
    }
  }

  # Safely parse and bind the JUnit XML artifact (prohibiting DTD/external entity resolution).
  $xmlSettings = [Xml.XmlReaderSettings]::new()
  $xmlSettings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
  $xmlSettings.XmlResolver = $null
  $junitDoc = [Xml.XmlDocument]::new()
  $junitDoc.XmlResolver = $null
  $xmlReader = [Xml.XmlReader]::Create($OutputJunitPath, $xmlSettings)
  try {
    $junitDoc.Load($xmlReader)
  }
  finally {
    $xmlReader.Dispose()
  }

  $testCases = @($junitDoc.SelectNodes('//testcase'))
  if ($testCases.Count -ne [int]$parsedResult.Counts.TotalCount) {
    throw "Maester JUnit XML testcase count ($($testCases.Count)) disagrees with validated TotalCount ($($parsedResult.Counts.TotalCount))."
  }
  $junitErrorNodes = @($junitDoc.SelectNodes('//testcase/error'))
  if ($junitErrorNodes.Count -gt 0) {
    throw "Maester JUnit XML recorded $($junitErrorNodes.Count) error elements."
  }
  foreach ($suiteNode in @($junitDoc.SelectNodes('//testsuite'))) {
    $errAttr = $suiteNode.GetAttribute('errors')
    if (-not [string]::IsNullOrWhiteSpace($errAttr)) {
      $errVal = 0
      if (-not [int]::TryParse($errAttr, [ref]$errVal) -or $errVal -ne 0) {
        throw "Maester JUnit XML testsuite errors attribute must be 0 (got '$errAttr')."
      }
    }
  }

  $junitFailures = 0
  $junitSkipped = 0
  $junitPassed = 0
  $junitCaseByKey = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $junitCaseList = [Collections.Generic.List[object]]::new()
  foreach ($tc in $testCases) {
    $tcName = [string]$tc.GetAttribute('name')
    $tcClass = [string]$tc.GetAttribute('classname')
    $hasFailure = @($tc.SelectNodes('failure')).Count -gt 0
    $hasSkipped = @($tc.SelectNodes('skipped')).Count -gt 0
    $tcOutcome = if ($hasFailure) { $junitFailures++; 'Failed' } elseif ($hasSkipped) { $junitSkipped++; 'Skipped' } else { $junitPassed++; 'Passed' }
    $junitCaseList.Add([pscustomobject]@{ Name = $tcName; ClassName = $tcClass; Outcome = $tcOutcome })
    if (-not [string]::IsNullOrEmpty($tcName)) {
      $junitCaseByKey["$tcClass|$tcName"] = $tcOutcome
    }
  }

  $c = $parsedResult.Counts
  if ($junitFailures -lt [int]$c.FailedCount -or $junitFailures -gt ([int]$c.FailedCount + [int]$c.InvestigateCount) -or
      $junitSkipped -lt ([int]$c.SkippedCount + [int]$c.NotRunCount) -or $junitSkipped -gt ([int]$c.SkippedCount + [int]$c.NotRunCount + [int]$c.InvestigateCount) -or
      $junitPassed -lt [int]$c.PassedCount -or $junitPassed -gt ([int]$c.PassedCount + [int]$c.InvestigateCount)) {
    throw 'Maester JUnit XML outcome counts disagree with the validated run.'
  }

  foreach ($row in $parsedResult.Rows.Values) {
    $rowBlock = if ($row.PSObject.Properties['Block'] -and $row.Block -is [string]) { $row.Block } else { '' }
    $rowName = if ($row.PSObject.Properties['Name'] -and $row.Name -is [string]) { $row.Name } else { '' }
    $matchedOutcome = $null
    if ($rowBlock -and $rowName -and $junitCaseByKey.ContainsKey("$rowBlock|$rowBlock.$rowName")) {
      $matchedOutcome = $junitCaseByKey["$rowBlock|$rowBlock.$rowName"]
    }
    elseif ($junitCaseByKey.ContainsKey("$rowBlock|$($row.Id)")) {
      $matchedOutcome = $junitCaseByKey["$rowBlock|$($row.Id)"]
    }
    else {
      $fallbackMatch = @($junitCaseList | Where-Object {
        $_.Name -ceq $row.Id -or $_.Name -like "*$($row.Id)*"
      }) | Select-Object -First 1
      if ($fallbackMatch) { $matchedOutcome = $fallbackMatch.Outcome }
    }
    if ($null -eq $matchedOutcome) {
      throw "Maester JUnit XML is missing a matching testcase for '$($row.Id)'."
    }
    $outcomeOk = switch ($row.Result) {
      'Passed'      { $matchedOutcome -ceq 'Passed' }
      'Failed'      { $matchedOutcome -ceq 'Failed' }
      'Skipped'     { $matchedOutcome -ceq 'Skipped' }
      'NotRun'      { $matchedOutcome -ceq 'Skipped' }
      'Investigate' { $matchedOutcome -cin @('Passed', 'Failed', 'Skipped') }
      default       { $false }
    }
    if (-not $outcomeOk) {
      throw "Maester JUnit XML outcome '$matchedOutcome' disagrees with validated result '$($row.Result)' for '$($row.Id)'."
    }
  }

  # Requested-ID and per-workload coverage + skip reason accounting.
  $skipReasons = [ordered]@{}
  $workloads = [ordered]@{}
  $trackedWorkloads = @(@('Entra') + @($EnabledWorkloads | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -Unique)
  foreach ($wl in $trackedWorkloads) {
    $isConn = if ($WorkloadConnections.ContainsKey($wl)) { [bool]$WorkloadConnections[$wl] } else { $wl -eq 'Entra' }
    $workloads[$wl] = [ordered]@{
      Enabled        = $true
      Connected      = $isConn
      CompletedCount = 0
      SkippedCount   = 0
      CompletedIds   = [Collections.Generic.List[string]]::new()
      SkipReasons    = [ordered]@{}
    }
  }

  foreach ($row in $parsedResult.Rows.Values) {
    $wl = Resolve-RowWorkload -Row $row
    if (-not $workloads.Contains($wl)) {
      $workloads[$wl] = [ordered]@{
        Enabled        = $false
        Connected      = $false
        CompletedCount = 0
        SkippedCount   = 0
        CompletedIds   = [Collections.Generic.List[string]]::new()
        SkipReasons    = [ordered]@{}
      }
    }
    if ($executedStatuses.Contains($row.Result)) {
      $workloads[$wl].CompletedCount = [int]$workloads[$wl].CompletedCount + 1
      $workloads[$wl].CompletedIds.Add([string]$row.Id)
    }
    elseif ($row.Result -ceq 'Skipped' -or $row.Result -ceq 'NotRun') {
      $workloads[$wl].SkippedCount = [int]$workloads[$wl].SkippedCount + 1
      $reasonKey = if ([string]::IsNullOrWhiteSpace([string]$row.ReasonCode)) { $row.Result } else { [string]$row.ReasonCode }
      if (-not $skipReasons.Contains($reasonKey)) { $skipReasons[$reasonKey] = 0 }
      $skipReasons[$reasonKey] = [int]$skipReasons[$reasonKey] + 1
      if (-not $workloads[$wl].SkipReasons.Contains($reasonKey)) { $workloads[$wl].SkipReasons[$reasonKey] = 0 }
      $workloads[$wl].SkipReasons[$reasonKey] = [int]$workloads[$wl].SkipReasons[$reasonKey] + 1
    }
  }

  $requestedList = @($RequestedTestIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  if ($requestedList.Count -gt 0) {
    foreach ($reqId in $requestedList) {
      $reqRow = $null
      if (-not $parsedResult.Rows.TryGetValue($reqId, [ref]$reqRow) -or -not $executedStatuses.Contains($reqRow.Result)) {
        throw "Maester did not complete requested test '$reqId'."
      }
    }
  }
  else {
    foreach ($wl in $trackedWorkloads) {
      if (-not $workloads[$wl].Connected) {
        throw "Enabled workload '$wl' did not establish a connection."
      }
      if ([int]$workloads[$wl].CompletedCount -le 0) {
        throw "Enabled workload '$wl' completed zero assessment rows."
      }
    }
  }

  $serializedWorkloads = [ordered]@{}
  foreach ($wl in $workloads.Keys) {
    if ($workloads[$wl].Enabled -or $workloads[$wl].CompletedCount -gt 0 -or $workloads[$wl].SkippedCount -gt 0) {
      $idsSorted = @($workloads[$wl].CompletedIds | Sort-Object -Unique | Select-Object -First 20)
      $serializedWorkloads[$wl] = [ordered]@{
        Enabled        = [bool]$workloads[$wl].Enabled
        Connected      = [bool]$workloads[$wl].Connected
        CompletedCount = [int]$workloads[$wl].CompletedCount
        SkippedCount   = [int]$workloads[$wl].SkippedCount
        CompletedIds   = $idsSorted
        SkipReasons    = $workloads[$wl].SkipReasons
      }
    }
  }

  $reportSha256 = (Get-FileHash -LiteralPath $OutputHtmlPath -Algorithm SHA256).Hash.ToLowerInvariant()
  $junitSha256 = (Get-FileHash -LiteralPath $OutputJunitPath -Algorithm SHA256).Hash.ToLowerInvariant()

  [pscustomobject]@{
    CatalogVersion      = [string]$result.CatalogVersion
    ReportSchemaVersion = [string]$result.SchemaVersion
    Counts              = $parsedResult.Counts
    Workloads           = $serializedWorkloads
    SkipReasons         = $skipReasons
    ReportSha256        = $reportSha256
    JunitSha256         = $junitSha256
  }
}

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
  param([Parameter(Mandatory = $true)][string]$ResourceUrl)

  $tokenResponse = Get-AzAccessToken -ResourceUrl $ResourceUrl -AsSecureString
  $ssPtr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($tokenResponse.Token)
  try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ssPtr) }
  finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ssPtr) }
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
    [string]$ContentEncoding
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

$startedAt = [datetimeoffset]::UtcNow.ToString('o')
$verifiedModuleRoot = Join-Path ([IO.Path]::GetTempPath()) "maester-verified-$([guid]::NewGuid().ToString('N'))"
$tempRoot = $null
New-Item -ItemType Directory -Path $verifiedModuleRoot -Force | Out-Null
$previousModulePath = $env:PSModulePath
$env:PSModulePath = "$verifiedModuleRoot$([IO.Path]::PathSeparator)$env:PSModulePath"

try {
  $coreModules = @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester')
  $importedPackageVersions = [ordered]@{}
  $importedModuleRecords = [Collections.Generic.List[object]]::new()

  if (-not $RuntimeValidationOnly) {
    Write-Output "Starting Maester 3.0.0 automation runbook at $(Get-Date -Format 'u')"
  }

  foreach ($name in $coreModules) {
    Import-LockedRuntimeModule -Name $name -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot
    $mod = Get-Module -Name $name |
      Where-Object { $_.Version -eq [version]$runtimePackages[$name].Version -and $_.ModuleBase.StartsWith($verifiedModuleRoot, [StringComparison]::OrdinalIgnoreCase) } |
      Select-Object -First 1
    if (-not $mod) {
      throw "Verified runtime module '$name/$($runtimePackages[$name].Version)' was not active after import."
    }
    $importedPackageVersions[$name] = $mod.Version.ToString()
    $importedModuleRecords.Add([ordered]@{
      Name       = $mod.Name
      Version    = $mod.Version.ToString()
      Path       = $mod.Path
      ModuleBase = $mod.ModuleBase
    })
  }

  if (Get-Module -Name Pester) {
    throw 'Pester must not be loaded during native Maester 3.0.0 execution.'
  }

  if ($RuntimeValidationOnly) {
    $runtimeReceipt = [ordered]@{
      Kind              = 'Maester.RuntimeValidation'
      SchemaVersion     = 1
      PowerShellVersion = $PSVersionTable.PSVersion.ToString()
      DotNetVersion     = [Environment]::Version.ToString()
      Edition           = [string]$PSVersionTable.PSEdition
      PesterLoaded      = [bool](Get-Module -Name Pester)
      Modules           = $importedModuleRecords.ToArray()
    }
    Write-Output ($runtimeReceipt | ConvertTo-Json -Depth 10 -Compress)
    return
  }

  Connect-AzAccount -Identity | Out-Null
  Connect-MgGraph -Identity -NoWelcome | Out-Null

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
  $exoConnected = $false
  $teamsConnected = $false
  if ($includeExchange) {
    Write-Output 'IncludeExchange enabled. Attempting Exchange Online connection using managed identity.'
    Import-LockedRuntimeModule -Name 'ExchangeOnlineManagement' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot
    try {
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
        $importedPackageVersions['ExchangeOnlineManagement'] = $runtimePackages['ExchangeOnlineManagement'].Version
        Write-Output 'Exchange Online connection established.'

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
    Import-LockedRuntimeModule -Name 'MicrosoftTeams' -PackageLock $runtimePackages -DestinationRoot $verifiedModuleRoot
    Write-Output 'IncludeTeams enabled. Attempting Microsoft Teams connection using managed identity.'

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
        $teamsConnected = $true
        $importedPackageVersions['MicrosoftTeams'] = $runtimePackages['MicrosoftTeams'].Version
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

  $tempRoot = Join-Path -Path ([IO.Path]::GetTempPath()) -ChildPath ("maester-{0}-{1}" -f (Get-Date -Format 'yyyyMMddHHmmss'), [guid]::NewGuid().ToString('N'))
  New-Item -Path $tempRoot -ItemType Directory -Force | Out-Null

  $maesterModule = Get-Module -Name Maester |
    Where-Object { $_.Version -eq [version]'3.0.0' -and $_.Path.StartsWith($verifiedModuleRoot, [StringComparison]::OrdinalIgnoreCase) } |
    Select-Object -First 1
  if (-not $maesterModule) {
    throw 'Maester module version 3.0.0 was not found after import.'
  }

  $outputHtmlPath = Join-Path -Path $tempRoot -ChildPath 'maester-report.html'
  $outputJsonPath = Join-Path -Path $tempRoot -ChildPath 'maester-report.json'
  $outputJunitPath = Join-Path -Path $tempRoot -ChildPath 'maester-report.xml'

  Write-Output 'Running native Invoke-Maester 3.0.0'

  $maesterInvokeParameters = @{
    NonInteractive    = $true
    PassThru          = $true
    OutputMode        = 'Plain'
    DisableTelemetry  = $true
    SkipVersionCheck  = $true
    OutputHtmlFile    = $outputHtmlPath
    OutputJsonFile    = $outputJsonPath
    Config            = @{ Output = @{ TestResult = @{ Path = $outputJunitPath; Format = 'JUnitXml' } } }
  }

  if ($TestId -and $TestId.Count -gt 0) {
    $maesterInvokeParameters['TestId'] = $TestId
  }
  if ($Tag -and $Tag.Count -gt 0) {
    $maesterInvokeParameters['Tag'] = $Tag
  }
  if (-not [string]::IsNullOrWhiteSpace($MailRecipient)) {
    Write-Warning 'Invocation-time MailRecipient is disabled for Maester 3.0.0 pending a separately qualified post-gate mail action. No email will be sent.'
  }

  try {
    $rawMaesterOutput = @(Invoke-Maester @maesterInvokeParameters -ErrorAction Continue 2>&1)
  }
  catch {
    throw "Invoke-Maester failed: $($_.Exception.Message)"
  }
  Write-Output 'Invoke-Maester execution completed.'

  $enabledWorkloads = [Collections.Generic.List[string]]::new()
  $enabledWorkloads.Add('Entra')
  if ($includeExchange) { $enabledWorkloads.Add('Exchange') }
  if ($includeTeams) { $enabledWorkloads.Add('Teams') }
  if ($includeAzure) { $enabledWorkloads.Add('Azure') }
  $workloadConnections = @{
    Entra    = $true
    Exchange = [bool]$exoConnected
    Teams    = [bool]$teamsConnected
    Azure    = [bool]$includeAzure
  }

  $validatedAssessment = Assert-MaesterNativeAssessmentResult `
    -RawOutput $rawMaesterOutput `
    -OutputHtmlPath $outputHtmlPath `
    -OutputJsonPath $outputJsonPath `
    -OutputJunitPath $outputJunitPath `
    -RequestedTestIds @($TestId) `
    -EnabledWorkloads $enabledWorkloads.ToArray() `
    -WorkloadConnections $workloadConnections

  Write-Output "Maester run completed. Validated exact HTML report: $outputHtmlPath (SHA-256: $($validatedAssessment.ReportSha256))"

  # ──────────────────────────────────────────────
  # Upload results to storage
  # ──────────────────────────────────────────────

  $archivePublication = 'Disabled'
  $archiveBlobName = ''
  $latestPublication = 'Disabled'
  $webAppPublication = 'Disabled'

  if (-not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
    $storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
    $timestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'

    $datedArchiveBlob = "maester-report-$timestamp.html.gz"
    $compressedArchivePath = Join-Path -Path $tempRoot -ChildPath $datedArchiveBlob
    try {
      Compress-GzipFile -InputPath $outputHtmlPath -OutputPath $compressedArchivePath
      Set-BlobContent -AccountName $StorageAccountName -Container $ExportContainer -BlobName $datedArchiveBlob -SourcePath $compressedArchivePath -StorageToken $storageToken -ContentType 'application/gzip' -AccessTier 'Cool' -ContentEncoding 'gzip'
      $archivePublication = 'Published'
      $archiveBlobName = $datedArchiveBlob
      Write-Output "Uploaded archived report (gzip): $datedArchiveBlob"
    }
    catch {
      $archivePublication = 'Warning'
      Write-Warning "Archive upload failed: $($_.Exception.Message)"
    }

    try {
      Set-BlobContent -AccountName $StorageAccountName -Container $DashboardContainer -BlobName 'latest.html' -SourcePath $outputHtmlPath -StorageToken $storageToken -ContentType 'text/html' -AccessTier 'Cool'
      $latestPublication = 'Published'
      Write-Output "Uploaded latest report pointer: latest.html"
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
    $webAppPublication = 'Published'
  }
  elseif (-not [string]::IsNullOrWhiteSpace($WebAppName)) {
    Write-Warning "WebAppName is set to '$WebAppName' but WebAppResourceGroupName is missing. Skipping Web App content publish."
  }

  $assessmentReceipt = [ordered]@{
    SchemaVersion  = 2
    Kind           = 'Maester.AssessmentReceipt'
    RequestedJobId = if ($ValidationJobId) { $ValidationJobId } else { 'untracked' }
    StartedAt      = $startedAt
    CompletedAt    = [datetimeoffset]::UtcNow.ToString('o')
    Runtime        = [ordered]@{
      PowerShell   = $PSVersionTable.PSVersion.ToString()
      DotNet       = [Environment]::Version.ToString()
      Edition      = [string]$PSVersionTable.PSEdition
      PesterLoaded = $false
      Packages     = $importedPackageVersions
    }
    Assessment     = [ordered]@{
      Outcome             = 'Completed'
      CatalogVersion      = $validatedAssessment.CatalogVersion
      ReportSchemaVersion = $validatedAssessment.ReportSchemaVersion
      Counts              = $validatedAssessment.Counts
      Workloads           = $validatedAssessment.Workloads
      SkipReasons         = $validatedAssessment.SkipReasons
      ReportSha256        = $validatedAssessment.ReportSha256
      JunitSha256         = $validatedAssessment.JunitSha256
    }
    Publication    = [ordered]@{
      Archive         = $archivePublication
      ArchiveBlobName = $archiveBlobName
      Latest          = $latestPublication
      WebApp          = $webAppPublication
      Mail            = 'Disabled'
    }
  }
  Write-Output ("MAESTER_ASSESSMENT_RECEIPT_V1:" + ($assessmentReceipt | ConvertTo-Json -Depth 10 -Compress))
  Write-Output "Runbook finished at $(Get-Date -Format 'u')"
}
finally {
  $env:PSModulePath = $previousModulePath
  if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
  if ($verifiedModuleRoot -and (Test-Path -LiteralPath $verifiedModuleRoot)) {
    Remove-Item -LiteralPath $verifiedModuleRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}
