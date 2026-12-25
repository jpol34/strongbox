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
            'Invoke-StrongboxRun',
            'New-StrongboxPassword',
            'Protect-StrongboxText',
            'Remove-StrongboxSecret',
            'Send-StrongboxSecret',
            'Set-StrongboxNote',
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

Describe 'Export-StrongboxBackup / Import-StrongboxBackup' {
    BeforeEach {
        $manifestPath = Join-Path $TestDrive 'manifest.json'
        @(
            [pscustomobject]@{ oldName = 'A'; newName = 'tools.Example'; usedBy = @('x'); purpose = 'p'; rotationDays = 90; status = 'keep' }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $manifestPath }
        Mock -ModuleName Strongbox Get-SecretInfo {
            @([pscustomobject]@{ Name = 'tools.Example'; Metadata = @{ Owner = 'tools'; LastRotated = '2026-01-01T00:00:00Z' } })
        }
        Mock -ModuleName Strongbox Get-Secret { 'the-real-secret-value' }
    }

    It 'round-trips a secret through export + import with the correct passphrase' {
        $backupPath = Join-Path $TestDrive 'backup.json'
        $pass = ConvertTo-SecureString 'correct horse battery staple' -AsPlainText -Force

        Export-StrongboxBackup -Path $backupPath -Passphrase $pass

        $freshManifestPath = Join-Path $TestDrive 'fresh-manifest.json'
        '[]' | Set-Content -LiteralPath $freshManifestPath
        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $freshManifestPath }
        Mock -ModuleName Strongbox Get-SecretInfo { }
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }

        Import-StrongboxBackup -Path $backupPath -Passphrase $pass

        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example' -and $Secret -eq 'the-real-secret-value'
        }
        $restoredManifest = Get-Content -LiteralPath $freshManifestPath -Raw | ConvertFrom-Json
        $restoredManifest.newName | Should -Contain 'tools.Example'
    }

    It 'round-trips a project secret and a global one that share a name' {
        @(
            [pscustomobject]@{ oldName = 'A'; newName = 'tools.Example'; usedBy = @('x'); purpose = 'g'; status = 'keep' }
            [pscustomobject]@{ oldName = 'B'; newName = 'tools.Example'; usedBy = @('x'); purpose = 'p'; status = 'keep'; scope = 'project'; project = 'owner/myapp' }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-Secret { "value of $Name" }
        $backupPath = Join-Path $TestDrive 'backup-scoped.json'
        $pass = ConvertTo-SecureString 'pass' -AsPlainText -Force
        Export-StrongboxBackup -Path $backupPath -Passphrase $pass

        $freshManifestPath = Join-Path $TestDrive 'fresh-scoped.json'
        '[]' | Set-Content -LiteralPath $freshManifestPath
        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $freshManifestPath }
        Mock -ModuleName Strongbox Get-SecretInfo { }
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }
        Import-StrongboxBackup -Path $backupPath -Passphrase $pass

        foreach ($expected in 'tools.Example', 'tools.Example::owner/myapp') {
            Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -Exactly -ParameterFilter {
                $Name -eq $expected -and $Secret -eq "value of $expected"
            }
        }
        $restored = @(Get-Content -LiteralPath $freshManifestPath -Raw | ConvertFrom-Json)
        $restored.Count | Should -Be 2
        ($restored | Where-Object scope -eq 'project').project | Should -Be 'owner/myapp'
    }

    It 'warns about an entry whose value cannot be read' {
        Mock -ModuleName Strongbox Get-Secret { }
        Export-StrongboxBackup -Path (Join-Path $TestDrive 'empty.json') -Passphrase (ConvertTo-SecureString 'pass' -AsPlainText -Force) -WarningVariable warned -WarningAction SilentlyContinue
        "$warned" | Should -BeLike "*Not backed up: 'tools.Example'*"
    }

    It 'keeps a vault secret the manifest does not track unless -Force is given' {
        $backupPath = Join-Path $TestDrive 'backup-untracked.json'
        $pass = ConvertTo-SecureString 'pass' -AsPlainText -Force
        Export-StrongboxBackup -Path $backupPath -Passphrase $pass
        '[]' | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }

        Import-StrongboxBackup -Path $backupPath -Passphrase $pass
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 0
        Import-StrongboxBackup -Path $backupPath -Passphrase $pass -Force
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -Exactly
    }

    It 'marks the file as format 2, which older importers reject' {
        $backupPath = Join-Path $TestDrive 'backup-format.json'
        Export-StrongboxBackup -Path $backupPath -Passphrase (ConvertTo-SecureString 'pass' -AsPlainText -Force)
        (Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json).strongboxBackup | Should -Be 2
    }

    It 'fails to decrypt with the wrong passphrase' {
        $backupPath = Join-Path $TestDrive 'backup2.json'
        Export-StrongboxBackup -Path $backupPath -Passphrase (ConvertTo-SecureString 'right-pass' -AsPlainText -Force)

        {
            Import-StrongboxBackup -Path $backupPath -Passphrase (ConvertTo-SecureString 'wrong-pass' -AsPlainText -Force)
        } | Should -Throw
    }

    It 'skips an already-present entry unless -Force is given' {
        $backupPath = Join-Path $TestDrive 'backup3.json'
        $pass = ConvertTo-SecureString 'pw' -AsPlainText -Force
        Export-StrongboxBackup -Path $backupPath -Passphrase $pass

        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }

        # manifest already has tools.Example (set up in BeforeEach) -> should be skipped without -Force
        Import-StrongboxBackup -Path $backupPath -Passphrase $pass
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 0

        Import-StrongboxBackup -Path $backupPath -Passphrase $pass -Force
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1
    }
}
