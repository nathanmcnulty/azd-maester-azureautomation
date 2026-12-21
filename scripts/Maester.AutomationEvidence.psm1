Set-StrictMode -Version Latest

$script:CorePackageNames = @(
  'NuGet',
  'PackageManagement',
  'PowerShellGet',
  'Az.Accounts',
  'Microsoft.Graph.Authentication',
  'Pester',
  'Maester'
)
$script:OptionalPackageNames = @('ExchangeOnlineManagement', 'MicrosoftTeams')

function Get-EvidenceCount {
  param($Value)
  if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string] -or
      $Value -isnot [ValueType] -or $Value -lt 0 -or $Value -gt [int]::MaxValue -or
      [decimal]$Value -ne [math]::Truncate([decimal]$Value)) {
    throw 'assessment.invalidCount'
  }
  [int]$Value
}

function Assert-EvidenceObject {
  param($Value, [string[]]$Keys)
  if ($Value -isnot [Collections.IDictionary] -or $Value.Count -ne $Keys.Count) {
    throw 'validation.receiptShape'
  }
  foreach ($key in $Value.Keys) {
    if ($key -cnotin $Keys) { throw 'validation.receiptShape' }
  }
}

function Assert-EvidenceStrings {
  param([Collections.IDictionary]$Value, [string[]]$Keys)
  foreach ($key in $Keys) {
    if ($Value[$key] -isnot [string]) { throw 'validation.receiptScalarRequired' }
  }
}

function ConvertFrom-MaesterReceiptJson {
  param([Parameter(Mandatory)][string]$Json)
  if ($Json.Length -gt 16384) { throw 'validation.receiptOversized' }
  $doc = [Text.Json.JsonDocument]::Parse($Json)
  try {
    $stack = [Collections.Generic.Stack[Text.Json.JsonElement]]::new()
    $stack.Push($doc.RootElement)
    while ($stack.Count) {
      $element = $stack.Pop()
      if ($element.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($property in $element.EnumerateObject()) {
          if (-not $names.Add($property.Name)) { throw 'validation.receiptDuplicateKey' }
          $stack.Push($property.Value)
        }
      }
      elseif ($element.ValueKind -eq [Text.Json.JsonValueKind]::Array) {
        foreach ($item in $element.EnumerateArray()) { $stack.Push($item) }
      }
    }
  }
  finally {
    $doc.Dispose()
  }
  ConvertFrom-Json -InputObject $Json -AsHashtable -DateKind String -ErrorAction Stop
}

function Assert-AutomationEvidenceRuntime {
  param(
    [Parameter(Mandatory)][string]$PowerShell,
    [Parameter(Mandatory)][string]$DotNet,
    [string]$Edition = 'Core'
  )
  if ($PowerShell -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z' -or
      $DotNet -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9]+)?\z' -or
      $Edition -cne 'Core') {
    throw 'validation.runtimeInvalid'
  }
  $version = [System.Management.Automation.SemanticVersion]$PowerShell
  $netVersion = [version]$DotNet
  $stable = [string]::IsNullOrEmpty($version.PreReleaseLabel) -and $version -ge [version]'7.6'
  if (-not $stable -or $netVersion.Major -lt 10) {
    throw 'validation.runtimeInvalid'
  }
}

function Get-AutomationEvidenceSource {
  param([Parameter(Mandatory)][string]$Content)
  # Same text normalizations as the maintained publication verifier: BOM and CRLF.
  $canonical = $Content.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($canonical))).ToLowerInvariant()
}

function Get-AutomationEvidencePackages {
  param([Parameter(Mandatory)][string]$RunbookContent)
  $packages = @{}
  foreach ($match in [regex]::Matches($RunbookContent, "'(?<Name>[A-Za-z0-9.]+)' = @\{ Version = '(?<Version>[0-9.]+)'; Sha256 = '(?<Hash>[A-F0-9]{64})' \}")) {
    $name = $match.Groups['Name'].Value
    if ($packages.ContainsKey($name)) { throw 'validation.packageLockInvalid' }
    $packages[$name] = $match.Groups['Version'].Value
  }
  $expected = @($script:CorePackageNames + $script:OptionalPackageNames)
  Assert-EvidenceObject $packages $expected
  if ($packages['Maester'] -cne '3.0.0') { throw 'validation.packageLockInvalid' }
  $packages
}

