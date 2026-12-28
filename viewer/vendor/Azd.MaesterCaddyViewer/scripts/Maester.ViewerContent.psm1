#Requires -Version 7.6
Set-StrictMode -Version Latest

$script:TemplateSha256 = '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22'
$script:ProjectedModuleSha256 = 'oymjqI9GGIYcQpJD/QpkxfMMoFkWbqK80csENb23TCk='
$script:ReportDataOpen = '<script type="application/octet-stream" id="maester-report-data" data-encoding="gzip+base64">'
$script:MaximumReportBytes = 20MB
$script:MaximumTemplateBytes = 8MB
$script:MaximumJsonBytes = 16MB
$script:MaximumJsonDepth = 32
$script:MaximumJsonTokens = 1000000

if (-not ('MaesterViewer.Content.JsonCodec' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;

namespace MaesterViewer.Content
{
    public static class JsonCodec
    {
        public static void Validate(byte[] json, int maximumDepth, long maximumTokens)
        {
            if (json == null || json.Length == 0) throw new InvalidDataException("Report JSON is empty.");
            if (maximumDepth < 1 || maximumTokens < 1) throw new ArgumentOutOfRangeException();

            var options = new JsonReaderOptions
            {
                AllowTrailingCommas = false,
                CommentHandling = JsonCommentHandling.Disallow,
                MaxDepth = maximumDepth
            };
            var reader = new Utf8JsonReader(json, options);
            var names = new Stack<HashSet<string>>();
            long tokens = 0;
            bool first = true;
            while (reader.Read())
            {
                if (++tokens > maximumTokens) throw new InvalidDataException("Report JSON exceeds its token limit.");
                if (first)
                {
                    first = false;
                    if (reader.TokenType != JsonTokenType.StartObject) throw new InvalidDataException("Report JSON root must be an object.");
                }
                if (reader.TokenType == JsonTokenType.StartObject)
                {
                    names.Push(new HashSet<string>(StringComparer.Ordinal));
                }
                else if (reader.TokenType == JsonTokenType.PropertyName)
                {
                    if (names.Count == 0 || !names.Peek().Add(reader.GetString())) throw new InvalidDataException("Report JSON contains a duplicate property.");
                }
                else if (reader.TokenType == JsonTokenType.EndObject)
                {
                    if (names.Count == 0) throw new InvalidDataException("Report JSON is malformed.");
                    names.Pop();
                }
            }
            if (first || names.Count != 0) throw new InvalidDataException("Report JSON is incomplete.");

        }
    }
}
'@
}

function Get-MaesterViewerSha256 {
  param([Parameter(Mandatory)][byte[]]$Bytes)
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
}

function ConvertFrom-MaesterViewerStrictUtf8 {
  param([Parameter(Mandatory)][byte[]]$Bytes,[Parameter(Mandatory)][string]$Kind)
  if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { throw "$Kind must not contain a UTF-8 BOM." }
  try { [Text.UTF8Encoding]::new($false,$true).GetString($Bytes) }
  catch { throw "$Kind is not strict UTF-8." }
}

function Get-MaesterViewerLiteralCount {
  param([Parameter(Mandatory)][string]$Text,[Parameter(Mandatory)][string]$Literal)
  $count=0;$offset=0
  while(($offset=$Text.IndexOf($Literal,$offset,[StringComparison]::Ordinal))-ge 0){$count++;$offset+=$Literal.Length}
  $count
}

function ConvertTo-MaesterViewerExactLiteral {
  param([Parameter(Mandatory)][string]$Text,[Parameter(Mandatory)][string]$Old,[Parameter(Mandatory)][AllowEmptyString()][string]$New,[Parameter(Mandatory)][string]$Name)
  if((Get-MaesterViewerLiteralCount $Text $Old)-ne 1){throw "Approved template $Name boundary is invalid."}
  $Text.Replace($Old,$New,[StringComparison]::Ordinal)
}

function Get-MaesterViewerReportBoundary {
  param([string]$Template)

  $placeholder = '<script id="maester-report-data" type="application/json">const testResults={EndOfJson:"EndOfJson"}</script>'
  $moduleOpen = '<script type="module" crossorigin>'
  if ((Get-MaesterViewerLiteralCount $Template $placeholder) -ne 1 -or
      (Get-MaesterViewerLiteralCount $Template $moduleOpen) -ne 1 -or
      (Get-MaesterViewerLiteralCount $Template '</script>') -ne 2) {
    throw 'Approved template data or executable module boundary is invalid.'
  }

  $qualified = $Template
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified 'return Jo.sanitize(t)' 'return Jo.sanitize(t,{USE_PROFILES:{html:!0},FORBID_TAGS:["img","picture","source","audio","video","track","iframe","object","embed","form","input","button"],FORBID_ATTR:["href","src","srcset","xlink:href","poster","background","style","action","formaction","ping"]})' 'Markdown navigation and media'
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified 'portalLink:pm(e.PortalLink)' 'portalLink:null' 'affected object portal link'
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified '!t&&e.HelpUrl&&' '!1&&e.HelpUrl&&' 'help action'
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified 'e.HelpUrl&&B(`a`,{className:`mt-btn`,href:e.HelpUrl' '!1&&B(`a`,{className:`mt-btn`,href:e.HelpUrl' 'help anchor'
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified 'let t=e?.TenantLogos?.Banner' 'let t=void 0' 'tenant banner'
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified 'function an(e){' 'function an(e){return null;' 'attachment element lookup'
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified 'onClick:()=>yn(n)' 'onClick:void 0' 'attachment popup'
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified 'onClick:()=>xi(Qc(n,e),`Copied for AI`)' 'disabled:!0' 'AI clipboard export'
  $externalAnchor = [regex]'href:(?:`[^`]*`|[a-zA-Z.]+),target:`_blank`'
  if ($externalAnchor.Matches($qualified).Count -ne 13) { throw 'Approved template external-link inventory is invalid.' }
  $qualified = $externalAnchor.Replace($qualified, 'href:void 0,target:void 0')
  $moduleStart = $qualified.IndexOf($moduleOpen, [StringComparison]::Ordinal) + $moduleOpen.Length
  $moduleEnd = $qualified.IndexOf('</script>', $moduleStart, [StringComparison]::Ordinal)
  $moduleBytes = [Text.Encoding]::UTF8.GetBytes($qualified.Substring($moduleStart, $moduleEnd - $moduleStart))
  $moduleHash = [Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData($moduleBytes))
  if ($moduleHash -cne $script:ProjectedModuleSha256) { throw 'Approved template executable module digest is invalid.' }

  $policy = "default-src 'none'; script-src 'sha256-$moduleHash'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; media-src 'none'; object-src 'none'; frame-src 'none'; worker-src 'none'; base-uri 'none'; form-action 'none'"
  $head = '<head>' + "`n    " + '<meta charset="UTF-8" />'
  $meta = "`n    <meta http-equiv=`"Content-Security-Policy`" content=`"$policy`" />"
  $qualified = ConvertTo-MaesterViewerExactLiteral $qualified $head ($head + $meta) 'head'
  $sourceStart = $Template.IndexOf($placeholder, [StringComparison]::Ordinal)
  $projectedStart = $qualified.IndexOf($placeholder, [StringComparison]::Ordinal)
  $suffix = $Template.Substring($sourceStart + $placeholder.Length)
  [pscustomobject]@{
    WriterPrefix = $Template.Substring(0, $sourceStart) + $script:ReportDataOpen
    ProjectionPrefix = $qualified.Substring(0, $projectedStart) + $script:ReportDataOpen
    Suffix = $suffix
    ScriptHash = $moduleHash
    ContentSecurityPolicy = $policy
  }
}

function Get-MaesterViewerReportPayload {
  param([string]$Html, [string]$Prefix, [string]$Suffix, [switch]$WithAttachments)

  if (-not $Html.StartsWith($Prefix, [StringComparison]::Ordinal) -or -not $Html.EndsWith($Suffix, [StringComparison]::Ordinal)) {
    throw 'Viewer report does not match the approved data envelope.'
  }
  $close = $Html.IndexOf('</script>', $Prefix.Length, [StringComparison]::Ordinal)
  if ($close -le $Prefix.Length) { throw 'Viewer report data is missing.' }
  $remaining = $Html.Substring($close + '</script>'.Length, $Html.Length - $Suffix.Length - $close - '</script>'.Length)
  if ($WithAttachments) {
    # Maester 3 places optional HTML attachments after its inert report data.
    # Verify the exact writer envelope and discard attachments without opening them.
    $attachment = '<script type="application/octet-stream" id="maester-attachment-[A-Za-z0-9_-]{1,128}" data-encoding="gzip\+base64">[A-Za-z0-9+/]+={0,2}</script>'
    if ($remaining -cnotmatch "\A`n  $attachment(?:`n$attachment)*`n\z") {
      throw 'Viewer report contains an unexpected attachment envelope.'
    }
  } elseif ($remaining) {
    throw 'Viewer report contains unexpected data after the result payload.'
  }
  $Html.Substring($Prefix.Length, $close - $Prefix.Length)
}

function Assert-MaesterViewerCompressedResult {
  param([string]$Payload)

  try {
    if ($Payload -cnotmatch '\A[A-Za-z0-9+/]+={0,2}\z') { throw 'encoding' }
    $compressed = [Convert]::FromBase64String($Payload)
    if ([Convert]::ToBase64String($compressed) -cne $Payload) { throw 'encoding' }
    $compressedStream = [IO.MemoryStream]::new($compressed)
    $json = [IO.MemoryStream]::new()
    try {
      $gzip = [IO.Compression.GZipStream]::new($compressedStream, [IO.Compression.CompressionMode]::Decompress)
      try {
        $buffer = [byte[]]::new(65536)
        while (($count = $gzip.Read($buffer, 0, $buffer.Length)) -gt 0) {
          if ($json.Length + $count -gt $script:MaximumJsonBytes) { throw 'size' }
          $json.Write($buffer, 0, $count)
        }
      } finally { $gzip.Dispose() }
      $jsonBytes = $json.ToArray()
    } finally {
      $compressedStream.Dispose()
      $json.Dispose()
    }
    [MaesterViewer.Content.JsonCodec]::Validate($jsonBytes, $script:MaximumJsonDepth, $script:MaximumJsonTokens)
    $document = [Text.Json.JsonDocument]::Parse([ReadOnlyMemory[byte]]$jsonBytes)
    try {
      $root = $document.RootElement
      if ($root.GetProperty('CatalogVersion').GetString() -cne '3.0.0' -or
          $root.GetProperty('SchemaVersion').GetString() -cne '2.1' -or
          $root.GetProperty('EndOfJson').GetString() -cne 'EndOfJson' -or
          $root.GetProperty('Selection').GetProperty('DryRun').GetBoolean()) { throw 'version' }
    } finally { $document.Dispose() }
  } catch { throw 'Viewer report is not a valid Maester 3.0.0 result.' }
}

function Assert-MaesterViewerContentTemplate {
  [CmdletBinding()]
  param([Parameter(Mandatory)][byte[]]$TemplateBytes)

  if (!$TemplateBytes.Length -or $TemplateBytes.Length -gt $script:MaximumTemplateBytes -or
      (Get-MaesterViewerSha256 $TemplateBytes) -cne $script:TemplateSha256) {
    throw 'Viewer template is not the approved Maester 3.0.0 template.'
  }
}

function ConvertTo-MaesterViewerReportProjection {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][byte[]]$ReportBytes,
    [Parameter(Mandatory)][byte[]]$TemplateBytes
  )

  Assert-MaesterViewerContentTemplate $TemplateBytes
  if (!$ReportBytes.Length -or $ReportBytes.Length -gt $script:MaximumReportBytes) { throw 'Viewer report size is invalid.' }
  $parts = Get-MaesterViewerReportBoundary (ConvertFrom-MaesterViewerStrictUtf8 $TemplateBytes 'Viewer template')
  $report = ConvertFrom-MaesterViewerStrictUtf8 $ReportBytes 'Viewer report'
  $ending = if ($report.EndsWith("`r`n", [StringComparison]::Ordinal)) { "`r`n" } else { "`n" }
  $sourceSuffix = $parts.Suffix + $ending
  # When Maester embeds attachments, the writer inserts them immediately before </body>.
  $withAttachments = -not $report.EndsWith($sourceSuffix, [StringComparison]::Ordinal)
  if ($withAttachments) {
    $body = $sourceSuffix.IndexOf('</body>', [StringComparison]::Ordinal)
    $sourceSuffix = $sourceSuffix.Substring($body)
  }
  $payload = Get-MaesterViewerReportPayload $report $parts.WriterPrefix $sourceSuffix -WithAttachments:$withAttachments
  Assert-MaesterViewerCompressedResult $payload
  $htmlBytes = [Text.Encoding]::UTF8.GetBytes($parts.ProjectionPrefix + $payload + '</script>' + $parts.Suffix)
  if ($htmlBytes.Length -gt $script:MaximumReportBytes) { throw 'Qualified viewer report exceeds its limit.' }
  [pscustomobject]@{
    HtmlBytes = $htmlBytes
    HtmlLength = $htmlBytes.Length
    HtmlSha256 = Get-MaesterViewerSha256 $htmlBytes
    TemplateSha256 = $script:TemplateSha256
    ScriptSha256 = $parts.ScriptHash
    ContentSecurityPolicy = $parts.ContentSecurityPolicy
    Policy = 'maester-viewer-content-v3'
  }
}

