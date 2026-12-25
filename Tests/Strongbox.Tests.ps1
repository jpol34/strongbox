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
            'Import-StrongboxBackup', 'Import-StrongboxSecretEnv', 'New-StrongboxPassword', 'Remove-StrongboxSecret',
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

Describe 'Get-StrongboxSecretList' {
    BeforeEach {
        $manifestPath = Join-Path $TestDrive 'manifest.json'
        @(
            [pscustomobject]@{ oldName = 'A'; newName = 'tools.Fresh'; usedBy = @('x'); purpose = 'p1'; rotationDays = 90; status = 'keep' }
            [pscustomobject]@{ oldName = 'B'; newName = 'tools.Old'; usedBy = @('y'); purpose = 'p2'; rotationDays = 30; status = 'keep' }
            [pscustomobject]@{ oldName = 'C'; newName = 'tools.Removed'; purpose = 'gone'; status = 'remove' }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath

        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $manifestPath }
        Mock -ModuleName Strongbox Get-SecretInfo {
            @(
                [pscustomobject]@{ Name = 'tools.Fresh'; Metadata = @{ LastRotated = (Get-Date).ToUniversalTime().ToString('o') } }
                [pscustomobject]@{ Name = 'tools.Old'; Metadata = @{ LastRotated = (Get-Date).AddDays(-90).ToUniversalTime().ToString('o') } }
            )
        }
    }

    It 'only lists entries with status keep/keep-unverified, never "remove"' {
        $list = Get-StrongboxSecretList
        $list.Name | Should -Not -Contain 'tools.Removed'
        $list.Count | Should -Be 2
    }

    It 'returns exactly the documented columns' {
        foreach ($entry in Get-StrongboxSecretList) {
            $entry.PSObject.Properties.Name | Should -Be @(
                'Name', 'Owner', 'Purpose', 'UsedBy', 'RotationDays', 'LastRotated', 'Scope', 'Project')
        }
    }

    It 'joins the manifest entry with the vault metadata' {
        $entry = Get-StrongboxSecretList | Where-Object Name -eq 'tools.Old'
        $entry.Owner | Should -Be 'tools'
        $entry.Purpose | Should -Be 'p2'
        $entry.RotationDays | Should -Be 30
        [datetime]$entry.LastRotated | Should -BeLessThan (Get-Date).AddDays(-89)
    }

    It 'defaults to global scope when the manifest entry has no scope' {
        $entry = Get-StrongboxSecretList | Where-Object Name -eq 'tools.Fresh'
        $entry.Scope | Should -Be 'global'
        $entry.Project | Should -BeNullOrEmpty
    }

    It 'surfaces the scope and project of a project-scoped manifest entry' {
        @(
            [pscustomobject]@{
                oldName = $null; newName = 'tools.Example'; usedBy = @('x'); purpose = 'p'; status = 'keep'
                scope = 'project'; project = 'owner/myapp'
            }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-SecretInfo {
            @([pscustomobject]@{ Name = 'tools.Example::owner/myapp'; Metadata = @{} })
        }

        $entry = Get-StrongboxSecretList
        $entry.Scope | Should -Be 'project'
        $entry.Project | Should -Be 'owner/myapp'
    }

    It 'lists a project-scoped manifest entry with no project as global, beside the others' {
        @(
            [pscustomobject]@{ oldName = $null; newName = 'tools.Bad'; usedBy = @('x'); purpose = 'p'; status = 'keep'; scope = 'project' }
            [pscustomobject]@{ oldName = $null; newName = 'tools.Good'; usedBy = @('x'); purpose = 'p'; status = 'keep' }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath

        $entries = Get-StrongboxSecretList
        $entries.Name | Sort-Object | Should -Be @('tools.Bad', 'tools.Good')
        $bad = $entries | Where-Object Name -eq 'tools.Bad'
        $bad.Scope | Should -Be 'global'
        $bad.Project | Should -BeNullOrEmpty
    }
}

Describe 'Test-Strongbox' {
    BeforeEach {
        $manifestPath = Join-Path $TestDrive 'manifest.json'
        @(
            [pscustomobject]@{ oldName = 'A'; newName = 'tools.One'; usedBy = @('x'); purpose = 'p'; status = 'keep' }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $manifestPath }
    }

    It 'passes with no drift when manifest and vault agree' {
        Mock -ModuleName Strongbox Get-SecretInfo { @([pscustomobject]@{ Name = 'tools.One' }) }
        { Test-Strongbox } | Should -Not -Throw
    }

    It 'throws when the vault has a secret missing from the manifest' {
        Mock -ModuleName Strongbox Get-SecretInfo {
            @(
                [pscustomobject]@{ Name = 'tools.One' }
                [pscustomobject]@{ Name = 'tools.Orphan' }
            )
        }
        { Test-Strongbox } | Should -Throw
    }

    It 'throws when the manifest references a secret missing from the vault' {
        Mock -ModuleName Strongbox Get-SecretInfo { @() }
        { Test-Strongbox } | Should -Throw
    }

    It 'does not collide a global and a project-scoped entry sharing the same newName' {
        $manifestPath = Join-Path $TestDrive 'manifest.json'
        @(
            [pscustomobject]@{ oldName = 'A'; newName = 'tools.Example'; purpose = 'global'; status = 'keep' }
            [pscustomobject]@{ oldName = 'B'; newName = 'tools.Example'; purpose = 'project'; status = 'keep'; scope = 'project'; project = 'owner/myapp' }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $manifestPath }
        Mock -ModuleName Strongbox Get-SecretInfo {
            @(
                [pscustomobject]@{ Name = 'tools.Example' }
                [pscustomobject]@{ Name = 'tools.Example::owner/myapp' }
            )
        }

        { Test-Strongbox } | Should -Not -Throw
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
