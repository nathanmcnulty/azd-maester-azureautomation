#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$MaesterManifest)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$viewer = Join-Path $repo 'viewer/vendor/Azd.MaesterCaddyViewer'
Import-Module (Join-Path $viewer 'scripts/Maester.ViewerContent.psm1') -Force
Import-Module $MaesterManifest -Force
$module = Get-Module Maester
if ($module.Version -ne [version]'3.0.0') { throw 'Maester 3.0.0 is required.' }
$template = [IO.File]::ReadAllBytes((Join-Path $module.ModuleBase 'assets/ReportTemplate.html'))
$locks = (Get-Content (Join-Path $repo 'azd-components.lock.json') -Raw | ConvertFrom-Json).components |
  Where-Object id -CEQ 'maester-caddy-viewer'
foreach ($file in $locks.files) {
  if ((Get-FileHash -LiteralPath (Join-Path $repo $file.target)).Hash.ToLowerInvariant() -cne $file.sha256) {
    throw "Caddy component hash differs for $($file.target)."
  }
}
if ((Get-Command Get-MgContext -ErrorAction SilentlyContinue) -and (Get-MgContext)) { throw 'Use an offline process without a Graph context.' }
$ambient = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
$work = [IO.Directory]::CreateTempSubdirectory('automation-viewer-3-').FullName
try {
  $drift = (New-Item -ItemType Directory -Path (Join-Path $work 'drift/example')).FullName
  foreach ($side in 'baseline','current') { [IO.File]::WriteAllText((Join-Path $drift "$side.json"), '{"example":true}') }
  $tests = (New-Item -ItemType Directory -Path (Join-Path $work 'no-custom-tests')).FullName
  $report = Invoke-Maester -Path $tests -TestId 'MT.1060' -Config @{} -DriftRoot (Split-Path $drift -Parent) `
    -OutputFolder $work -OutputFolderFileName 'fixture' -SkipGraphConnect -SkipVersionCheck -SkipPack -DisableTelemetry -NonInteractive -PassThru
  $reportBytes = [IO.File]::ReadAllBytes($report.OutputFiles.OutputHtmlFile)
  $projected = ConvertTo-MaesterViewerReportProjection $reportBytes $template
  $verified = Assert-MaesterViewerReportProjection $projected.HtmlBytes $template
  if ($verified.Policy -cne 'maester-viewer-content-v3' -or $verified.HtmlSha256 -cne $projected.HtmlSha256) {
    throw 'Publisher and viewer did not agree on the pinned 3.0.0 projection.'
  }

  $text = [Text.Encoding]::UTF8.GetString($reportBytes)
  $attachment = '<script type="application/octet-stream" id="maester-attachment-fixture" data-encoding="gzip+base64">QUJD</script>'
  $body = $text.LastIndexOf('</body>', [StringComparison]::Ordinal)
  $withAttachment = $text.Insert($body, $attachment + "`n")
  if ((ConvertTo-MaesterViewerReportProjection ([Text.Encoding]::UTF8.GetBytes($withAttachment)) $template).HtmlSha256 -cne $verified.HtmlSha256) {
    throw 'Embedded HTML attachments changed the qualified projection.'
  }

  $mutated = $text.Insert($body, '<script>throw Error("untrusted")</script>')
  $old = $text.Replace('data-encoding="gzip+base64"', 'type="application/json"')
  foreach ($candidate in $mutated, $old) {
    try {
      $null = ConvertTo-MaesterViewerReportProjection ([Text.Encoding]::UTF8.GetBytes($candidate)) $template
      throw 'Unqualified report was published.'
    } catch { if ($_.Exception.Message -notlike 'Viewer report*') { throw } }
  }
  $altered = [Text.Encoding]::UTF8.GetBytes(([Text.Encoding]::UTF8.GetString($projected.HtmlBytes)).Replace('connect-src ''none''', 'connect-src *'))
  try {
    $null = Assert-MaesterViewerReportProjection $altered $template
    throw 'Worker accepted an altered CSP.'
  } catch { if ($_.Exception.Message -cne 'Viewer report is not an approved qualified projection.') { throw } }
  'Maester 3.0.0 report generation, bounded projection, attachment stripping and CSP verification passed.'
}
finally {
  $restored = if ($null -eq $ambient) { [Management.Automation.Language.NullString]::Value } else { $ambient }
  [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restored, 'Process')
  [IO.Directory]::Delete($work, $true)
}
