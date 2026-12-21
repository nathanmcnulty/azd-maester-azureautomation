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
  [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
  [string[]]$TestId,

  [Parameter(Mandatory = $false)]
  [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
  [string[]]$Tag,

  [ValidateSet('Default', 'Full')]
  [string]$AssessmentSelection = 'Default'
)

$ErrorActionPreference = 'Stop'
$ConfirmPreference = 'None'

# Automation hosts may not enforce #Requires.
if ($PSVersionTable.PSVersion -lt [version]'7.6' -or $PSVersionTable.PSVersion.PreReleaseLabel -or
    $PSVersionTable.PSEdition -ne 'Core' -or [Environment]::Version.Major -lt 10) {
  throw ('The maintained runbook requires stable PowerShell 7.6+ Core on .NET 10+. Observed PowerShell={0}; PSEdition={1}; EnvironmentVersion={2}.' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition, [Environment]::Version)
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
  'Pester' = @{ Version = '6.2.0'; Sha256 = 'E6AC7418D4F12500269AACA58AE56CF1CAAFBBF1AFA2CEC334E289D1CF50A239' }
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

function Get-MaesterMinimalEntraContract {
  # Keep literal for independent extraction from the reviewed published source.
  $minimalEntraContract = @{
    TestIds = @(
      'CIS.M365.5.1.2.2', 'CIS.M365.5.1.2.3',
      'MT.1001', 'MT.1006', 'MT.1007', 'MT.1008', 'MT.1009', 'MT.1010',
      'MT.1011', 'MT.1014', 'MT.1015', 'MT.1016'
    )
    RequiredRoles = @(
      'Directory.Read.All', 'DirectoryRecommendations.Read.All', 'IdentityRiskEvent.Read.All',
      'Policy.Read.All', 'Policy.Read.ConditionalAccess', 'Reports.Read.All',
      'RoleManagement.Read.All', 'UserAuthenticationMethod.Read.All'
    )
  }
  $minimalEntraContract
}

function Get-MaesterDefaultEntraTestIds {
  param(
    [string]$AssessmentSelection,
    [string[]]$TestId,
    [string[]]$Tag,
    [switch]$IncludeOptionalWorkload,
    [string[]]$GraphRoles
  )

  if ($AssessmentSelection -eq 'Full' -or $TestId -or $Tag -or $IncludeOptionalWorkload) {
    return
  }

  $contract = Get-MaesterMinimalEntraContract
  $missing = @($contract.RequiredRoles | Where-Object { $_ -notin $GraphRoles })
  if ($missing.Count -gt 0) {
    throw "Default Entra assessment requires the reviewed Minimal Graph application roles. Missing roles: $($missing -join ', ')."
  }
  $contract.TestIds
}

function Read-MaesterAssessmentXml {
  param([Parameter(Mandatory)][string]$Path)
  $reader = $null
  $stream = $null
  try {
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 16777216
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($item -isnot [IO.FileInfo] -or $item.LinkType -or $item.Length -le 0) { throw 'Invalid XML file.' }
    $stream = [IO.File]::OpenRead($Path)
    $reader = [Xml.XmlReader]::Create($stream, $settings)
    $document = [Xml.XmlDocument]::new()
    $document.XmlResolver = $null
    $document.Load($reader)
    return $document.DocumentElement
  }
  catch { throw 'assessment.engineEvidenceInvalid' }
  finally {
    if ($null -ne $reader) { $reader.Dispose() }
    if ($null -ne $stream) { $stream.Dispose() }
  }
}

function Get-MaesterXmlCounts {
  param([Parameter(Mandatory)][Xml.XmlElement]$Root, [string[]]$Attributes)
  $counts = [ordered]@{}
  foreach ($name in $Attributes) {
    $number = 0
    if (-not $Root.HasAttribute($name) -or $Root.GetAttribute($name) -cnotmatch '^(0|[1-9][0-9]*)\z' -or
        -not [int]::TryParse($Root.GetAttribute($name), [ref]$number)) { throw 'assessment.engineEvidenceInvalid' }
    $counts[$name] = $number
  }
  return $counts
}

function Assert-MaesterPesterEngineEvidence {
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows)
  $root = Read-MaesterAssessmentXml -Path $Path
  if ($null -eq $root -or $root.get_Name() -cne 'test-run') { throw 'assessment.engineEvidenceInvalid' }

  # Pester 6.2 records failed discovery on a container and setup/teardown
  # errors on a suite. A regular assertion fails a test case instead.
  if ($root.SelectSingleNode('.//test-suite/failure | .//error')) { throw 'assessment.pesterEngineFailure' }
  $counts = Get-MaesterXmlCounts -Root $root -Attributes 'total','passed','failed','skipped','inconclusive'
  $expected = [ordered]@{ Passed = 0; Failed = 0; Skipped = 0; NotRun = 0; Investigate = 0 }
  foreach ($row in $Rows) {
    if ($row.PSObject.Properties['Format'] -and $row.Format -ceq 'Pester') { $expected[$row.Result]++ }
  }
  $executed = $expected.Passed + $expected.Failed + $expected.Skipped + $expected.Investigate
  if ($counts.total -eq 0 -or $counts.total -ne $executed -or $root.SelectNodes('.//test-case').Count -ne $counts.total -or
      $counts.passed -lt $expected.Passed -or $counts.failed -lt $expected.Failed -or
      ($counts.skipped + $counts.inconclusive) -lt $expected.Skipped -or
      ($counts.passed + $counts.failed + $counts.skipped + $counts.inconclusive) -ne $counts.total) {
    throw 'assessment.pesterEngineCountMismatch'
  }
}

function Assert-MaesterNativeSelectionEvidence {
  param(
    [Parameter(Mandatory)]$Report,
    [Parameter(Mandatory)]$Rows,
    [Parameter(Mandatory)]$Expected,
    [Parameter(Mandatory)]$Catalog,
    [switch]$HtmlProjection
  )

  if ($Report.RunMetadata.RunId -isnot [string] -or $Report.RunMetadata.RunId -cne $Expected.RunId -or
      $Report.TenantContext.TenantId -ine $Expected.TenantId -or $Report.TenantContext.Services.Graph -cne $true -or
      $Report.TenantContext.Services.Graph -isnot [bool] -or
      -not $Report.PSObject.Properties['PesterConfig'] -or $null -ne $Report.PesterConfig -or
      $Report.Selection.BuiltIn -cne 'All' -or $Report.Selection.DryRun -isnot [bool] -or $Report.Selection.DryRun -or
      $Report.Selection.UnknownIds -isnot [array] -or $Report.Selection.UnknownIds.Count -ne 0 -or
      $Report.Selection.Superseded -isnot [array] -or $Report.Selection.Superseded.Count -ne 0 -or
      $Report.Selection.IncludeTag -isnot [array] -or $Report.Selection.IncludeTag.Count -ne 0 -or
      $Report.Selection.ExcludeTag -isnot [array] -or ($Report.Selection.ExcludeTag -join ',') -cne 'Preview,LongRunning,AD') {
    throw 'assessment.nativeInvocationMismatch'
  }

  # The locked formatter emits literal ID arrays and non-code type placeholders.
  if ($Report.InvokeCommand -isnot [string] -or -not $Report.InvokeCommand.StartsWith('Invoke-Maester ', [StringComparison]::Ordinal)) {
    throw 'assessment.nativeSelectorMismatch'
  }
  $selectors = [regex]::Matches($Report.InvokeCommand, "(?<!\S)-TestId\s+@\((?<ids>'[A-Za-z0-9.-]+'(?:,\s*'[A-Za-z0-9.-]+')*)\)(?=\s|$)")
  $expectedPath = [regex]::Escape($Expected.InputPath)
  if ($selectors.Count -ne 1 -or
      [regex]::Matches($Report.InvokeCommand, '(?<!\S)-SkipPack(?=\s|$)').Count -ne 1 -or
      [regex]::Matches($Report.InvokeCommand, "(?<!\S)-Path\s+'$expectedPath'(?=\s|$)").Count -ne 1) {
    throw 'assessment.nativeSelectorMismatch'
  }
  $actualIds = @([regex]::Matches($selectors[0].Groups['ids'].Value, "'(?<id>[A-Za-z0-9.-]+)'") |
    ForEach-Object { $_.Groups['id'].Value })

  $expectedIds = [Collections.Generic.HashSet[string]]::new([string[]]$Expected.TestIds, [StringComparer]::Ordinal)
  if ($expectedIds.Count -eq 0 -or $expectedIds.Count -ne $Expected.TestIds.Count -or
      $actualIds.Count -ne $expectedIds.Count -or -not $expectedIds.SetEquals([string[]]$actualIds)) {
    throw 'assessment.nativeSelectorMismatch'
  }

  foreach ($id in $expectedIds) {
    $entry = $null
    if (-not $Catalog.TryGetValue($id, [ref]$entry) -or $entry.Format -cne 'Native' -or
        $entry.InstanceSource -or $entry.IdPattern -or $entry.ShimOf -or @($entry.Parameters).Count -ne 0 -or
        @($entry.Service).Count -ne 1 -or $entry.Service[0] -cne 'Graph' -or $entry.Block -cne 'Entra ID') {
      throw 'assessment.nativeInventoryUnsupported'
    }
    if (-not $Rows.ContainsKey($id)) { throw 'assessment.nativeInventoryMismatch' }
    $row = $Rows[$id]
    if ($row.Id -cne $id -or $row.Format -cne 'Native' -or $row.Source -cne $entry.Source -or
        $row.Suite -cne $entry.Suite -or $row.Block -cne $entry.Block -or $row.ScriptBlockFile -cne $entry.File -or
        -not $row.PSObject.Properties['ParentId'] -or $null -ne $row.ParentId -or
        -not $row.PSObject.Properties['InstanceId'] -or $null -ne $row.InstanceId -or
        $row.Result -cnotin @('Passed', 'Failed') -or $null -ne $row.ReasonCode -or
        ((-not $HtmlProjection -or $row.PSObject.Properties['ErrorRecord']) -and
          ($row.ErrorRecord -isnot [array] -or $row.ErrorRecord.Count -ne 0)) -or $row.Diagnostics -isnot [array] -or
        @($row.Diagnostics | Where-Object { $_ -isnot [string] -or $_.StartsWith('ERROR: ', [StringComparison]::Ordinal) }).Count -ne 0) {
      throw 'assessment.nativeExecutionIncomplete'
    }
  }
  foreach ($row in $Rows.Values) {
    if (-not $expectedIds.Contains($row.Id) -and ($row.Result -cne 'NotRun' -or $row.Format -ceq 'Pester')) {
      throw 'assessment.nativeInventoryMismatch'
    }
  }
}

function Assert-MaesterNativeAssessmentResult {
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$RawOutput,
    [Parameter(Mandatory)][string]$OutputHtmlPath,
    [Parameter(Mandatory)][string]$OutputJsonPath,
    [Parameter(Mandatory)][string]$OutputJunitPath,
    [string]$PesterEngineEvidencePath,
    [hashtable]$NativeSelectionEvidence,
    [string[]]$RequestedTestIds = @(),
    [string[]]$RequestedTags = @(),
    [string[]]$DefaultEntraTestIds = @(),
    [string[]]$EnabledWorkloads = @('Entra'),
    [hashtable]$WorkloadConnections = @{ Entra = $true },
    [ref]$VerifiedReportBytes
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

  $maesterMod = Get-Module -Name Maester | Where-Object { $_.Version -eq [version]'3.0.0' } | Select-Object -First 1
  $catalogById = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  if ($maesterMod) {
    $catalogPath = Join-Path $maesterMod.ModuleBase 'Maester.TestCatalog.json'
    if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf) -or
        (Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash -cne 'DC4546EECD832CA249893D7FF64211AA89FFCF7DB6FEF7194CB0300964AAED0A') {
      throw 'Maester 3.0.0 Maester.TestCatalog.json failed integrity verification.'
    }
    $catalogObj = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $catalogPath -Raw) -ErrorAction Stop
    foreach ($entry in @($catalogObj.tests)) {
      if ($entry -and $entry.PSObject.Properties['Id'] -and -not [string]::IsNullOrWhiteSpace([string]$entry.Id)) {
        $catalogById[[string]$entry.Id] = $entry
      }
    }
  }

  function Resolve-RowWorkload {
    param($Row)
    $rowId = if ($Row.PSObject.Properties['Id'] -and $Row.Id -is [string]) { $Row.Id } else { '' }
    $rowFormat = if ($Row.PSObject.Properties['Format'] -and $Row.Format -is [string]) { $Row.Format } else { '' }
    $rowSource = if ($Row.PSObject.Properties['Source'] -and $Row.Source -is [string]) { $Row.Source } else { '' }
    $rowSuite = if ($Row.PSObject.Properties['Suite'] -and $Row.Suite -is [string]) { $Row.Suite } else { '' }

    # When the pinned Maester 3.0.0 catalog is loaded, require an exact catalog entry AND
    # affirmative non-empty exact provenance match on Block, Format, Source, and Suite wherever
    # defined in the pinned catalog before granting credit to any required workload
    # (Entra, Exchange, Teams, Azure). Unknown IDs, null/missing Format, or spoofed Source/Suite
    # (e.g., Source='Custom' or Suite='Custom') always classify as 'Other'.
    if ($catalogById.Count -gt 0) {
      $catEntry = $null
      if ([string]::IsNullOrWhiteSpace($rowId) -or -not $catalogById.TryGetValue($rowId, [ref]$catEntry)) {
        return 'Other'
      }
      if ([string]::IsNullOrWhiteSpace($rowFormat)) {
        return 'Other'
      }
      foreach ($provField in @('Block', 'Format', 'Source', 'Suite')) {
        $catVal = if ($catEntry.PSObject.Properties[$provField] -and $catEntry.$provField -is [string]) { $catEntry.$provField } else { '' }
        if (-not [string]::IsNullOrEmpty($catVal)) {
          $rowVal = if ($Row.PSObject.Properties[$provField] -and $Row.$provField -is [string]) { $Row.$provField } else { '' }
          if ([string]::IsNullOrEmpty($rowVal) -or $rowVal -cne $catVal) {
            return 'Other'
          }
        }
      }

      $services = [Collections.Generic.List[string]]::new()
      if ($catEntry.PSObject.Properties['Service'] -and $null -ne $catEntry.Service) {
        foreach ($s in @($catEntry.Service)) {
          if (-not [string]::IsNullOrWhiteSpace([string]$s)) { $services.Add([string]$s) }
        }
      }
      if ($services.Count -gt 0) {
        if ($services -contains 'Teams') { return 'Teams' }
        if ($services -contains 'ExchangeOnline' -or $services -contains 'SecurityCompliance') { return 'Exchange' }
        if ($services -contains 'Azure') { return 'Azure' }
        if ($services -contains 'Graph') { return 'Entra' }
        return 'Other'
      }

      $product = if ($catEntry.PSObject.Properties['Product'] -and $catEntry.Product -is [string]) { $catEntry.Product } else { '' }
      if ($product -ieq 'teams') { return 'Teams' }
      if ($product -ieq 'exchange') { return 'Exchange' }
      if ($product -ieq 'azure') { return 'Azure' }
      if ($product -ieq 'entra') { return 'Entra' }
      return 'Other'
    }

    # Offline mock/unit-test fallback when Maester 3.0.0 module is not loaded:
    # require a recognized built-in ID prefix, non-empty Format, non-Custom Source/Suite,
    # and explicit Service metadata.
    if ($rowId -cnotmatch '^(MT|EIDSCA|CISA|CIS|ORCA|EXO)\.[A-Za-z0-9._-]+\z' -or
        [string]::IsNullOrWhiteSpace($rowFormat) -or
        ($rowSource -ieq 'Custom') -or ($rowSuite -ieq 'Custom')) {
      return 'Other'
    }
    $rowServices = [Collections.Generic.List[string]]::new()
    if ($Row.PSObject.Properties['Service'] -and $null -ne $Row.Service) {
      foreach ($s in @($Row.Service)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$s)) { $rowServices.Add([string]$s) }
      }
    }
    if ($rowServices.Count -gt 0) {
      if ($rowServices -contains 'Teams') { return 'Teams' }
      if ($rowServices -contains 'ExchangeOnline' -or $rowServices -contains 'SecurityCompliance') { return 'Exchange' }
      if ($rowServices -contains 'Azure') { return 'Azure' }
      if ($rowServices -contains 'Graph') { return 'Entra' }
      return 'Other'
    }
    return 'Other'
  }

  $invocationErrors = @($RawOutput | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
  $results = @($RawOutput | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] })
  if ($invocationErrors.Count -gt 0) {
    throw "Maester emitted $($invocationErrors.Count) invocation errors."
  }
  if ($results.Count -ne 1) {
    throw 'Expected one Maester 3.0.0 result with report schema 2.1.'
  }

  # Locked Maester suppresses the Pester writer when asked to export merged JUnit
  # inline. Export the combined rows after the call using its verified formatter.
  if ($PesterEngineEvidencePath -and $maesterMod) {
    & $maesterMod {
      param($Result, $Path)
      Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
    } $results[0] $OutputJunitPath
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
  if ($PesterEngineEvidencePath) {
    $htmlFiles = @(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($OutputHtmlPath)) -Recurse -Filter '*.html' -File)
    if ($result.OutputFiles.OutputHtmlFile -isnot [string] -or
        [IO.Path]::GetFullPath($result.OutputFiles.OutputHtmlFile) -cne $OutputHtmlPath -or
        $htmlFiles.Count -ne 1 -or $htmlFiles[0].FullName -cne $OutputHtmlPath) {
      throw 'assessment.reportOutputInvalid'
    }
  }
  $parsedResult = ConvertFrom-StrictMaesterReport -Report $result -Source 'pass-through'

  $jsonObject = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $OutputJsonPath -Raw) -NoEnumerate -ErrorAction Stop
  $parsedJson = ConvertFrom-StrictMaesterReport -Report $jsonObject -Source 'JSON'
  Assert-StrictReportMatch -Expected $parsedResult -Actual $parsedJson -Source 'JSON'

  if ($RequestedTags.Count -gt 0) {
    foreach ($report in @($result, $jsonObject)) {
      $nativeTags = @($report.Selection.IncludeTag)
      if (@(Compare-Object -ReferenceObject @($RequestedTags | Sort-Object -Unique) -DifferenceObject @($nativeTags | Sort-Object -Unique)).Count -ne 0) {
        throw 'Maester report tag selectors differ from the requested tags.'
      }
    }
  }

  $pesterMissingRows = @($parsedResult.Rows.Values | Where-Object { $null -ne $_.ReasonCode -and $ordinal.Equals($_.ReasonCode, 'PesterNotAvailable') })
  if ($pesterMissingRows.Count -gt 0) {
    throw "Maester recorded $($pesterMissingRows.Count) PesterNotAvailable errors."
  }
  if ([int]$parsedResult.Counts.ErrorCount -gt 0) {
    throw "Maester recorded $($parsedResult.Counts.ErrorCount) test execution errors."
  }
  foreach ($row in $parsedResult.Rows.Values) {
    if ($row.Format -ceq 'Pester') {
      if (-not $row.PSObject.Properties['ErrorRecord']) { throw 'assessment.errorRecordsMissing' }
      $records = @($row.ErrorRecord | Where-Object { $null -ne $_ })
      $allowed = switch ($row.Result) {
        'Failed' { @('PesterAssertionFailed') }
        'Skipped' { @('PesterTestSkipped', 'PesterTestInconclusive') }
        'Investigate' { @('PesterAssertionFailed', 'PesterTestSkipped', 'PesterTestInconclusive') }
        default { @() }
      }
      if ($row.Result -ceq 'Failed' -and $records.Count -eq 0) { throw 'assessment.unclassifiedFailure' }
      foreach ($record in $records) {
        if ($record.FullyQualifiedErrorId -cnotin $allowed) { throw 'assessment.unclassifiedFailure' }
      }
    }
  }
  $defaultSkippedIds = @()
  if ($DefaultEntraTestIds.Count -gt 0) {
    $defaultSet = [Collections.Generic.HashSet[string]]::new($DefaultEntraTestIds, [StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $defaultSet) {
      if (-not $parsedResult.Rows.ContainsKey($id) -or $parsedResult.Rows[$id].Result -ceq 'NotRun') {
        throw "Maester did not assess or explicitly skip selected default Entra test '$id'."
      }
      if ($parsedResult.Rows[$id].Result -ceq 'Skipped') {
        if ([string]::IsNullOrWhiteSpace($parsedResult.Rows[$id].ReasonCode)) {
          throw "Maester did not explain why it skipped selected default Entra test '$id'."
        }
        $defaultSkippedIds += $id
      }
      if ((Resolve-RowWorkload $parsedResult.Rows[$id]) -cne 'Entra') {
        throw 'The selected default test did not retain its Entra provenance.'
      }
    }
    foreach ($row in $parsedResult.Rows.Values) {
      if ($executedStatuses.Contains($row.Result) -and -not $defaultSet.Contains([string]$row.Id)) {
        throw 'Maester executed a test outside the selected default Entra set.'
      }
    }
  }
  $completedTotal = [int]$parsedResult.Counts.PassedCount + [int]$parsedResult.Counts.FailedCount + [int]$parsedResult.Counts.InvestigateCount
  if ($completedTotal -eq 0) {
    throw 'Maester completed no assessment tests.'
  }

  # Read the HTML artifact into a single immutable byte snapshot so validation, hashing,
  # archive compression, latest.html upload, and Web App publishing all use identical bytes.
  $htmlBytes = [IO.File]::ReadAllBytes($OutputHtmlPath)
  $reportSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($htmlBytes)).ToLowerInvariant()
  $htmlText = [Text.Encoding]::UTF8.GetString($htmlBytes)

  # Bind the HTML artifact to the validated run using the real Maester 3.0.0 contract:
  # a unique <script id="maester-report-data" data-encoding="gzip+base64"> payload whose
  # gunzipped UTF-8 JSON strictly matches the validated report rows and counts.
  $reportDataMatches = [regex]::Matches(
    $htmlText,
    '<script\b(?<attrs1>[^>]*)\bid\s*=\s*["'']maester-report-data["''](?<attrs2>[^>]*)>(?<data>[^<]+)</script>',
    [Text.RegularExpressions.RegexOptions]::IgnoreCase
  )
  if ($reportDataMatches.Count -ne 1) {
    throw 'Maester HTML report is missing a unique embedded maester-report-data payload.'
  }
  $scriptAttrs = $reportDataMatches[0].Groups['attrs1'].Value + ' ' + $reportDataMatches[0].Groups['attrs2'].Value
  if ($scriptAttrs -notmatch '(?i)\bdata-encoding\s*=\s*["'']gzip\+base64["'']') {
    throw 'Maester HTML report embedded maester-report-data payload must declare data-encoding="gzip+base64".'
  }
  $encodedReportData = $reportDataMatches[0].Groups['data'].Value.Trim()
  try {
    $compressedBytes = [Convert]::FromBase64String($encodedReportData)
    $msIn = [IO.MemoryStream]::new($compressedBytes, $false)
    try {
      $gzStream = [IO.Compression.GzipStream]::new($msIn, [IO.Compression.CompressionMode]::Decompress)
      try {
        $sr = [IO.StreamReader]::new($gzStream, [Text.Encoding]::UTF8)
        try {
          $decodedHtmlJson = $sr.ReadToEnd()
        }
        finally { $sr.Dispose() }
      }
      finally { $gzStream.Dispose() }
    }
    finally { $msIn.Dispose() }
    $htmlReportObject = ConvertFrom-Json -InputObject $decodedHtmlJson -NoEnumerate -ErrorAction Stop
  }
  catch {
    throw "Maester HTML report embedded maester-report-data payload could not be decoded: $($_.Exception.Message)"
  }
  $parsedHtml = ConvertFrom-StrictMaesterReport -Report $htmlReportObject -Source 'HTML'
  Assert-StrictReportMatch -Expected $parsedResult -Actual $parsedHtml -Source 'HTML'

  if ($NativeSelectionEvidence) {
    if (Test-Path -LiteralPath $PesterEngineEvidencePath) { throw 'assessment.unexpectedPesterEvidence' }
    Assert-MaesterNativeSelectionEvidence -Report $result -Rows $parsedResult.Rows -Expected $NativeSelectionEvidence -Catalog $catalogById
    Assert-MaesterNativeSelectionEvidence -Report $jsonObject -Rows $parsedJson.Rows -Expected $NativeSelectionEvidence -Catalog $catalogById
    Assert-MaesterNativeSelectionEvidence -Report $htmlReportObject -Rows $parsedHtml.Rows -Expected $NativeSelectionEvidence -Catalog $catalogById -HtmlProjection
  }

  # When running with the real pinned Maester 3.0.0 module, also verify exact template rendering
  # against the same immutable byte snapshot (Container #69 pattern).
  if ($maesterMod) {
    $templatePath = Join-Path $maesterMod.ModuleBase 'assets/ReportTemplate.html'
    if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf) -or
        (Get-FileHash -LiteralPath $templatePath -Algorithm SHA256).Hash -cne '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22') {
      throw 'Maester 3.0.0 ReportTemplate.html failed integrity verification.'
    }
    if (Get-Command -Name 'Maester\Get-MtHtmlReport' -ErrorAction SilentlyContinue) {
      $expectedHtml = Maester\Get-MtHtmlReport -MaesterResults $result -RedactUserIdentity None
      $expectedHtmlHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expectedHtml + [Environment]::NewLine))).ToLowerInvariant()
      if ($reportSha256 -cne $expectedHtmlHash) {
        throw 'Maester HTML report bytes disagree with the validated run.'
      }
    }
  }

  # Read the JUnit XML artifact once into bytes, verify exact agreement with the pinned
  # Maester 3.0.0 writer when loaded, and perform strict one-to-one testcase reconciliation.
  $junitBytes = [IO.File]::ReadAllBytes($OutputJunitPath)
  $junitSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($junitBytes)).ToLowerInvariant()

  if ($maesterMod) {
    $expectedJunitPath = Join-Path ([IO.Path]::GetDirectoryName($OutputJunitPath)) ([IO.Path]::GetRandomFileName())
    try {
      & $maesterMod {
        param($Result, $Path)
        Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
      } $result $expectedJunitPath
      $expectedJunitHash = (Get-FileHash -LiteralPath $expectedJunitPath -Algorithm SHA256).Hash.ToLowerInvariant()
      if ($junitSha256 -cne $expectedJunitHash) {
        throw 'Maester JUnit XML bytes disagree with the pinned Maester 3.0.0 writer.'
      }
    }
    finally {
      if (Test-Path -LiteralPath $expectedJunitPath) { Remove-Item -LiteralPath $expectedJunitPath -Force -ErrorAction SilentlyContinue }
    }
  }

  # Safely parse and bind the JUnit XML artifact from the exact hashed byte snapshot
  # (prohibiting DTD/external entity resolution).
  $xmlSettings = [Xml.XmlReaderSettings]::new()
  $xmlSettings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
  $xmlSettings.XmlResolver = $null
  $junitDoc = [Xml.XmlDocument]::new()
  $junitDoc.XmlResolver = $null
  $junitMs = [IO.MemoryStream]::new($junitBytes, $false)
  try {
    $xmlReader = [Xml.XmlReader]::Create($junitMs, $xmlSettings)
    try {
      $junitDoc.Load($xmlReader)
    }
    finally {
      $xmlReader.Dispose()
    }
  }
  finally {
    $junitMs.Dispose()
  }

  $expectedJunitRows = @($parsedResult.Rows.Values | Where-Object { $_.Result -cne 'NotRun' })
  $testCases = @($junitDoc.SelectNodes('//testcase'))
  if ($testCases.Count -ne $expectedJunitRows.Count) {
    throw "Maester JUnit XML testcase count ($($testCases.Count)) disagrees with validated non-NotRun count ($($expectedJunitRows.Count))."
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
  $junitCaseBuckets = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
  foreach ($tc in $testCases) {
    $tcName = [string]$tc.GetAttribute('name')
    $tcClass = [string]$tc.GetAttribute('classname')
    $hasFailure = @($tc.SelectNodes('failure')).Count -gt 0
    $hasSkipped = @($tc.SelectNodes('skipped')).Count -gt 0
    $tcOutcome = if ($hasFailure) { $junitFailures++; 'Failed' } elseif ($hasSkipped) { $junitSkipped++; 'Skipped' } else { $junitPassed++; 'Passed' }
    if ([string]::IsNullOrEmpty($tcName)) {
      throw 'Maester JUnit XML contains a testcase with an empty name.'
    }
    $bucketKey = "$tcClass|$tcName"
    $bucket = $null
    if (-not $junitCaseBuckets.TryGetValue($bucketKey, [ref]$bucket)) {
      $bucket = [Collections.Generic.List[string]]::new()
      $junitCaseBuckets[$bucketKey] = $bucket
    }
    $bucket.Add($tcOutcome)
  }

  $c = $parsedResult.Counts
  if ($junitFailures -lt [int]$c.FailedCount -or $junitFailures -gt ([int]$c.FailedCount + [int]$c.InvestigateCount) -or
      $junitSkipped -lt [int]$c.SkippedCount -or $junitSkipped -gt ([int]$c.SkippedCount + [int]$c.InvestigateCount) -or
      $junitPassed -lt [int]$c.PassedCount -or $junitPassed -gt ([int]$c.PassedCount + [int]$c.InvestigateCount)) {
    throw 'Maester JUnit XML outcome counts disagree with the validated run.'
  }

  function ConvertTo-XmlSafeKeyPart {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [regex]::Replace($Text, '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
  }

  # Bind each validated non-NotRun row to one distinct JUnit testcase (exact key, consumed once).
  foreach ($row in $expectedJunitRows) {
    $rowBlockRaw = if ($row.PSObject.Properties['Block'] -and $row.Block -is [string]) { $row.Block } else { '' }
    $rowNameRaw = if ($row.PSObject.Properties['Name'] -and $row.Name -is [string]) { $row.Name } else { '' }
    $rowBlock = ConvertTo-XmlSafeKeyPart $rowBlockRaw
    $rowName = ConvertTo-XmlSafeKeyPart $rowNameRaw
    $candidateKeys = [Collections.Generic.List[string]]::new()
    if ($rowBlock -and $rowName) {
      $candidateKeys.Add("$rowBlock|$rowBlock.$rowName")
    }
    $candidateKeys.Add("$rowBlock|$(ConvertTo-XmlSafeKeyPart $row.Id)")

    $allowedOutcomes = switch ($row.Result) {
      'Passed'      { @('Passed') }
      'Failed'      { @('Failed') }
      'Skipped'     { @('Skipped') }
      'Investigate' { @('Passed', 'Failed', 'Skipped') }
      default       { @() }
    }

    $matched = $false
    $mismatchedOutcome = $null
    foreach ($key in $candidateKeys) {
      $bucket = $null
      if ($junitCaseBuckets.TryGetValue($key, [ref]$bucket) -and $bucket.Count -gt 0) {
        $foundIndex = -1
        for ($idx = 0; $idx -lt $bucket.Count; $idx++) {
          if ($bucket[$idx] -cin $allowedOutcomes) {
            $foundIndex = $idx
            break
          }
        }
        if ($foundIndex -ge 0) {
          $bucket.RemoveAt($foundIndex)
          $matched = $true
          break
        }
        else {
          $mismatchedOutcome = $bucket[0]
        }
      }
    }
    if (-not $matched) {
      if ($null -ne $mismatchedOutcome) {
        throw "Maester JUnit XML outcome '$mismatchedOutcome' disagrees with validated result '$($row.Result)' for '$($row.Id)'."
      }
      throw "Maester JUnit XML is missing a distinct matching testcase for '$($row.Id)'."
    }
  }

  $remainingUnbound = 0
  foreach ($bucket in $junitCaseBuckets.Values) { $remainingUnbound += $bucket.Count }
  if ($remainingUnbound -ne 0) {
    throw "Maester JUnit XML contains $remainingUnbound unbound testcase entries."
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
  $requestedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($reqId in $requestedList) { $null = $requestedSet.Add($reqId) }
  if ($requestedList.Count -gt 0) {
    foreach ($row in $parsedResult.Rows.Values) {
      if ($executedStatuses.Contains($row.Result) -and -not $requestedSet.Contains([string]$row.Id)) {
        throw 'Maester executed a test outside the explicitly requested test IDs.'
      }
    }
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
      $allUniqueCompleted = @($workloads[$wl].CompletedIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
      $completedIdsList = [Collections.Generic.List[string]]::new()
      if ($allUniqueCompleted.Count -gt 0) {
        $selectedIds = if ($requestedSet.Count -gt 0) {
          $requestedCompleted = @($allUniqueCompleted | Where-Object { $requestedSet.Contains($_) })
          $sampleRemaining = @($allUniqueCompleted | Where-Object { -not $requestedSet.Contains($_) } | Select-Object -First 20)
          @($requestedCompleted + $sampleRemaining | Sort-Object -Unique)
        }
        else {
          @($allUniqueCompleted | Select-Object -First 20)
        }
        foreach ($cid in $selectedIds) { $completedIdsList.Add([string]$cid) }
      }
      $serializedWorkloads[$wl] = [ordered]@{
        Enabled        = [bool]$workloads[$wl].Enabled
        Connected      = [bool]$workloads[$wl].Connected
        CompletedCount = [int]$workloads[$wl].CompletedCount
        SkippedCount   = [int]$workloads[$wl].SkippedCount
        CompletedIds   = $completedIdsList
        SkipReasons    = $workloads[$wl].SkipReasons
      }
    }
  }

  if ($PesterEngineEvidencePath -and -not $NativeSelectionEvidence) {
    Assert-MaesterPesterEngineEvidence -Path $PesterEngineEvidencePath -Rows $parsedResult.Rows.Values
    foreach ($row in $parsedResult.Rows.Values) {
      if ($row.Format -ceq 'Native' -and $row.Result -cne 'NotRun' -and ($row.ParentId -or $row.InstanceId)) {
        throw 'assessment.nativeInventoryUnsupported'
      }
    }
  }

  if ($null -ne $VerifiedReportBytes) {
    $VerifiedReportBytes.Value = $htmlBytes
  }

  [pscustomobject]@{
    CatalogVersion      = [string]$result.CatalogVersion
    ReportSchemaVersion = [string]$result.SchemaVersion
    Counts              = $parsedResult.Counts
    DefaultSkippedIds   = @($defaultSkippedIds | Sort-Object)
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
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory = $true)][string]$AccountName,
    [Parameter(Mandatory = $true)][string]$Container,
    [Parameter(Mandatory = $true)][string]$BlobName,
    [Parameter(Mandatory = $true, ParameterSetName = 'Path')][string]$SourcePath,
    [Parameter(Mandatory = $true, ParameterSetName = 'Bytes')][byte[]]$SourceBytes,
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

  if ($PSCmdlet.ParameterSetName -eq 'Bytes') {
    Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -Body $SourceBytes -ContentType $ContentType | Out-Null
  }
  else {
    Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -InFile $SourcePath -ContentType $ContentType | Out-Null
  }
}

function Compress-GzipFile {
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Path')][string]$InputPath,
    [Parameter(Mandatory = $true, ParameterSetName = 'Bytes')][byte[]]$InputBytes,
    [Parameter(Mandatory = $true)][string]$OutputPath
  )

  $outputStream = [System.IO.File]::Create($OutputPath)
  try {
    $gzipStream = [System.IO.Compression.GzipStream]::new($outputStream, [System.IO.Compression.CompressionMode]::Compress)
    try {
      if ($PSCmdlet.ParameterSetName -eq 'Bytes') {
        $gzipStream.Write($InputBytes, 0, $InputBytes.Length)
      }
      else {
        $inputStream = [System.IO.File]::OpenRead($InputPath)
        try {
          $inputStream.CopyTo($gzipStream)
        }
        finally {
          $inputStream.Dispose()
        }
      }
    }
    finally {
      $gzipStream.Dispose()
    }
  }
  finally {
    $outputStream.Dispose()
  }
}

