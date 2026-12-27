param([string]$RunbookPath, [string]$Fixtures, [string]$ResultPath, [string]$Mode = 'policy', [switch]$RequireNoMail, [switch]$RuntimeOnly, [switch]$NoCorrelation)
$ErrorActionPreference = 'Stop'
Microsoft.PowerShell.Core\Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility
Microsoft.PowerShell.Core\Import-Module Pester -RequiredVersion 6.3.0
. (Join-Path $PSScriptRoot 'AssessmentEvidence.ps1')
$global:assessmentProbe = @{
  Imports = [Collections.Generic.List[string]]::new(); Auth = 0; Invokes = 0
  Uploads = [Collections.Generic.List[string]]::new(); Output = [Collections.Generic.List[object]]::new()
  Mail = ''; MailUser = ''; MailCalls = 0; InlineMail = $false; Error = ''; ErrorDetails = ''; Drift = ''; TelemetryDisabled = $false
  Latest = '<html>last good assessment</html>'
}
$locks = Get-Content (Join-Path $Fixtures 'locks.json') -Raw | ConvertFrom-Json -AsHashtable
function Invoke-WebRequest {
  [CmdletBinding()]
  param([string]$Uri, [string]$OutFile)
  if ($Uri -notmatch '^https://www\.powershellgallery\.com/api/v2/package/([^/]+)/([^/]+)$') { throw 'OFFLINE_UNEXPECTED_TRANSPORT' }
  $name = $Matches[1]; $version = $Matches[2]
  if (-not $locks.ContainsKey($name) -or $version -ne $locks[$name].Version) { throw 'OFFLINE_UNEXPECTED_PACKAGE' }
  Copy-Item (Join-Path $Fixtures "$name.$version.nupkg") $OutFile
}
function Get-FileHash {
  [CmdletBinding()]
  param([string]$LiteralPath, [string]$Algorithm)
  if ($LiteralPath.EndsWith('.nupkg')) {
    foreach ($name in $locks.Keys) {
      if ([IO.Path]::GetFileName($LiteralPath) -ceq "$name.$($locks[$name].Version).nupkg") {
        return [pscustomobject]@{ Hash = $locks[$name].Hash }
      }
    }
    throw 'OFFLINE_UNEXPECTED_HASH'
  }
  Microsoft.PowerShell.Utility\Get-FileHash @PSBoundParameters
}
function Import-Module {
  [CmdletBinding()]
  param([string]$Name, [switch]$Force, [switch]$PassThru)
  $moduleName = [IO.Path]::GetFileNameWithoutExtension($Name)
  $assessmentProbe.Imports.Add($moduleName)
  if ($moduleName -eq 'Pester') {
    # Keep real Pester's configuration type loaded. Only this fixture package's
    # import result is substituted; the separate integrity suite checks ZIP hashes.
    return [pscustomobject]@{ Name='Pester'; Version=[version]'6.3.0'; ModuleBase=(Split-Path $Name); Path=$Name }
  }
  Microsoft.PowerShell.Core\Import-Module @PSBoundParameters
}
function Connect-AzAccount { param([switch]$Identity); $assessmentProbe.Auth++ }
function Connect-MgGraph { param([switch]$Identity,[switch]$NoWelcome); $assessmentProbe.Auth++ }
function Get-MgContext { [pscustomobject]@{ TenantId = 'private-fixture-tenant' } }
function Get-AutomationVariable {
  param($Name)
  switch ($Name) {
    'StorageAccountName' { if ($Mode -ne 'no-storage') { 'offlinestorage' } }
    'MailRecipient' { if ($Mode -in @('mail','mail-runtime-error','mail-send-failure','mail-emitted-error')) { 'private-recipient@example.invalid' } }
    'WebAppName' { if ($Mode -in @('webapp','webapp-failure','webapp-incomplete')) { 'offlineweb' } }
    'WebAppResourceGroupName' { if ($Mode -in @('webapp','webapp-failure')) { 'offlinerg' } }
    'IncludeExchange' { if ($Mode -eq 'optional') { 'true' } else { 'false' } }
    'IncludeTeams' { if ($Mode -eq 'optional') { 'true' } else { 'false' } }
    'IncludeAzure' { 'false' }
    default { throw 'OFFLINE_UNEXPECTED_VARIABLE' }
  }
}
function Get-AzAccessToken { param($ResourceUrl,[switch]$AsSecureString); [pscustomobject]@{ Token = (ConvertTo-SecureString 'offline-token' -AsPlainText -Force) } }
function Invoke-MgGraphRequest { param($Method,$Uri); [pscustomobject]@{ value=@() } }
function Connect-ExchangeOnline { param([switch]$ManagedIdentity,[switch]$ShowBanner,$Organization,$ConnectionUri) }
function Connect-MicrosoftTeams { param([switch]$Identity,$TenantId) }
function Start-Sleep { throw 'OFFLINE_UNEXPECTED_SLEEP' }
function Install-Module { throw 'OFFLINE_UNEXPECTED_INSTALL' }
function Invoke-RestMethod {
  [CmdletBinding()]
  param($Method,$Uri,$Headers,$InFile,$ContentType)
  if ($Method -ne 'Put' -or $Uri -notmatch '^https://(offlinestorage\.blob\.core\.windows\.net/(archive|latest)/|offlineweb\.scm\.azurewebsites\.net/api/vfs/site/wwwroot/index\.html)') { throw 'OFFLINE_UNEXPECTED_REST' }
  $assessmentProbe.Uploads.Add($Uri)
  if (($Mode -eq 'archive-failure' -and $Uri -match '/archive/') -or ($Mode -eq 'latest-failure' -and $Uri -match '/latest/') -or ($Mode -eq 'webapp-failure' -and $Uri -match '\.scm\.')) { throw 'PRIVATE_UPLOAD_DIAGNOSTIC' }
  if ($Uri -ceq 'https://offlinestorage.blob.core.windows.net/latest/latest.html') {
    $assessmentProbe.Latest = Get-Content -LiteralPath $InFile -Raw
  }
}
function Send-MtMail {
  [CmdletBinding()]
  param($MaesterResults, $Recipient, $UserId)
  if (-not $MaesterResults.Tests -or $assessmentProbe.Uploads.Count) { throw 'Unexpected mail dispatch ordering' }
  $assessmentProbe.MailCalls++
  $assessmentProbe.Mail = [string]$Recipient
  $assessmentProbe.MailUser = [string]$UserId
  if ($Mode -ceq 'mail-send-failure') { throw 'SYNTHETIC_RESPONSE_LOST' }
  if ($Mode -ceq 'mail-emitted-error') { Write-Error 'Synthetic continued failure' -ErrorAction Continue }
}
function Invoke-AssessmentFixture {
  [CmdletBinding()]
  param($Path,$OutputFolder,$OutputFolderFileName,$Config,$ExcludeTestId,$PesterConfiguration,
    [switch]$PassThru,[switch]$NonInteractive,[switch]$DisableTelemetry,[switch]$SkipVersionCheck,
    [switch]$SkipGraphConnect,[switch]$SkipPack)
  $assessmentProbe.Invokes++
  $assessmentProbe.TelemetryDisabled = $DisableTelemetry.IsPresent
  $assessmentProbe.Drift = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
  if (-not $PassThru -or -not $NonInteractive -or -not $DisableTelemetry -or -not $SkipPack -or
      -not $SkipGraphConnect -or $OutputFolderFileName -cne 'assessment' -or 'MT.1060.*' -cnotin $ExcludeTestId -or
      $PesterConfiguration.TestResult.OutputFormat -cne 'NUnit3') { throw 'OFFLINE_INVOKE_CONTRACT' }
  if ($Mode -eq 'throw') { throw 'PRIVATE_INVOCATION_DIAGNOSTIC' }
  if ($Mode -in 'nonterminating','graph-nonterminating') { Write-Error 'PRIVATE_NONTERMINATING_DIAGNOSTIC' -ErrorAction Continue }
  Write-Host 'PRIVATE_INFORMATION_DIAGNOSTIC'
  Write-Warning 'PRIVATE_WARNING_DIAGNOSTIC'
  $reportPath = Join-Path $OutputFolder 'assessment.html'
  $result = [pscustomobject]@{
    CurrentVersion = [version]'3.0.0'; CatalogVersion='3.0.0'; SchemaVersion='2.1'; EndOfJson='EndOfJson'
    Selection=@{DryRun=$false}; OutputFiles=@{OutputHtmlFile=$reportPath}
    Tests=@(
      [pscustomobject]@{Id='MT.1068';Format='Native';Result='Passed';ErrorRecord=@()}
      [pscustomobject]@{Id='MT.1069';Format='Native';Result='Failed';ErrorRecord=@()}
      [pscustomobject]@{Id='MT.1072';Format='Native';Result='Passed';ErrorRecord=@()}
      [pscustomobject]@{Id='preview';Format='Native';Result='NotRun';ErrorRecord=@()}
    )
  }
  if ($Mode -ne 'no-report') { Set-Content $reportPath '<html>private policy findings</html>' }
  if ($Mode -eq 'wrong-report') { $result.OutputFiles.OutputHtmlFile = Join-Path $OutputFolder 'older.html'; Set-Content $result.OutputFiles.OutputHtmlFile '<html>older</html>' }
  if ($Mode -eq 'ambiguous-report') { Set-Content (Join-Path $OutputFolder 'other.html') '<html>another report</html>' }
  if ($Mode -eq 'stale-html-only') { return 'old success text' }
  if ($Mode -eq 'zero') { $result.Tests=@() }
  if ($Mode -eq 'maester-error') { $result.Tests[1].Result='Error' }
  if ($Mode -in 'runtime-error','mail-runtime-error','graph-incomplete') {
    $result.Tests[1].ErrorRecord=@([pscustomobject]@{ FullyQualifiedErrorId='System.IO.IOException'; Exception='private-runtime-diagnostic' })
  }
  if ($Mode -eq 'old-result') { $result.CurrentVersion=[version]'2.2.0' }
  if ($Mode -eq 'core-missing') { $result.Tests[0].Id='other' }
  if ($Mode -eq 'no-junit') { $result.Tests[2].Format='Pester' }
  if ($Mode -eq 'engine-error') {
    Set-Content $PesterConfiguration.TestResult.OutputPath '<test-run><test-suite result="Failed" runstate="NotRunnable"><failure /></test-suite></test-run>'
  }
  $result | Add-Member TotalCount $result.Tests.Count
  foreach ($state in 'Passed','Failed','Error','Investigate','Skipped','NotRun') {
    $result | Add-Member "${state}Count" @($result.Tests | Where-Object Result -CEQ $state).Count
  }
  if ($Mode -eq 'duplicate-result') { Write-Output $result }
  $result
}
$global:OfflineAssessmentFixture = ${function:Invoke-AssessmentFixture}.GetNewClosure()
try {
  $parameters = @{ RequireNoMail = [bool]$RequireNoMail }
  if ($Mode -eq 'explicit-mail') { $parameters.MailRecipient = 'private-recipient@example.invalid' }
  if ($RequireNoMail -and -not $NoCorrelation) { $parameters.ValidationJobId = '11111111-1111-4111-8111-111111111111' }
  if ($RuntimeOnly) { $parameters.RuntimeValidationOnly = $true }
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'unapproved-inherited-drift', 'Process')
  & $RunbookPath @parameters | ForEach-Object { $assessmentProbe.Output.Add($_) }
}
catch { $assessmentProbe.Error = $_.Exception.Message; $assessmentProbe.ErrorDetails = $_.ScriptStackTrace }
finally {
  $assessmentProbe.RestoredDrift = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT','Process')
  $assessmentProbe | ConvertTo-Json -Depth 10 | Set-Content $ResultPath
}
if ($assessmentProbe.Error) { exit 1 }
