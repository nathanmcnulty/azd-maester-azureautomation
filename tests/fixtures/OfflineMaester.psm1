function Invoke-Maester {
  [CmdletBinding()]
  param($Path,$OutputFolder,$OutputFolderFileName,$Config,$ExcludeTestId,$PesterConfiguration,
    [switch]$PassThru,[switch]$NonInteractive,[switch]$DisableTelemetry,[switch]$SkipVersionCheck,
    [switch]$SkipGraphConnect,[switch]$SkipPack)
  & $global:OfflineAssessmentFixture @PSBoundParameters
}

function Export-MtTestResultXml {
  param($MaesterResults, $Path, $Format)
  $tests = $MaesterResults.TotalCount - $MaesterResults.NotRunCount
  Set-Content -LiteralPath $Path -Value "<testsuites tests=`"$tests`" failures=`"$($MaesterResults.FailedCount)`" />"
}

Export-ModuleMember -Function Invoke-Maester