function Publish-WebAppContent {
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory = $true)][string]$AppName,
    [Parameter(Mandatory = $true)][string]$AppResourceGroupName,
    [Parameter(Mandatory = $true, ParameterSetName = 'Path')][string]$SourcePath,
    [Parameter(Mandatory = $true, ParameterSetName = 'Bytes')][byte[]]$SourceBytes
  )

  # Use ARM bearer token for Kudu VFS API (works with SCM basic auth disabled)
  $armToken = Get-PlainToken -ResourceUrl 'https://management.azure.com/'
  $kuduHeaders = @{
    'Authorization' = "Bearer $armToken"
    'If-Match'      = '*'
  }

  $kuduUri = "https://$AppName.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html"
  if ($PSCmdlet.ParameterSetName -eq 'Bytes') {
    Invoke-RestMethod -Method Put -Uri $kuduUri -Headers $kuduHeaders -Body $SourceBytes -ContentType 'text/html' -ErrorAction Stop | Out-Null
  }
  else {
    Invoke-RestMethod -Method Put -Uri $kuduUri -Headers $kuduHeaders -InFile $SourcePath -ContentType 'text/html' -ErrorAction Stop | Out-Null
  }

  Write-Output "Published latest report to Web App '$AppName' as index.html"
}

$startedAt = [datetimeoffset]::UtcNow.ToString('o')
$verifiedModuleRoot = Join-Path ([IO.Path]::GetTempPath()) "maester-verified-$([guid]::NewGuid().ToString('N'))"
$tempRoot = $null
New-Item -ItemType Directory -Path $verifiedModuleRoot -Force | Out-Null
$previousModulePath = $env:PSModulePath
$env:PSModulePath = "$verifiedModuleRoot$([IO.Path]::PathSeparator)$env:PSModulePath"

