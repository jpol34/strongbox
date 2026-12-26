#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1'
    Import-Module $modulePath -Force

    # Every test mocks Assert-StrongboxVault as a no-op, Get-SecretInfo as an empty vault, and Get-StrongboxManifestPath to point at
    # a per-test fixture in TestDrive - nothing here ever touches a real vault or manifest.json.
    Mock -ModuleName Strongbox Assert-StrongboxVault { }
    Mock -ModuleName Strongbox Get-SecretInfo { }
}

Describe 'Module and CLI surface' {
    It 'exports exactly the documented functions' {
        (Get-Command -Module Strongbox -CommandType Function).Name | Sort-Object | Should -Be @(
            'Export-StrongboxBackup', 'Get-StrongboxSecret', 'Get-StrongboxSecretHeaders', 'Get-StrongboxSecretList', 'Get-StrongboxSentList',
            'Import-StrongboxBackup', 'Import-StrongboxSecretEnv',
            'Invoke-StrongboxBackup', 'Invoke-StrongboxRun',
            'New-StrongboxPageToken', 'New-StrongboxPassword', 'New-StrongboxRecoveryKey',
            'Protect-StrongboxText',
            'Receive-StrongboxBackup',
            'Remove-StrongboxSecret',
            'Send-StrongboxSecret',
            'Set-StrongboxBackupHost', 'Set-StrongboxNote',
            'Set-StrongboxSecret', 'Show-StrongboxSecret', 'Test-Strongbox', 'Test-StrongboxSecret')
    }

    It 'dispatches exactly the documented CLI commands' {
        # Read from the syntax tree, because running a CLI command would reach the real vault.
        $cliPath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'bin' 'strongbox.ps1')).Path
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($cliPath, [ref]$null, [ref]$null)
        $dispatch = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.SwitchStatementAst] }
        $names = $dispatch.Clauses.Item1 | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] }
        $names.Value | Should -Be @('list', 'check', 'get', 'set', 'generate', 'remove', 'reveal', 'backup', 'serve')
    }
}

Describe 'Resolve-StrongboxSecretStoreName' {
    It 'returns the name unchanged for global scope' {
        InModuleScope Strongbox {
            Resolve-StrongboxSecretStoreName -Name 'tools.Example' -Scope 'global' | Should -Be 'tools.Example'
        }
    }

    It 'joins name and project with :: for project scope' {
        InModuleScope Strongbox {
            Resolve-StrongboxSecretStoreName -Name 'tools.Example' -Scope 'project' -Project 'owner/myapp' |
                Should -Be 'tools.Example::owner/myapp'
        }
    }

    It 'throws for project scope without a project' {
        InModuleScope Strongbox {
            { Resolve-StrongboxSecretStoreName -Name 'tools.Example' -Scope 'project' } | Should -Throw
        }
    }
}
