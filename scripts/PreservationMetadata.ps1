function Resolve-MaesterRuntimeEnvironmentName {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$EnvironmentValues
  )

  $key = 'AUTOMATION_RUNTIME_ENVIRONMENT_NAME'
  $selected = if ($EnvironmentValues.Contains($key)) { $EnvironmentValues[$key] } else { $null }
  $process = [Environment]::GetEnvironmentVariable($key)
  if ($null -ne $selected -and $selected -isnot [string]) {
    throw "$key must be a string."
  }
  if ($null -ne $process -and -not $EnvironmentValues.Contains($key)) {
    throw "$key must be set in the selected azd environment; process-only targets are not accepted."
  }
  if ($EnvironmentValues.Contains($key) -and $null -ne $process -and [string]$selected -cne $process) {
    throw "The process $key differs from the selected azd environment."
  }
  $value = [string]$selected
  if ($value -ceq '') { return 'PowerShell-76-Maester-300' }
  if ($value -cnotmatch '^[a-zA-Z][a-zA-Z0-9_-]*\z') {
    throw "$key must start with a letter and contain only letters, digits, underscores or hyphens."
  }
  return $value
}

function Resolve-MaesterUpgradeControlValue {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$EnvironmentValues,
    [Parameter(Mandatory)]
    [ValidateSet('AUTOMATION_ADOPT_SOLUTION_TAG', 'AUTOMATION_UPGRADE_PRESERVE_ACCESS', 'AUTOMATION_MIGRATE_MAESTER_300')]
    [string]$Name
  )

  $Name = $Name.ToUpperInvariant()
  $hasSelected = $EnvironmentValues.Contains($Name)
  $selected = if ($hasSelected) { $EnvironmentValues[$Name] } else { $null }
  $process = [Environment]::GetEnvironmentVariable($Name)
  if ($null -ne $selected -and $selected -isnot [string]) {
    throw "$Name must be a string value."
  }
  $isTag = $Name -eq 'AUTOMATION_ADOPT_SOLUTION_TAG'
  foreach ($value in @($selected, $process)) {
    if ($null -eq $value -or $value -ceq '') { continue }
    if ($isTag) {
      if ([string]::IsNullOrWhiteSpace($value) -or $value.Length -gt 256 -or
          $value -match '[\p{Cc}\p{Zl}\p{Zp}]') {
        throw 'AUTOMATION_ADOPT_SOLUTION_TAG must be a nonblank tag value of at most 256 characters without control characters.'
      }
    }
    elseif ($value -notin @('true', 'false')) {
      throw "$Name must be true or false."
    }
  }
  if ($hasSelected -and $null -ne $process) {
    $comparison = if ($isTag) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    if (-not [string]::Equals([string]$selected, $process, $comparison)) {
      throw "The process $Name differs from the selected azd environment."
    }
  }
  if ($hasSelected) { return [string]$selected }
  return [string]$process
}

