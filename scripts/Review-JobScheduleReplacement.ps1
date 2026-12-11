#Requires -Version 7.5
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$EvidencePath,
  [Parameter(Mandatory)][string]$RollbackSourcePath,
  [Parameter(Mandatory)][string]$JournalPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'JobScheduleReplacementEvidence.ps1')

# This command evaluates captured evidence. It has no Azure or azd write path.
$evidenceFile = (Resolve-Path -LiteralPath $EvidencePath).ProviderPath
$evidenceBytes = [IO.File]::ReadAllBytes($evidenceFile)
$evidence = [Text.Encoding]::UTF8.GetString($evidenceBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json -DateKind String
$sourceSha256 = (Get-FileHash -LiteralPath $RollbackSourcePath -Algorithm SHA256).Hash.ToLowerInvariant()
$journal = Get-MaesterJobScheduleReplacementMapping -Evidence $evidence -SourceSha256 $sourceSha256
$journal['recordedUtc'] = [datetimeoffset]::UtcNow.ToString('o')
$journal['evidenceSha256'] = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($evidenceBytes)).ToLowerInvariant()

$journalBytes = [Text.Encoding]::UTF8.GetBytes(($journal | ConvertTo-Json) + [Environment]::NewLine)
$stream = [IO.File]::Open($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($JournalPath),
  [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
try { $stream.Write($journalBytes); $stream.Flush($true) }
finally { $stream.Dispose() }
[pscustomobject]$journal
