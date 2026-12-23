Describe 'Fresh job mail source rendering' {
  BeforeAll {
    $scripts = Join-Path (Split-Path $PSScriptRoot) 'scripts'
    $renderer = Join-Path $scripts 'New-MaesterFreshMailRunbook.ps1'
    $source = Get-Content -LiteralPath (Join-Path $scripts 'Invoke-MaesterAutomationRunbook.ps1') -Raw
    $subscription = '44444444-4444-4444-8444-444444444444'
    $binding = @{
      JobId = '10000000-0000-4000-8000-000000000001'
      TenantId = '22222222-2222-4222-8222-222222222222'
      PrincipalId = '33333333-3333-4333-8333-333333333333'
      AutomationAccountId = "/subscriptions/$subscription/resourceGroups/rg-mail/providers/Microsoft.Automation/automationAccounts/aa-mail"
      StorageAccountId = "/subscriptions/$subscription/resourceGroups/rg-mail/providers/Microsoft.Storage/storageAccounts/mailfixture"
      StorageCreatedUtc = [datetimeoffset]::UtcNow.AddDays(-2)
      Recipient = 'fixture@example.invalid'
      ActivatesUtc = [datetimeoffset]::UtcNow.AddMinutes(3)
    }
  }
  It 'renders exactly one immutable job binding and does not change the ordinary source' {
    $file = Join-Path $TestDrive 'trial.ps1'
    $receipt = & $renderer @binding -OutputPath $file
    $receipt.RunbookName | Should -BeExactly "maester-mail-$($binding.JobId)"
    (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant() | Should -BeExactly $receipt.SourceSha256
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
    $errors.Count | Should -Be 0
    $assignment = $ast.Find({ param($node) $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$freshMailPlan' }, $true)
    $scope = & ([scriptblock]::Create($assignment.Extent.Text + "`n" + '$freshMailPlan'))
    $scope.JobId | Should -BeExactly $binding.JobId
    $scope.Recipient | Should -BeExactly $binding.Recipient
    ([datetimeoffset]$scope.ExpiresUtc - [datetimeoffset]$scope.ActivatedUtc).TotalMinutes | Should -Be 60
    $ast.Extent.Text.Replace($assignment.Extent.Text, '$freshMailPlan = $null') | Should -BeExactly $source
    { & $renderer @binding -OutputPath $file } | Should -Throw
  }
  It 'rejects expired and out-of-scope inputs before creating a file' {
    $copy = $binding.Clone()
    $file = Join-Path $TestDrive 'bad.ps1'
    $copy.ActivatesUtc = [datetimeoffset]::UtcNow.AddSeconds(-1)
    { & $renderer @copy -OutputPath $file } | Should -Throw '*mailFreshBindingInvalid*'
    $copy.ActivatesUtc = $binding.ActivatesUtc
    $copy.StorageAccountId = 'https://storage.example.invalid'
    { & $renderer @copy -OutputPath $file } | Should -Throw '*mailFreshBindingInvalid*'
    $file | Should -Not -Exist
  }
}