function Resolve-MaesterPreservationSolutionTag {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$EnvironmentValues,
    [Parameter(Mandatory)][AllowEmptyString()][string]$SubscriptionId,
    [Parameter(Mandatory)][AllowEmptyString()][string]$ResourceGroupName,
    [Parameter(Mandatory)][AllowEmptyString()][string]$EnvironmentName
  )

  # This selects an explicitly expected tag only. Live account, principal, and
  # jobSchedule verification is still required before any deployment mutation.
  # Neither metadata nor an ownership receipt is inferred, created, or changed.
  $tag = Resolve-MaesterUpgradeControlValue -EnvironmentValues $EnvironmentValues -Name 'AUTOMATION_ADOPT_SOLUTION_TAG'
  $preserve = Resolve-MaesterUpgradeControlValue -EnvironmentValues $EnvironmentValues -Name 'AUTOMATION_UPGRADE_PRESERVE_ACCESS'
  if ($tag -ceq '') { return 'automation-account' }
  if ($preserve -ine 'true') {
    throw 'AUTOMATION_ADOPT_SOLUTION_TAG requires AUTOMATION_UPGRADE_PRESERVE_ACCESS=true.'
  }

  foreach ($part in @($SubscriptionId, $ResourceGroupName, $EnvironmentName)) {
    if ([string]::IsNullOrWhiteSpace($part) -or $part -cne $part.Trim() -or $part -match '[/\\?#\p{Cc}\p{Zl}\p{Zp}]') {
      throw 'Custom solution tag preservation requires an exact subscription, resource group, and environment scope.'
    }
  }
  $expectedAccountId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/aa-$($EnvironmentName.ToLowerInvariant())"
  $binding = $null
  foreach ($kind in @('OWNED', 'ADOPT')) {
    $parts = @('ACCOUNT_ID', 'PRINCIPAL_ID', 'JOB_SCHEDULE_ID') | ForEach-Object {
      $name = "AUTOMATION_${kind}_$_"
      $value = $EnvironmentValues[$name]
      if ($null -ne $value -and $value -isnot [string]) { throw "$name must be a string value." }
      [string]$value
    }
    $present = @($parts | Where-Object { $_ -cne '' })
    if ($present.Count -eq 0) { continue }
    if ($present.Count -ne 3) {
      throw "The AUTOMATION_$kind ownership triplet is incomplete for custom solution tag preservation."
    }
    $principal = [guid]::Empty
    $jobSchedule = [guid]::Empty
    if ($parts[0] -ine $expectedAccountId -or
        -not [guid]::TryParse($parts[1], [ref]$principal) -or
        -not [guid]::TryParse($parts[2], [ref]$jobSchedule) -or
        @($parts | Where-Object { $_ -cne $_.Trim() -or $_ -match '[\p{Cc}\p{Zl}\p{Zp}]' }).Count -gt 0) {
      throw "The AUTOMATION_$kind ownership triplet does not match the exact Automation account scope or valid principal/jobSchedule GUIDs."
    }
    if ($null -ne $binding -and
        ($binding[0] -ine $parts[0] -or $binding[1] -ine $parts[1] -or $binding[2] -ine $parts[2])) {
      throw 'The explicit Automation adoption request conflicts with the ownership receipt.'
    }
    $binding = $parts
  }
  if ($null -eq $binding) {
    throw 'Custom solution tag preservation requires a complete exact Automation ownership receipt or explicit adoption triplet.'
  }
  if ($EnvironmentValues.Contains('AUTOMATION_JOB_SCHEDULE_ID') -and
      ($EnvironmentValues['AUTOMATION_JOB_SCHEDULE_ID'] -isnot [string] -or
       [string]$EnvironmentValues['AUTOMATION_JOB_SCHEDULE_ID'] -ine $binding[2])) {
    throw 'AUTOMATION_JOB_SCHEDULE_ID differs from the custom solution tag preservation ownership binding.'
  }
  return $tag
}

function ConvertFrom-MaesterAutomationScalarValue {
  param($Value)
  if ($null -eq $Value) { return '' }
  $text = [string]$Value
  if ([string]::IsNullOrWhiteSpace($text)) { return '' }
  $trimmed = $text.Trim()
  if ($trimmed.Length -ge 2 -and $trimmed.StartsWith('"') -and $trimmed.EndsWith('"')) {
    try {
      $parsed = $trimmed | ConvertFrom-Json -ErrorAction Stop
      if ($null -eq $parsed) { return '' }
      return [string]$parsed
    }
    catch {
      return $trimmed
    }
  }
  return $trimmed
}

function Get-MaesterScheduledPublicationBlocker {
  return 'compatibility.v3.scheduledRunbookPublicationBlocked: Published maester-runbook differs from local source. Publishing in place can replace its jobSchedule GUID, even when the schedule is paused. Validate a parallel unscheduled runbook and separately authorize the schedule cutover.'
}