try {
  $coreModules = @('NuGet', 'PackageManagement', 'PowerShellGet', 'Az.Accounts', 'Microsoft.Graph.Authentication', 'Pester', 'Maester')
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
  $ctx = $null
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

  $tempRoot = [IO.Directory]::CreateTempSubdirectory('maester-').FullName

  $maesterModule = Get-Module -Name Maester |
    Where-Object { $_.Version -eq [version]'3.0.0' -and $_.Path.StartsWith($verifiedModuleRoot, [StringComparison]::OrdinalIgnoreCase) } |
    Select-Object -First 1
  if (-not $maesterModule) {
    throw 'Maester module version 3.0.0 was not found after import.'
  }

  $outputHtmlPath = Join-Path -Path $tempRoot -ChildPath 'maester-report.html'
  $outputJsonPath = Join-Path -Path $tempRoot -ChildPath 'maester-report.json'
  $outputJunitPath = Join-Path -Path $tempRoot -ChildPath 'maester-report.xml'
  $pesterEnginePath = Join-Path -Path $tempRoot -ChildPath 'pester-engine.xml'
  foreach ($path in @($outputHtmlPath, $outputJsonPath, $outputJunitPath, $pesterEnginePath)) {
    if (Test-Path -LiteralPath $path) { throw 'Maester invocation output path already exists.' }
  }

  # Maester's merged JUnit omits Pester discovery and suite failures.
  $pesterConfiguration = Pester\New-PesterConfiguration
  $pesterConfiguration.TestResult.Enabled = $true
  $pesterConfiguration.TestResult.OutputFormat = 'NUnit3'
  $pesterConfiguration.TestResult.OutputPath = $pesterEnginePath

  Write-Output 'Running native Invoke-Maester 3.0.0'

  $maesterInvokeParameters = @{
    NonInteractive    = $true
    PassThru          = $true
    OutputMode        = 'Plain'
    DisableTelemetry  = $true
    SkipVersionCheck  = $true
    OutputHtmlFile    = $outputHtmlPath
    OutputJsonFile    = $outputJsonPath
    PesterConfiguration = $pesterConfiguration
    Config            = @{}
    ExcludeTestId      = @('MT.1060')
  }

  $defaultEntraIds = @(Get-MaesterDefaultEntraTestIds -AssessmentSelection $AssessmentSelection -TestId $TestId -Tag $Tag `
    -IncludeOptionalWorkload:($includeExchange -or $includeTeams -or $includeAzure) -GraphRoles $ctx.Scopes)
  if ($TestId -and $TestId.Count -gt 0) {
    $maesterInvokeParameters['TestId'] = $TestId
  }
  elseif ($defaultEntraIds.Count -gt 0) {
    $maesterInvokeParameters['TestId'] = $defaultEntraIds
    Write-Output "Using the reviewed default Entra selection ($($defaultEntraIds.Count) tests)."
  }
  if ($Tag -and $Tag.Count -gt 0) {
    $maesterInvokeParameters['Tag'] = $Tag
  }

  # The reviewed default has independently cataloged singleton IDs. A caller may
  # select an exact subset under the same Entra-only profile and permission contract.
  $nativeIds = $defaultEntraIds
  if ($TestId -and -not $Tag -and -not ($includeExchange -or $includeTeams -or $includeAzure)) {
    $contract = Get-MaesterMinimalEntraContract
    if (@($TestId | Where-Object { $_ -cnotin $contract.TestIds }).Count -eq 0 -and
        @($contract.RequiredRoles | Where-Object { $_ -notin $ctx.Scopes }).Count -eq 0) {
      $nativeIds = @($TestId)
    }
  }
  $nativeSelectionEvidence = $null
  if ($nativeIds.Count -gt 0) {
    if ([string]::IsNullOrWhiteSpace($ctx.TenantId)) { throw 'assessment.nativeInvocationMismatch' }
    $runId = [guid]::NewGuid().ToString('D')
    $inputPath = (New-Item -Path (Join-Path $tempRoot 'native-input') -ItemType Directory -ErrorAction Stop).FullName
    $nativeSelectionEvidence = @{ RunId = $runId; TestIds = [string[]]$nativeIds; TenantId = [string]$ctx.TenantId; InputPath = $inputPath }
    $maesterInvokeParameters.TestId = $nativeSelectionEvidence.TestIds
    $maesterInvokeParameters.Config = @{ Metadata = @{ RunId = $runId } }
    $maesterInvokeParameters.Path = $inputPath
    $maesterInvokeParameters.SkipPack = $true
  }
  if (-not [string]::IsNullOrWhiteSpace($MailRecipient)) {
    Write-Warning 'Invocation-time MailRecipient is disabled for Maester 3.0.0 pending a separately qualified post-gate mail action. No email will be sent.'
  }

  $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
  try {
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [System.Management.Automation.Language.NullString]::Value, 'Process')
    $rawMaesterOutput = @(Invoke-Maester @maesterInvokeParameters -ErrorAction Continue 2>&1)
  }
  catch {
    throw "Invoke-Maester failed: $($_.Exception.Message)"
  }
  finally {
    $restoreDriftRoot = if ($null -eq $previousDriftRoot) { [System.Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoreDriftRoot, 'Process')
  }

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

  $verifiedReportBytes = $null
  $validatedAssessment = Assert-MaesterNativeAssessmentResult `
    -RawOutput $rawMaesterOutput `
    -OutputHtmlPath $outputHtmlPath `
    -OutputJsonPath $outputJsonPath `
    -OutputJunitPath $outputJunitPath `
    -PesterEngineEvidencePath $pesterEnginePath `
    -NativeSelectionEvidence $nativeSelectionEvidence `
    -RequestedTestIds @($TestId) -RequestedTags $Tag `
    -DefaultEntraTestIds $defaultEntraIds `
    -EnabledWorkloads $enabledWorkloads.ToArray() `
    -WorkloadConnections $workloadConnections `
    -VerifiedReportBytes ([ref]$verifiedReportBytes)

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
      Compress-GzipFile -InputBytes $verifiedReportBytes -OutputPath $compressedArchivePath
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
      Set-BlobContent -AccountName $StorageAccountName -Container $DashboardContainer -BlobName 'latest.html' -SourceBytes $verifiedReportBytes -StorageToken $storageToken -ContentType 'text/html' -AccessTier 'Cool'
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
    Publish-WebAppContent -AppName $WebAppName -AppResourceGroupName $WebAppResourceGroupName -SourceBytes $verifiedReportBytes
    $webAppPublication = 'Published'
  }
  elseif (-not [string]::IsNullOrWhiteSpace($WebAppName)) {
    Write-Warning "WebAppName is set to '$WebAppName' but WebAppResourceGroupName is missing. Skipping Web App content publish."
  }

  $selectionMode = if ($defaultEntraIds.Count -gt 0) { 'MinimalEntra' } elseif ($TestId -or $Tag) { 'ExplicitSelectors' } else { 'BuiltIn' }
  $assessmentReceipt = [ordered]@{
    SchemaVersion  = 3
    Selection      = [ordered]@{
      Mode             = $selectionMode
      RequestedTestIds = @($TestId | Where-Object { $_ })
      RequestedTags    = @($Tag | Where-Object { $_ })
      SelectedTestIds  = $defaultEntraIds
      SkippedTestIds   = $validatedAssessment.DefaultSkippedIds
    }
    Kind           = 'Maester.AssessmentReceipt'
    RequestedJobId = if ($ValidationJobId) { $ValidationJobId } else { 'untracked' }
    StartedAt      = $startedAt
    CompletedAt    = [datetimeoffset]::UtcNow.ToString('o')
    Runtime        = [ordered]@{
      PowerShell   = $PSVersionTable.PSVersion.ToString()
      DotNet       = [Environment]::Version.ToString()
      Edition      = [string]$PSVersionTable.PSEdition
      PesterLoaded = [bool](Get-Module -Name Pester)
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
