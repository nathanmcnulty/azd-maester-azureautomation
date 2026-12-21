Describe 'Automation Windows private staging' -Skip:(-not $IsWindows) {
  BeforeAll {
    Import-Module (Join-Path (Join-Path $PSScriptRoot '../..') 'scripts/Maester.CustomTests.psm1') -Force
  }

  It 'creates a real owned directory with only the worker identity allowed to access it' {
    $path = New-MaesterCustomPrivateRoot
    try {
      $directory = [IO.DirectoryInfo]::new($path)
      $directory.Exists | Should -BeTrue
      ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) | Should -Be 0
      $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $acl = [IO.FileSystemAclExtensions]::GetAccessControl($directory)
      $acl.AreAccessRulesProtected | Should -BeTrue
      $acl.GetOwner([Security.Principal.SecurityIdentifier]) | Should -Be $sid
      $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
      $rules.Count | Should -Be 1
      $rules[0].IdentityReference | Should -Be $sid
      $rules[0].FileSystemRights | Should -Be 'FullControl'
      [IO.File]::WriteAllText((Join-Path $path 'fixture.txt'), 'private synthetic data')
    }
    finally { [IO.Directory]::Delete($path, $true) }
  }
}