function Assert-Maester300UpgradeCompatibility {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$EnvironmentValues,
    [Parameter(Mandatory)][string]$RuntimeEnvironmentName,
    [bool]$HasExistingAccount = $false,
    [bool]$PreserveUpgradeAccess = $false,
    [bool]$AllowMaester300Migration = $false,
    [AllowEmptyCollection()][object[]]$JobSchedules = @(),
    [AllowEmptyCollection()][object[]]$Variables = @(),
    [AllowEmptyCollection()][object[]]$Runbooks = @(),
    [AllowEmptyCollection()][object[]]$RuntimeEnvironments = @(),
    [AllowEmptyCollection()][object[]]$TargetRuntimePackages = @(),
    [AllowEmptyString()][string]$PublishedContent = '',
    [AllowEmptyString()][string]$LocalContent = '',
    [string]$Stage = 'preprovision'
  )

  # Maester 3.0.0 does not support invocation-time MailRecipient or Mail.Send.
  foreach ($candidate in @(
      $(if ($EnvironmentValues.Contains('MAIL_RECIPIENT')) { [string]$EnvironmentValues['MAIL_RECIPIENT'] } else { '' }),
      [string][Environment]::GetEnvironmentVariable('MAIL_RECIPIENT')
    )) {
    if (-not [string]::IsNullOrWhiteSpace((ConvertFrom-MaesterAutomationScalarValue $candidate))) {
      throw "compatibility.v3.mailUnsupported: MAIL_RECIPIENT is configured at stage '$Stage', but Maester 3.0.0 does not support invocation-time email delivery. Remove MAIL_RECIPIENT or stay on Maester 2.2.0."
    }
  }
  foreach ($mailSendCandidate in @(
      $(if ($EnvironmentValues.Contains('INCLUDE_MAIL_SEND')) { [string]$EnvironmentValues['INCLUDE_MAIL_SEND'] } else { '' }),
      [string][Environment]::GetEnvironmentVariable('INCLUDE_MAIL_SEND')
    )) {
    if (-not [string]::IsNullOrWhiteSpace($mailSendCandidate) -and $mailSendCandidate.Trim() -ieq 'true') {
      throw "compatibility.v3.mailUnsupported: INCLUDE_MAIL_SEND is enabled at stage '$Stage', but Maester 3.0.0 does not support invocation-time email delivery."
    }
  }

  if (-not $HasExistingAccount) {
    return
  }

  # 1. Inspect effective job parameters on existing jobSchedules targeting maester-runbook
  # or any runbook bound to the target runtime environment.
  $affectedRunbookNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  $null = $affectedRunbookNames.Add('maester-runbook')
  foreach ($rb in @($Runbooks)) {
    if ($null -eq $rb -or -not $rb.PSObject.Properties['name']) { continue }
    $rbRuntime = if ($rb.PSObject.Properties['properties'] -and $rb.properties -and $rb.properties.PSObject.Properties['runtimeEnvironment']) {
      [string]$rb.properties.runtimeEnvironment
    } else { '' }
    if ($rbRuntime -ieq $RuntimeEnvironmentName) {
      $null = $affectedRunbookNames.Add([string]$rb.name)
    }
  }
  foreach ($js in @($JobSchedules)) {
    if ($null -eq $js -or -not $js.PSObject.Properties['properties'] -or $null -eq $js.properties) { continue }
    $rbName = if ($js.properties.PSObject.Properties['runbook'] -and $js.properties.runbook -and $js.properties.runbook.PSObject.Properties['name']) {
      [string]$js.properties.runbook.name
    } else { '' }
    if (-not $affectedRunbookNames.Contains($rbName)) { continue }
    if (-not $js.properties.PSObject.Properties['parameters'] -or $null -eq $js.properties.parameters) { continue }
    $paramsObj = $js.properties.parameters
    $entries = if ($paramsObj -is [System.Collections.IDictionary]) {
      @($paramsObj.Keys | ForEach-Object { @{ Key = [string]$_; Value = $paramsObj[$_] } })
    }
    else {
      @($paramsObj.PSObject.Properties | ForEach-Object { @{ Key = [string]$_.Name; Value = $_.Value } })
    }
    foreach ($entry in $entries) {
      if ($entry.Key -ieq 'MailRecipient' -and -not [string]::IsNullOrWhiteSpace((ConvertFrom-MaesterAutomationScalarValue $entry.Value))) {
        throw "compatibility.v3.existingScheduleMailUnsupported: An existing Automation jobSchedule for '$rbName' configures MailRecipient. Maester 3.0.0 does not support invocation-time email delivery; existing schedule, runbook, and runtime remain intact."
      }
    }
  }

  # 2. Inspect Automation variables for MailRecipient (fail closed if encrypted/hidden).
  foreach ($variable in @($Variables)) {
    if ($null -eq $variable -or -not $variable.PSObject.Properties['name']) { continue }
    if ([string]$variable.name -ieq 'MailRecipient') {
      $isEncrypted = $false
      if ($variable.PSObject.Properties['properties'] -and $variable.properties -and $variable.properties.PSObject.Properties['isEncrypted']) {
        $isEncrypted = [bool]$variable.properties.isEncrypted
      }
      if ($isEncrypted) {
        throw 'compatibility.v3.existingVariableMailUnsupported: The Automation variable MailRecipient is encrypted (value hidden by Azure Automation). Maester 3.0.0 does not support invocation-time email delivery; remove or clear MailRecipient before upgrading, or stay on Maester 2.2.0.'
      }
      $varVal = if ($variable.PSObject.Properties['properties'] -and $variable.properties -and $variable.properties.PSObject.Properties['value']) {
        $variable.properties.value
      } else { $null }
      if (-not [string]::IsNullOrWhiteSpace((ConvertFrom-MaesterAutomationScalarValue $varVal))) {
        throw 'compatibility.v3.existingVariableMailUnsupported: The Automation variable MailRecipient is configured. Maester 3.0.0 does not support invocation-time email delivery; existing schedule, runbook, and runtime remain intact.'
      }
    }
  }

  # 3. Inspect published vs local runbook source.
  if ([string]::IsNullOrEmpty($PublishedContent)) {
    throw 'Could not verify the existing published runbook content before upgrade.'
  }
  $normalizedPublished = $PublishedContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $normalizedLocal = $LocalContent.TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $sourceDiffers = $normalizedPublished -cne $normalizedLocal

  if ($PreserveUpgradeAccess -and $sourceDiffers) {
    throw 'Runtime-only upgrade requires matching published/local runbook content; review and separately authorize any script replacement before retrying.'
  }

  # 4. Inspect target runtime packages and consumers before ARM can mutate the runtime.
  $targetRuntimeExists = @($RuntimeEnvironments | Where-Object {
    $null -ne $_ -and $_.PSObject.Properties['name'] -and [string]$_.name -ieq $RuntimeEnvironmentName
  }).Count -gt 0

  if ($targetRuntimeExists) {
    foreach ($pkg in @($TargetRuntimePackages)) {
      if ($null -eq $pkg -or -not $pkg.PSObject.Properties['name']) { continue }
      $pkgName = [string]$pkg.name
      if ($pkgName -ieq 'Pester') {
        throw "compatibility.v3.retainedRuntimeProtected: Target runtime environment '$RuntimeEnvironmentName' contains Pester (legacy 2.2.0 runtime). Use a distinct AUTOMATION_RUNTIME_ENVIRONMENT_NAME such as 'PowerShell-76-Maester-300' to retain the 2.2.0 runtime for rollback."
      }
      if ($pkgName -ieq 'Maester') {
        $pkgVersion = if ($pkg.PSObject.Properties['properties'] -and $pkg.properties -and $pkg.properties.PSObject.Properties['version']) {
          [string]$pkg.properties.version
        } else { '' }
        if ($pkgVersion -cne '3.0.0') {
          throw "compatibility.v3.retainedRuntimeProtected: Target runtime environment '$RuntimeEnvironmentName' contains Maester '$pkgVersion' instead of 3.0.0. Use a distinct AUTOMATION_RUNTIME_ENVIRONMENT_NAME such as 'PowerShell-76-Maester-300' to retain the existing runtime for rollback."
        }
      }
    }

    foreach ($rb in @($Runbooks)) {
      if ($null -eq $rb -or -not $rb.PSObject.Properties['name']) { continue }
      $rbName = [string]$rb.name
      $rbRuntime = if ($rb.PSObject.Properties['properties'] -and $rb.properties -and $rb.properties.PSObject.Properties['runtimeEnvironment']) {
        [string]$rb.properties.runtimeEnvironment
      } else { '' }
      if ($rbRuntime -ieq $RuntimeEnvironmentName) {
        if ($rbName -ine 'maester-runbook') {
          throw "compatibility.v3.runtimeConsumerConflict: Existing runbook '$rbName' consumes target runtime environment '$RuntimeEnvironmentName'. Use a distinct AUTOMATION_RUNTIME_ENVIRONMENT_NAME so other runbooks are not affected."
        }
        if ($sourceDiffers) {
          throw "compatibility.v3.retainedRuntimeInUse: Existing maester-runbook uses '$RuntimeEnvironmentName' with different published source. Use a distinct AUTOMATION_RUNTIME_ENVIRONMENT_NAME such as 'PowerShell-76-Maester-300' so the existing 2.2.0 source/runtime pair stays intact for rollback."
        }
      }
    }
  }

  # 5. Require explicit migration opt-in before replacing a different published runbook.
  if ($sourceDiffers -and -not $AllowMaester300Migration) {
    throw 'compatibility.v3.explicitMigrationRequired: Published maester-runbook differs from local Maester 3.0.0 source. Existing schedule, runbook, and runtime remain intact until AUTOMATION_MIGRATE_MAESTER_300=true is explicitly set in the selected azd environment.'
  }
}