function Assert-MaesterViewerReportProjection {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][byte[]]$HtmlBytes,
    [Parameter(Mandatory)][byte[]]$TemplateBytes
  )

  try {
    Assert-MaesterViewerContentTemplate $TemplateBytes
    if (!$HtmlBytes.Length -or $HtmlBytes.Length -gt $script:MaximumReportBytes) { throw 'size' }
    $parts = Get-MaesterViewerReportBoundary (ConvertFrom-MaesterViewerStrictUtf8 $TemplateBytes 'Viewer template')
    $html = ConvertFrom-MaesterViewerStrictUtf8 $HtmlBytes 'Qualified viewer report'
    $payload = Get-MaesterViewerReportPayload $html $parts.ProjectionPrefix $parts.Suffix
    Assert-MaesterViewerCompressedResult $payload
    [pscustomobject]@{
      Qualified = $true
      HtmlLength = [long]$HtmlBytes.Length
      HtmlSha256 = Get-MaesterViewerSha256 $HtmlBytes
      TemplateSha256 = $script:TemplateSha256
      Policy = 'maester-viewer-content-v3'
    }
  } catch { throw 'Viewer report is not an approved qualified projection.' }
}

Export-ModuleMember -Function ConvertTo-MaesterViewerReportProjection, Assert-MaesterViewerContentTemplate, Assert-MaesterViewerReportProjection