function Get-MaesterEvidenceMinimalContract {
  param([Parameter(Mandatory)][string]$RunbookContent)
  $tokens = $null
  $errors = $null
  $ast = [Management.Automation.Language.Parser]::ParseInput($RunbookContent, [ref]$tokens, [ref]$errors)
  $assignments = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$minimalEntraContract'
  }, $true))
  if ($errors.Count -or $assignments.Count -ne 1) { throw 'validation.minimalContractInvalid' }
  $contract = $assignments[0].Right.Expression.SafeGetValue()
  Assert-EvidenceObject $contract @('TestIds', 'RequiredRoles')
  $contract
}

function Assert-ReceiptSelection {
  param($Selection, $Assessment, $CompletedIds, [string[]]$ExpectedIds, [string[]]$ExpectedTags, [string]$ExpectedMode, $MinimalContract)
  if ($null -eq $ExpectedIds) { $ExpectedIds = @() }
  if ($null -eq $ExpectedTags) { $ExpectedTags = @() }
  Assert-EvidenceObject $Selection @('Mode', 'RequestedTestIds', 'RequestedTags', 'SelectedTestIds', 'SkippedTestIds')
  if ($Selection.Mode -cnotin @('MinimalEntra', 'ExplicitSelectors', 'BuiltIn')) { throw 'selectionMode' }
  if ($ExpectedMode -and $Selection.Mode -cne $ExpectedMode) { throw 'selectionModeMismatch' }
  foreach ($property in @('RequestedTestIds', 'RequestedTags', 'SelectedTestIds', 'SkippedTestIds')) {
    $values = $Selection[$property]
    if ($values -isnot [array] -or @($values | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count) {
      throw 'selectionShape'
    }
  }
  foreach ($comparison in @(
      @{ Actual = $Selection.RequestedTestIds; Expected = $ExpectedIds },
      @{ Actual = $Selection.RequestedTags; Expected = $ExpectedTags }
    )) {
    if (@(Compare-Object -ReferenceObject @($comparison.Expected | Sort-Object -Unique) -DifferenceObject @($comparison.Actual | Sort-Object -Unique)).Count) {
      throw 'requestedSelectionMismatch'
    }
  }
  $requested = $ExpectedIds.Count -gt 0 -or $ExpectedTags.Count -gt 0
  if (($Selection.Mode -ceq 'ExplicitSelectors') -ne $requested) { throw 'selectionModeMismatch' }
  $completedCount = (Get-EvidenceCount $Assessment.Counts.PassedCount) + (Get-EvidenceCount $Assessment.Counts.FailedCount) + (Get-EvidenceCount $Assessment.Counts.InvestigateCount)
  if ($Selection.Mode -ceq 'MinimalEntra') {
    if (-not $MinimalContract -or
        $Selection.SelectedTestIds.Count -ne $MinimalContract.TestIds.Count -or
        @(Compare-Object -ReferenceObject @($MinimalContract.TestIds | Sort-Object) -DifferenceObject @($Selection.SelectedTestIds | Sort-Object)).Count) {
      throw 'minimalSelectionMismatch'
    }
    $entailed = @($CompletedIds) + @($Selection.SkippedTestIds)
    if ($CompletedIds.Count -ne $completedCount -or
        $Selection.SkippedTestIds.Count -gt (Get-EvidenceCount $Assessment.Counts.SkippedCount) -or
        $entailed.Count -ne $Selection.SelectedTestIds.Count -or
        @(Compare-Object -ReferenceObject @($Selection.SelectedTestIds | Sort-Object) -DifferenceObject @($entailed | Sort-Object)).Count -or
        -not $Assessment.Workloads.Contains('Entra') -or
        $Assessment.Workloads.Entra.CompletedCount -ne $completedCount -or
        @(Compare-Object -ReferenceObject @($CompletedIds | Sort-Object) -DifferenceObject @($Assessment.Workloads.Entra.CompletedIds | Sort-Object)).Count) {
      throw 'minimalExecutionMismatch'
    }
    foreach ($optional in @('Exchange', 'Teams', 'Azure')) {
      if ($Assessment.Workloads.Contains($optional) -and $Assessment.Workloads[$optional].Enabled) { throw 'minimalWorkloadMismatch' }
    }
  }
  elseif ($Selection.SelectedTestIds.Count -or $Selection.SkippedTestIds.Count) { throw 'selectionShape' }
  if ($ExpectedIds.Count -gt 0 -and
      ($CompletedIds.Count -ne $completedCount -or
       @(Compare-Object -ReferenceObject @($ExpectedIds | Sort-Object -Unique) -DifferenceObject @($CompletedIds | Sort-Object)).Count)) {
    throw 'explicitExecutionMismatch'
  }
}

function Assert-AutomationAssessmentReceipt {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Json,
    [Parameter(Mandatory)][string]$JobId,
    [Parameter(Mandatory)][Collections.IDictionary]$Packages,
    [Parameter(Mandatory)][datetimeoffset]$NotBefore,
    [datetimeoffset]$Now = [datetimeoffset]::UtcNow,
    [switch]$ExpectStorage,
    [switch]$ExpectWebApp,
    [switch]$ExpectExchangeImport,
    [switch]$ExpectTeamsImport,
    [switch]$ExpectAzure,
    [string[]]$ExpectedTestIds = @(),
    [string[]]$ExpectedTags = @(),
    [string]$ExpectedSelectionMode,
    $MinimalContract,
    [switch]$RequireSelection
  )
  $ErrorActionPreference = 'Stop'
  try {
    $r = ConvertFrom-MaesterReceiptJson $Json
    $schema = Get-EvidenceCount $r.SchemaVersion
    $keys = @('SchemaVersion', 'Kind', 'RequestedJobId', 'StartedAt', 'CompletedAt', 'Runtime', 'Assessment', 'Publication')
    if ($schema -eq 3) { $keys += 'Selection' }
    Assert-EvidenceObject $r $keys
    if ($schema -notin @(2, 3) -or ($RequireSelection -and $schema -ne 3) -or $r.Kind -cne 'Maester.AssessmentReceipt') { throw 'kind' }
    Assert-EvidenceStrings $r @('Kind', 'RequestedJobId', 'StartedAt', 'CompletedAt')
    if ($r.RequestedJobId -cne $JobId) { throw 'jobId' }

    $started = [datetimeoffset]::MinValue
    $completed = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse($r.StartedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$started) -or
        -not [datetimeoffset]::TryParse($r.CompletedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$completed) -or
        $started -lt $NotBefore.AddMinutes(-5) -or $completed -lt $started -or $completed -gt $Now.AddMinutes(5)) {
      throw 'timestamps'
    }

    Assert-EvidenceObject $r.Runtime @('PowerShell', 'DotNet', 'Edition', 'PesterLoaded', 'Packages')
    Assert-EvidenceStrings $r.Runtime @('PowerShell', 'DotNet', 'Edition')
    if ($r.Runtime.PesterLoaded -isnot [bool] -or $r.Runtime.PesterLoaded -ne $true) { throw 'pester' }
    Assert-AutomationEvidenceRuntime -PowerShell $r.Runtime.PowerShell -DotNet $r.Runtime.DotNet -Edition $r.Runtime.Edition

    if ($r.Runtime.Packages -isnot [Collections.IDictionary]) { throw 'packages' }
    $expectedPackages = [Collections.Generic.List[string]]::new()
    foreach ($name in $script:CorePackageNames) { $expectedPackages.Add($name) }
    if ($ExpectExchangeImport) { $expectedPackages.Add('ExchangeOnlineManagement') }
    if ($ExpectTeamsImport) { $expectedPackages.Add('MicrosoftTeams') }
    foreach ($name in $expectedPackages) {
      if (-not $r.Runtime.Packages.Contains($name) -or $r.Runtime.Packages[$name] -cne $Packages[$name]) {
        throw 'packageMismatch'
      }
    }
    foreach ($name in $r.Runtime.Packages.Keys) {
      if ($name -cnotin ($script:CorePackageNames + $script:OptionalPackageNames) -or
          $r.Runtime.Packages[$name] -cne $Packages[$name]) {
        throw 'unexpectedPackage'
      }
    }

    $a = $r.Assessment
    Assert-EvidenceObject $a @('Outcome', 'CatalogVersion', 'ReportSchemaVersion', 'Counts', 'Workloads', 'SkipReasons', 'ReportSha256', 'JunitSha256')
    Assert-EvidenceStrings $a @('Outcome', 'CatalogVersion', 'ReportSchemaVersion', 'ReportSha256', 'JunitSha256')
    if ($a.Outcome -cne 'Completed' -or $a.CatalogVersion -cne '3.0.0' -or $a.ReportSchemaVersion -cne '2.1') {
      throw 'assessment'
    }
    Assert-EvidenceObject $a.Counts @('TotalCount', 'PassedCount', 'FailedCount', 'ErrorCount', 'SkippedCount', 'NotRunCount', 'InvestigateCount')
    if ((Get-EvidenceCount $a.Counts.ErrorCount) -ne 0) { throw 'errors' }
    $sum = 0L
    foreach ($state in 'Passed', 'Failed', 'Error', 'Investigate', 'Skipped', 'NotRun') {
      $sum += Get-EvidenceCount $a.Counts[$state + 'Count']
    }
    $total = Get-EvidenceCount $a.Counts.TotalCount
    $completedCount = (Get-EvidenceCount $a.Counts.PassedCount) + (Get-EvidenceCount $a.Counts.FailedCount) + (Get-EvidenceCount $a.Counts.InvestigateCount)
    if ($sum -ne $total -or $total -eq 0 -or $completedCount -eq 0) { throw 'counts' }
    foreach ($name in 'ReportSha256', 'JunitSha256') {
      if ($a[$name] -cnotmatch '^[0-9a-f]{64}\z') { throw 'hash' }
    }

    if ($a.SkipReasons -isnot [Collections.IDictionary]) { throw 'skipReasons' }
    foreach ($reasonKey in $a.SkipReasons.Keys) {
      if ($reasonKey -isnot [string] -or [string]::IsNullOrWhiteSpace($reasonKey) -or (Get-EvidenceCount $a.SkipReasons[$reasonKey]) -le 0) {
        throw 'skipReasons'
      }
    }

    if ($a.Workloads -isnot [Collections.IDictionary] -or $a.Workloads.Count -eq 0) { throw 'workloads' }
    $allCompletedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($wlName in $a.Workloads.Keys) {
      if ($wlName -cnotin @('Entra', 'Exchange', 'Teams', 'Azure', 'Other')) { throw 'workloads' }
      $wl = $a.Workloads[$wlName]
      Assert-EvidenceObject $wl @('Enabled', 'Connected', 'CompletedCount', 'SkippedCount', 'CompletedIds', 'SkipReasons')
      if ($wl.Enabled -isnot [bool] -or $wl.Connected -isnot [bool]) { throw 'workloads' }
      $wlCompleted = Get-EvidenceCount $wl.CompletedCount
      $null = Get-EvidenceCount $wl.SkippedCount
      if ($wl.CompletedIds -isnot [array]) { throw 'workloads' }
      foreach ($cid in $wl.CompletedIds) {
        if ($cid -isnot [string] -or [string]::IsNullOrWhiteSpace($cid)) { throw 'workloads' }
        $null = $allCompletedIds.Add($cid)
      }
      if ($wlCompleted -gt 0 -and $wl.CompletedIds.Count -eq 0) { throw 'workloads' }
      if ($wl.SkipReasons -isnot [Collections.IDictionary]) { throw 'workloads' }
      foreach ($rk in $wl.SkipReasons.Keys) {
        if ($rk -isnot [string] -or [string]::IsNullOrWhiteSpace($rk) -or (Get-EvidenceCount $wl.SkipReasons[$rk]) -le 0) { throw 'workloads' }
      }
    }

    $requestedList = @($ExpectedTestIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($requestedList.Count -gt 0) {
      foreach ($reqId in $requestedList) {
        if (-not $allCompletedIds.Contains($reqId)) { throw 'requestedTestNotCompleted' }
      }
    }
    else {
      if (-not $a.Workloads.Contains('Entra') -or -not $a.Workloads['Entra'].Enabled -or
          -not $a.Workloads['Entra'].Connected -or (Get-EvidenceCount $a.Workloads['Entra'].CompletedCount) -le 0) {
        throw 'coreWorkloadNotCovered'
      }
    }
    if ($ExpectExchangeImport) {
      if (-not $a.Workloads.Contains('Exchange') -or -not $a.Workloads['Exchange'].Enabled -or
          -not $a.Workloads['Exchange'].Connected -or (Get-EvidenceCount $a.Workloads['Exchange'].CompletedCount) -le 0) {
        throw 'exchangeWorkloadNotCovered'
      }
    }
    if ($ExpectTeamsImport) {
      if (-not $a.Workloads.Contains('Teams') -or -not $a.Workloads['Teams'].Enabled -or
          -not $a.Workloads['Teams'].Connected -or (Get-EvidenceCount $a.Workloads['Teams'].CompletedCount) -le 0) {
        throw 'teamsWorkloadNotCovered'
      }
    }
    if ($ExpectAzure) {
      if (-not $a.Workloads.Contains('Azure') -or -not $a.Workloads['Azure'].Enabled -or
          -not $a.Workloads['Azure'].Connected -or (Get-EvidenceCount $a.Workloads['Azure'].CompletedCount) -le 0) {
        throw 'azureWorkloadNotCovered'
      }
    }

    if ($schema -eq 3) {
      Assert-ReceiptSelection -Selection $r.Selection -Assessment $a -CompletedIds $allCompletedIds `
        -ExpectedIds $ExpectedTestIds -ExpectedTags $ExpectedTags -ExpectedMode $ExpectedSelectionMode -MinimalContract $MinimalContract
    }

    Assert-EvidenceObject $r.Publication @('Archive', 'ArchiveBlobName', 'Latest', 'WebApp', 'Mail')
    Assert-EvidenceStrings $r.Publication @('Archive', 'ArchiveBlobName', 'Latest', 'WebApp', 'Mail')
    if ($r.Publication.Archive -cnotin @('Published', 'Warning', 'Disabled') -or
        $r.Publication.Latest -cnotin @('Published', 'Disabled') -or
        ($ExpectStorage -and ($r.Publication.Archive -cne 'Published' -or $r.Publication.Latest -cne 'Published' -or
            [string]::IsNullOrWhiteSpace($r.Publication.ArchiveBlobName) -or $r.Publication.ArchiveBlobName -cnotmatch '^[A-Za-z0-9._-]+\.html\.gz\z')) -or
        $r.Publication.WebApp -cnotin @('Published', 'Disabled') -or
        ($ExpectWebApp -and $r.Publication.WebApp -cne 'Published') -or
        $r.Publication.Mail -cne 'Disabled') {
      throw 'publication'
    }
    $r
  }
  catch {
    throw "validation.receiptInvalidOrMismatched: $($_.Exception.Message)"
  }
}

function Read-AutomationJobEvidence {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()]$Output,
    [Parameter(Mandatory)][AllowNull()]$JobContent,
    [Parameter(Mandatory)][string]$ExpectedContent,
    [Parameter(Mandatory)][string]$JobId,
    [Parameter(Mandatory)][datetimeoffset]$NotBefore,
    [switch]$RuntimeValidationOnly,
    [switch]$ExpectStorage,
    [switch]$ExpectWebApp,
    [switch]$ExpectExchangeImport,
    [switch]$ExpectTeamsImport,
    [switch]$ExpectAzure,
    [string[]]$ExpectedTestIds = @(),
    [string[]]$ExpectedTags = @(),
    [ValidateSet('Default', 'Full')][string]$ExpectedAssessmentSelection
  )
  $ErrorActionPreference = 'Stop'
  try {
    if ($Output -isnot [string] -or $Output.Length -gt 1048576 -or
        $JobContent -isnot [string] -or $JobContent.Length -gt 1048576 -or
        [string]::IsNullOrEmpty($JobContent)) {
      throw 'shape'
    }
    $source = Get-AutomationEvidenceSource $ExpectedContent
    if ((Get-AutomationEvidenceSource $JobContent) -cne $source) { throw 'source' }
    $packages = Get-AutomationEvidencePackages $ExpectedContent

    if ($RuntimeValidationOnly) {
      $lines = @($Output -split '\r?\n' | Where-Object { $_.StartsWith('{', [StringComparison]::Ordinal) })
      if ($lines.Count -ne 1 -or $Output.Contains('MAESTER_ASSESSMENT_RECEIPT_V1:')) {
        throw 'runtime receipt missing or ambiguous'
      }
      $r = ConvertFrom-MaesterReceiptJson $lines[0]
      Assert-EvidenceObject $r @('Kind', 'SchemaVersion', 'PowerShellVersion', 'DotNetVersion', 'Edition', 'PesterLoaded', 'Modules')
      Assert-EvidenceStrings $r @('Kind', 'PowerShellVersion', 'DotNetVersion', 'Edition')
      if ($r.Kind -cne 'Maester.RuntimeValidation' -or (Get-EvidenceCount $r.SchemaVersion) -ne 1 -or
          $r.PesterLoaded -isnot [bool] -or $r.PesterLoaded -ne $true) {
        throw 'runtime kind'
      }
      Assert-AutomationEvidenceRuntime -PowerShell $r.PowerShellVersion -DotNet $r.DotNetVersion -Edition $r.Edition
      if ($r.Modules -isnot [array] -or $r.Modules.Count -ne $script:CorePackageNames.Count) {
        throw 'runtime modules'
      }
      $modules = @{}
      foreach ($module in $r.Modules) {
        Assert-EvidenceObject $module @('Name', 'Version', 'Path', 'ModuleBase')
        Assert-EvidenceStrings $module @('Name', 'Version', 'Path', 'ModuleBase')
        if ($modules.ContainsKey($module.Name) -or $module.Name -cnotin $script:CorePackageNames -or
            $module.Version -cne $packages[$module.Name]) {
          throw 'runtime module mismatch'
        }
        $modules[$module.Name] = $module.Version
      }
      return [ordered]@{
        Scope                    = 'RuntimeImportsOnly'
        MailDeliveryVerified     = $false
        WorkloadCoverageVerified = $false
        StorageReceiptVerified   = $false
        StorageReadbackVerified  = $false
        RunbookSha256            = $source
        Runtime                  = @{
          PowerShell   = $r.PowerShellVersion
          DotNet       = $r.DotNetVersion
          Edition      = $r.Edition
          PesterLoaded = $true
          Modules      = $modules
        }
      }
    }

    $prefix = 'MAESTER_ASSESSMENT_RECEIPT_V1:'
    if ([regex]::Matches($Output, [regex]::Escape($prefix)).Count -ne 1) {
      throw 'missing or duplicate receipt'
    }
    $lines = @($Output -split '\r?\n' | Where-Object { $_.StartsWith($prefix, [StringComparison]::Ordinal) })
    if ($lines.Count -ne 1) { throw 'receipt framing' }
    $contract = if ($ExpectedContent -match '\$minimalEntraContract\s*=') { Get-MaesterEvidenceMinimalContract $ExpectedContent }
    $expectedMode = if ($ExpectedTestIds -or $ExpectedTags) { 'ExplicitSelectors' }
      elseif ($ExpectedAssessmentSelection -eq 'Full' -or $ExpectExchangeImport -or $ExpectTeamsImport -or $ExpectAzure) { 'BuiltIn' }
    $r = Assert-AutomationAssessmentReceipt -Json $lines[0].Substring($prefix.Length) -JobId $JobId -Packages $packages `
      -NotBefore $NotBefore -ExpectStorage:$ExpectStorage -ExpectWebApp:$ExpectWebApp `
      -ExpectExchangeImport:$ExpectExchangeImport -ExpectTeamsImport:$ExpectTeamsImport `
      -ExpectAzure:$ExpectAzure -ExpectedTestIds $ExpectedTestIds -ExpectedTags $ExpectedTags `
      -MinimalContract $contract -ExpectedSelectionMode $expectedMode -RequireSelection:([bool]$ExpectedAssessmentSelection)
    if ($ExpectedAssessmentSelection -eq 'Default' -and -not $expectedMode -and $r.Selection.Mode -ceq 'BuiltIn' -and
        -not @('Exchange', 'Teams', 'Azure').Where({ $r.Assessment.Workloads.Contains($_) -and $r.Assessment.Workloads[$_].Enabled -and
          $r.Assessment.Workloads[$_].Connected -and $r.Assessment.Workloads[$_].CompletedCount -gt 0 }).Count) {
      throw 'defaultSelectionMissing'
    }
    [ordered]@{
      Scope                    = if ($r.SchemaVersion -eq 3) { $r.Selection.Mode } else { 'NativeAssessmentHealthAndPublication' }
      MailDeliveryVerified     = $false
      WorkloadCoverageVerified = $true
      StorageReceiptVerified   = [bool]$ExpectStorage
      StorageReadbackVerified  = $false
      RunbookSha256            = $source
      Receipt                  = $r
    }
  }
  catch {
    throw "validation.jobEvidenceInvalidOrMismatched: $($_.Exception.Message)"
  }
}

function Test-AutomationStorageReadback {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$StorageAccountName,
    [Parameter(Mandatory)][string]$ArchiveBlobName,
    [Parameter(Mandatory)][string]$ExpectedReportSha256,
    [string]$ExportContainer = 'archive',
    [string]$DashboardContainer = 'latest',
    [string]$StorageToken = '',
    [string]$BlobEndpointOverride = '',
    [scriptblock]$FetchBlob
  )

  $ErrorActionPreference = 'Stop'
  if ($ExpectedReportSha256 -cnotmatch '^[0-9a-f]{64}\z') {
    throw 'storageReadback.invalidExpectedSha256: ExpectedReportSha256 must be a 64-character lowercase hex digest.'
  }
  if ([string]::IsNullOrWhiteSpace($ArchiveBlobName) -or $ArchiveBlobName -cnotmatch '^[A-Za-z0-9._-]+\.html\.gz\z') {
    throw 'storageReadback.invalidArchiveBlobName: ArchiveBlobName must match ^[A-Za-z0-9._-]+\.html\.gz$.'
  }
  if ([string]::IsNullOrWhiteSpace($StorageAccountName) -or $StorageAccountName -cnotmatch '^[a-z0-9]{3,24}\z') {
    throw 'storageReadback.invalidStorageAccountName: StorageAccountName must be a valid Azure Storage account name.'
  }

  $baseUri = if (-not [string]::IsNullOrWhiteSpace($BlobEndpointOverride)) {
    $BlobEndpointOverride.TrimEnd('/')
  }
  else {
    "https://$StorageAccountName.blob.core.windows.net"
  }

  $readBlob = {
    param([string]$Container, [string]$BlobName)
    if ($FetchBlob) {
      return (& $FetchBlob $Container $BlobName)
    }
    if ([string]::IsNullOrWhiteSpace($StorageToken)) {
      throw 'storageReadback.missingToken: Authenticated storage bearer token is required.'
    }
    $uri = "$baseUri/$Container/$BlobName"
    $headers = @{
      'Authorization' = "Bearer $StorageToken"
      'x-ms-version'  = '2021-12-02'
      'x-ms-date'     = [datetime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    $client = [System.Net.Http.HttpClient]::new()
    try {
      $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $uri)
      foreach ($k in $headers.Keys) { $null = $request.Headers.TryAddWithoutValidation($k, $headers[$k]) }
      $response = $client.SendAsync($request).GetAwaiter().GetResult()
      if (-not $response.IsSuccessStatusCode) {
        throw "storageReadback.httpError: Authenticated read of '$Container/$BlobName' returned HTTP $([int]$response.StatusCode)."
      }
      $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
      $contentType = if ($response.Content.Headers.ContentType) { [string]$response.Content.Headers.ContentType.MediaType } else { '' }
      $contentEncoding = ($response.Content.Headers.ContentEncoding -join ',')
      return [pscustomobject]@{
        Bytes           = $bytes
        ContentType     = $contentType
        ContentEncoding = $contentEncoding
      }
    }
    finally {
      $client.Dispose()
    }
  }

  # 1. Authenticated latest.html readback
  $latestObj = & $readBlob $DashboardContainer 'latest.html'
  if ($null -eq $latestObj -or $latestObj.Bytes -isnot [byte[]] -or $latestObj.Bytes.Length -eq 0) {
    throw 'storageReadback.latestEmpty: Authenticated read of latest.html returned empty bytes.'
  }
  if ([string]$latestObj.ContentType -notmatch '(?i)^text/html\b') {
    throw "storageReadback.latestContentType: Expected text/html for latest.html, got '$($latestObj.ContentType)'."
  }
  $latestSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($latestObj.Bytes)).ToLowerInvariant()
  if ($latestSha256 -cne $ExpectedReportSha256) {
    throw "storageReadback.latestHashMismatch: latest.html SHA-256 ($latestSha256) disagrees with receipt ReportSha256 ($ExpectedReportSha256)."
  }

  # 2. Authenticated archive .html.gz readback + gunzip verification
  $archiveObj = & $readBlob $ExportContainer $ArchiveBlobName
  if ($null -eq $archiveObj -or $archiveObj.Bytes -isnot [byte[]] -or $archiveObj.Bytes.Length -eq 0) {
    throw "storageReadback.archiveEmpty: Authenticated read of '$ExportContainer/$ArchiveBlobName' returned empty bytes."
  }
  if ([string]$archiveObj.ContentType -notmatch '(?i)^application/gzip\b') {
    throw "storageReadback.archiveContentType: Expected application/gzip for '$ArchiveBlobName', got '$($archiveObj.ContentType)'."
  }
  if ([string]$archiveObj.ContentEncoding -notmatch '(?i)\bgzip\b') {
    throw "storageReadback.archiveContentEncoding: Expected Content-Encoding gzip for '$ArchiveBlobName', got '$($archiveObj.ContentEncoding)'."
  }

  $msIn = [IO.MemoryStream]::new($archiveObj.Bytes, $false)
  $msOut = [IO.MemoryStream]::new()
  try {
    $gz = [IO.Compression.GzipStream]::new($msIn, [IO.Compression.CompressionMode]::Decompress)
    try {
      $gz.CopyTo($msOut)
    }
    finally { $gz.Dispose() }
    $decompressedBytes = $msOut.ToArray()
  }
  finally {
    $msOut.Dispose()
    $msIn.Dispose()
  }

  $archiveDecompressedSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($decompressedBytes)).ToLowerInvariant()
  if ($archiveDecompressedSha256 -cne $ExpectedReportSha256) {
    throw "storageReadback.archiveHashMismatch: Decompressed '$ArchiveBlobName' SHA-256 ($archiveDecompressedSha256) disagrees with receipt ReportSha256 ($ExpectedReportSha256)."
  }

  return [ordered]@{
    Kind                      = 'Maester.StorageReadbackEvidence'
    StorageReadbackVerified   = $true
    StorageAccountName        = $StorageAccountName
    ArchiveContainer          = $ExportContainer
    ArchiveBlobName           = $ArchiveBlobName
    ArchiveContentType        = [string]$archiveObj.ContentType
    ArchiveContentEncoding    = [string]$archiveObj.ContentEncoding
    ArchiveDecompressedSha256 = $archiveDecompressedSha256
    LatestContainer           = $DashboardContainer
    LatestBlobName            = 'latest.html'
    LatestContentType         = [string]$latestObj.ContentType
    LatestSha256              = $latestSha256
    ExpectedReportSha256      = $ExpectedReportSha256
  }
}

Export-ModuleMember -Function Get-AutomationEvidenceSource, Get-AutomationEvidencePackages, Assert-AutomationEvidenceRuntime, Assert-AutomationAssessmentReceipt, Read-AutomationJobEvidence, Test-AutomationStorageReadback
