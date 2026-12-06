Describe 'Automation PowerShell 7.6 / .NET 10 baseline' {
    BeforeAll {
        $repoRoot = Join-Path $PSScriptRoot '..'
        $bicep = Get-Content (Join-Path $repoRoot 'infra/main.bicep') -Raw
    }

    It 'uses a distinct 7.6 runtime environment and binds the runbook to it' {
        $bicep | Should -Match "param automationRuntimeEnvironmentName string = 'PowerShell-76-Maester-300'"
        $bicep | Should -Match 'var runtimeEnvironmentName = automationRuntimeEnvironmentName'
        $bicep | Should -Match "resource runtime76 '[^']+/runtimeEnvironments@[^']+' = \{[\s\S]*?runtime: \{\s*language: 'PowerShell'\s*version: '7\.6'"
        $bicep | Should -Match 'runtimeEnvironment: runtime76\.name'
        $bicep | Should -Not -Match 'runtime74|PowerShell-74-Maester|version: ''7\.4'''
        ([regex]::Matches($bicep, 'parent: runtime76')).Count | Should -Be 8
    }

    It 'advertises the supported baseline without rewriting historical package observations' {
        $readme = Get-Content (Join-Path $repoRoot 'README.md') -Raw
        $catalog = Get-Content (Join-Path $repoRoot '.azd/catalog.json') -Raw
        $packages = Get-Content (Join-Path $repoRoot 'docs/runtime-package-pins.md') -Raw
        $readme | Should -Match 'PowerShell 7\.6 runtime'
        $catalog | Should -Match 'PowerShell 7\.6 runbook'
        $packages | Should -Match 'Versions were observed in the succeeded `PowerShell-74-Maester`'
    }
}
