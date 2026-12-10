BeforeAll {
  $script:review = Join-Path $PSScriptRoot '../scripts/Review-JobScheduleReplacement.ps1'
  function Copy-TestSnapshot {
    param($Value)
    $Value | ConvertTo-Json -Depth 20 | ConvertFrom-Json
  }
  function Invoke-ReplacementReview {
    $fixture.Evidence | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $fixture.Input
    & $script:review -EvidencePath $fixture.Input -RollbackSourcePath $fixture.Source -JournalPath $fixture.Journal
  }
}

Describe 'Offline job schedule replacement review' {
  BeforeEach {
    $accountId = '/subscriptions/sub/resourceGroups/rg/providers/Microsoft.Automation/automationAccounts/aa'
    $principal = '3697618c-8338-40af-ac92-247cfb97e05f'
    $old = '62866a78-f8c2-44f4-9d9f-f7955745daa9'
    $new = '7275e67e-5a2e-48c9-b23b-1239970728b9'
    $account = @{ id = $accountId; identity = @{ principalId = $principal } }
    $runbook = @{
      id = "$accountId/runbooks/maester-runbook"; name = 'maester-runbook'
      type = 'Microsoft.Automation/automationAccounts/runbooks'
      properties = @{ runbookType = 'PowerShell'; state = 'Published'; runtimeEnvironment = 'PowerShell-76-Maester' }
    }
    $schedule = @{
      id = "$accountId/schedules/maester-weekly-sunday"; name = 'maester-weekly-sunday'
      type = 'Microsoft.Automation/automationAccounts/schedules'
      properties = @{ isEnabled = $true; frequency = 'Week'; interval = 1; nextRun = '2026-12-13T10:34:00Z' }
    }
    $original = Copy-TestSnapshot @{
      id = "$accountId/jobSchedules/$old"
      properties = @{
        jobScheduleId = $old; schedule = @{ name = 'maester-weekly-sunday' }
        runbook = @{ name = 'maester-runbook' }; runOn = $null; parameters = $null
      }
    }
    $replacement = Copy-TestSnapshot $original
    $replacement.id = "$accountId/jobSchedules/$new"
    $replacement.properties.jobScheduleId = $new
    $replacement.properties.parameters = @{}
    $listed = Copy-TestSnapshot $replacement
    $listed.properties.parameters = $null
    $fixture = @{
      Input = Join-Path $TestDrive 'evidence.json'
      Source = Join-Path $TestDrive 'rollback.ps1'
      Journal = Join-Path $TestDrive ("mapping-{0}.json" -f [guid]::NewGuid())
    }
    Set-Content -LiteralPath $fixture.Source -Value '# retained exact 2.2 artifact'
    $hash = (Get-FileHash -LiteralPath $fixture.Source).Hash.ToLowerInvariant()
    $fixture.Evidence = @{
      accountId = $accountId; principalId = $principal; originalAccount = $account
      currentAccount = Copy-TestSnapshot $account
      originalAssociation = $original; replacementAssociation = $replacement
      currentAssociationInventory = @{ value = @($listed) }
      originalLookup = @{ resourceId = $original.id; status = 404 }
      originalSchedule = $schedule; currentSchedule = Copy-TestSnapshot $schedule
      originalRunbook = $runbook; currentRunbook = Copy-TestSnapshot $runbook
      originalPublishedSha256 = $hash; currentPublishedSha256 = $hash
    }
  }

  It 'journals a single exact equivalent mapping for operator review and preserves the original journal' {
    $mapping = Invoke-ReplacementReview
    $mapping.disposition | Should -BeExactly 'OperatorReviewRequired'
    $mapping.originalAssociationId | Should -BeExactly $old
    $mapping.replacementAssociationId | Should -BeExactly $new
    $journal = Get-Content -Raw -LiteralPath $fixture.Journal
    ($journal | ConvertFrom-Json).evidenceSha256 | Should -BeExactly (Get-FileHash $fixture.Input).Hash.ToLowerInvariant()
    { Invoke-ReplacementReview } | Should -Throw
    Get-Content -Raw -LiteralPath $fixture.Journal | Should -BeExactly $journal
  }

  It 'rejects <Problem> without journaling a mapping' -ForEach @(
    @{ Problem = '403 on original'; Mutate = { $fixture.Evidence.originalLookup.status = 403 } },
    @{ Problem = 'a 404 for a different resource'; Mutate = { $fixture.Evidence.originalLookup.resourceId += '-other' } },
    @{ Problem = 'an original association still in inventory'; Mutate = { $fixture.Evidence.currentAssociationInventory.value += $original } },
    @{ Problem = 'a second association sharing the schedule'; Mutate = {
      $other = Copy-TestSnapshot $original
      $other.properties.runbook.name = 'another-runbook'
      $fixture.Evidence.currentAssociationInventory.value += $other
    } },
    @{ Problem = 'truncated inventory'; Mutate = { $fixture.Evidence.currentAssociationInventory.nextLink = 'more' } },
    @{ Problem = 'changed linkage'; Mutate = { $fixture.Evidence.replacementAssociation.properties.runbook.name = 'different-runbook' } },
    @{ Problem = 'changed worker'; Mutate = { $fixture.Evidence.replacementAssociation.properties.runOn = 'another-worker' } },
    @{ Problem = 'changed parameters in inventory'; Mutate = { $listed.properties.parameters = @{ Mode = 'different' } } },
    @{ Problem = 'changed timestamp parameter text for the same instant'; Mutate = {
      $original.properties.parameters = @{ Since = '2026-12-13T10:34:00+00:00' }
      $replacement.properties.parameters = @{ Since = '2026-12-13T11:34:00+01:00' }
      $listed.properties.parameters = $replacement.properties.parameters
    } },
    @{ Problem = 'changed principal'; Mutate = { $fixture.Evidence.currentAccount.identity.principalId = $new } },
    @{ Problem = 'changed schedule'; Mutate = { $fixture.Evidence.currentSchedule.properties.isEnabled = $false } },
    @{ Problem = 'unrestored binding'; Mutate = { $fixture.Evidence.currentRunbook.properties.runtimeEnvironment = 'PowerShell-76-Maester-300' } },
    @{ Problem = 'corrupt rollback bytes'; Mutate = { Add-Content -LiteralPath $fixture.Source -Value '# changed' } },
    @{ Problem = 'wrong restored published digest'; Mutate = { $fixture.Evidence.currentPublishedSha256 = 'wrong' } }
  ) {
    & $Mutate
    { Invoke-ReplacementReview } | Should -Throw
    Test-Path -LiteralPath $fixture.Journal | Should -BeFalse
  }
}
