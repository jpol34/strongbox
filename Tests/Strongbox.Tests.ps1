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
            'Set-StrongboxSecret', 'Test-Strongbox')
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

Describe 'Get-StrongboxSecret' {
    It 'returns the plaintext value on success' {
        Mock -ModuleName Strongbox Get-Secret { 'super-secret-value' }
        Get-StrongboxSecret -Name 'tools.Example' | Should -Be 'super-secret-value'
    }

    It 'throws when the secret is missing and -Optional is not set' {
        Mock -ModuleName Strongbox Get-Secret { throw 'not found' }
        { Get-StrongboxSecret -Name 'tools.Missing' } | Should -Throw
    }

    It 'returns $null when the secret is missing and -Optional is set' {
        Mock -ModuleName Strongbox Get-Secret { throw 'not found' }
        Get-StrongboxSecret -Name 'tools.Missing' -Optional | Should -BeNullOrEmpty
    }

    It 'treats an empty string value the same as missing' {
        Mock -ModuleName Strongbox Get-Secret { '' }
        Get-StrongboxSecret -Name 'tools.Empty' -Optional | Should -BeNullOrEmpty
    }
}

Describe 'Set-StrongboxSecret' {
    It 'writes the value and stamps LastRotated metadata' {
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }

        Set-StrongboxSecret -Name 'tools.Example' -Value 'abc'

        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example' -and $Secret -eq 'abc'
        }
        Should -Invoke -ModuleName Strongbox Set-SecretInfo -Times 1 -ParameterFilter {
            $Metadata.ContainsKey('LastRotated')
        }
    }

    It 'includes Owner and RotationDays in metadata when supplied' {
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }

        Set-StrongboxSecret -Name 'tools.Example' -Value 'abc' -Owner 'tools' -RotationDays 90

        Should -Invoke -ModuleName Strongbox Set-SecretInfo -Times 1 -ParameterFilter {
            $Metadata.Owner -eq 'tools' -and $Metadata.RotationDays -eq 90
        }
    }
}

Describe 'New-StrongboxPassword' {
    BeforeEach {
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }
        Mock -ModuleName Strongbox Get-SecretInfo { }
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { $null }
        $manifestPath = Join-Path $TestDrive 'generate-manifest.json'
        '[]' | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $manifestPath }
    }

    It 'adds a new name to the manifest once, with its rotation policy' {
        New-StrongboxPassword -Name 'tools.Example' -RotationDays 90
        New-StrongboxPassword -Name 'tools.Example' -RotationDays 30
        $entries = @(Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json)
        $entries.Count | Should -Be 1
        $entries[0].newName | Should -Be 'tools.Example'
        $entries[0].rotationDays | Should -Be 30
    }

    It 'stores a password for a project entry that has no value in the vault' {
        '[{"newName":"tools.Example","status":"keep","scope":"project","project":"owner/myapp","synced":true}]' | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { 'owner/myapp' }
        New-StrongboxPassword -Name 'tools.Example'
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -Exactly -ParameterFilter { $Name -eq 'tools.Example' }
    }

    It 'stores a password, without a warning, for a global entry that has no value in the vault' {
        '[{"newName":"tools.Example","status":"keep","synced":true,"syncVersion":3}]' | Set-Content -LiteralPath $manifestPath
        New-StrongboxPassword -Name 'tools.Example' -WarningVariable warned -WarningAction SilentlyContinue
        $warned | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -Exactly
    }

    It 'prefers the manifest rotation policy to vault metadata, and revives a retired entry' {
        '[{"newName":"tools.Example","status":"remove","rotationDays":30}]' | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-SecretInfo { [pscustomobject]@{ Name = 'tools.Example'; Metadata = @{ RotationDays = 90 } } }
        New-StrongboxPassword -Name 'tools.Example' -Force
        $entry = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $entry.rotationDays | Should -Be 30
        $entry.status | Should -Be 'keep'
    }

    It 'does not touch the vault when the manifest cannot be written' {
        Mock -ModuleName Strongbox Set-Content { throw 'manifest locked' }
        { New-StrongboxPassword -Name 'tools.Example' } | Should -Throw '*manifest locked*'
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 0
    }

    It 'refuses a global password that a project entry would hide' {
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { 'owner/myapp' }
        Mock -ModuleName Strongbox Get-SecretInfo { [pscustomobject]@{ Name = 'tools.Example::owner/myapp' } }
        { New-StrongboxPassword -Name 'tools.Example' } | Should -Throw '*would hide*'
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 0
    }

    It 'keeps the stored owner and rotation policy when replacing' {
        Mock -ModuleName Strongbox Get-SecretInfo { [pscustomobject]@{ Name = 'tools.Example'; Metadata = @{ Owner = 'me'; RotationDays = 90 } } }
        New-StrongboxPassword -Name 'tools.Example' -Force
        Should -Invoke -ModuleName Strongbox Set-SecretInfo -Times 1 -Exactly -ParameterFilter {
            $Metadata.Owner -eq 'me' -and $Metadata.RotationDays -eq 90
        }
    }

    It 'makes vault write errors terminating and leaves the name tracked' {
        Mock -ModuleName Strongbox Set-Secret { throw 'store rejected the write' } -ParameterFilter { $PesterBoundParameters.ErrorAction -eq 'Stop' }
        { New-StrongboxPassword -Name 'tools.Example' } | Should -Throw '*store rejected*'
        @(Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json).Count | Should -Be 1
    }

    It 'stores a password of the requested length and returns nothing' {
        New-StrongboxPassword -Name 'tools.Example' -Length 32 | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'tools.Example' -and $Secret.Length -eq 32
        }
    }

    It 'refuses to replace an existing secret without -Force' {
        Mock -ModuleName Strongbox Get-SecretInfo { [pscustomobject]@{ Name = 'tools.Example' } }
        { New-StrongboxPassword -Name 'tools.Example' } | Should -Throw '*already exists*'
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 0
    }

    It 'replaces an existing secret with -Force' {
        Mock -ModuleName Strongbox Get-SecretInfo { [pscustomobject]@{ Name = 'tools.Example' } }
        New-StrongboxPassword -Name 'tools.Example' -Force
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -Exactly
    }

    It 'stores nothing when the vault cannot be listed' {
        Mock -ModuleName Strongbox Get-SecretInfo { throw 'vault locked' }
        { New-StrongboxPassword -Name 'tools.Example' } | Should -Throw '*vault locked*'
        Should -Invoke -ModuleName Strongbox Set-Secret -Times 0
    }

    It 'always includes every character class, even at the minimum length' {
        InModuleScope Strongbox {
            $values = 1..200 | ForEach-Object { New-StrongboxRandomString -Length 12 }
            $values | ForEach-Object {
                $_.Length | Should -Be 12
                $_ | Should -MatchExactly '[a-z]'
                $_ | Should -MatchExactly '[A-Z]'
                $_ | Should -MatchExactly '[2-9]'
                $_ | Should -MatchExactly '[^a-zA-Z0-9]'
            }
            ($values | Select-Object -Unique).Count | Should -Be 200
        }
    }
}

Describe 'Remove-StrongboxSecret' {
    It 'calls Remove-Secret with the given name' {
        Mock -ModuleName Strongbox Remove-Secret { }
        Remove-StrongboxSecret -Name 'tools.Example'
        Should -Invoke -ModuleName Strongbox Remove-Secret -Times 1 -ParameterFilter { $Name -eq 'tools.Example' }
    }
}

Describe 'Project scope resolution and shadowing' {
    BeforeEach {
        $manifestPath = Join-Path $TestDrive 'manifest.json'
        @(
            [pscustomobject]@{ oldName = 'A'; newName = 'tools.Example'; purpose = 'global one'; status = 'keep' }
            [pscustomobject]@{ oldName = 'B'; newName = 'tools.Example'; purpose = 'project one'; status = 'keep'; scope = 'project'; project = 'owner/myapp' }
        ) | ConvertTo-Json | Set-Content -LiteralPath $manifestPath
        Mock -ModuleName Strongbox Get-StrongboxManifestPath { $manifestPath }
        Mock -ModuleName Strongbox Get-SecretInfo { [pscustomobject]@{ Name = 'tools.Example::owner/myapp' } } -ParameterFilter {
            $Name -eq 'tools.Example::owner/myapp'
        }
    }

    It 'Get-StrongboxSecret reads the project-scoped internal name when inside that project' {
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { 'owner/myapp' }
        Mock -ModuleName Strongbox Get-Secret { 'project-value' }

        Get-StrongboxSecret -Name 'tools.Example' | Should -Be 'project-value'
        Should -Invoke -ModuleName Strongbox Get-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example::owner/myapp'
        }
    }

    It 'Get-StrongboxSecret falls back to the global entry outside that project' {
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { $null }
        Mock -ModuleName Strongbox Get-Secret { 'global-value' }

        Get-StrongboxSecret -Name 'tools.Example' | Should -Be 'global-value'
        Should -Invoke -ModuleName Strongbox Get-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example'
        }
    }

    It 'Get-StrongboxSecret falls back to the global entry inside a different project' {
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { 'owner/otherapp' }
        Mock -ModuleName Strongbox Get-Secret { 'global-value' }

        Get-StrongboxSecret -Name 'tools.Example' | Should -Be 'global-value'
        Should -Invoke -ModuleName Strongbox Get-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example'
        }
    }

    It 'Remove-StrongboxSecret removes the project-scoped internal name when inside that project' {
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { 'owner/myapp' }
        Mock -ModuleName Strongbox Remove-Secret { }

        Remove-StrongboxSecret -Name 'tools.Example'
        Should -Invoke -ModuleName Strongbox Remove-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example::owner/myapp'
        }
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

Describe 'Set-StrongboxSecret project scope' {
    It 'writes under the project-scoped internal name when -Scope Project is given' {
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }

        Set-StrongboxSecret -Name 'tools.Example' -Value 'abc' -Scope Project -Project 'owner/myapp'

        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example::owner/myapp' -and $Secret -eq 'abc'
        }
    }

    It 'infers the project from the current repo when -Project is not given' {
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { 'owner/myapp' }

        Set-StrongboxSecret -Name 'tools.Example' -Value 'abc' -Scope Project

        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example::owner/myapp'
        }
    }

    It 'throws when -Scope Project is given outside any repo and without -Project' {
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { $null }

        { Set-StrongboxSecret -Name 'tools.Example' -Value 'abc' -Scope Project } | Should -Throw
    }

    It 'defaults to global scope, unchanged from prior behavior, when -Scope is not given' {
        Mock -ModuleName Strongbox Set-Secret { }
        Mock -ModuleName Strongbox Set-SecretInfo { }

        Set-StrongboxSecret -Name 'tools.Example' -Value 'abc'

        Should -Invoke -ModuleName Strongbox Set-Secret -Times 1 -ParameterFilter {
            $Name -eq 'tools.Example' -and $Secret -eq 'abc'
        }
    }
}

Describe 'Import-StrongboxSecretEnv' {
    It 'sets one process environment variable per map entry' {
        Mock -ModuleName Strongbox Get-Secret { 'value-for-' + $Name }

        Import-StrongboxSecretEnv -Map @{ MY_VAR = 'tools.Example' }

        [System.Environment]::GetEnvironmentVariable('MY_VAR', 'Process') | Should -Be 'value-for-tools.Example'
    }
}

Describe 'Get-StrongboxSecretHeaders' {
    It 'emits a JSON object with the prefixed value under the given header name' {
        Mock -ModuleName Strongbox Get-Secret { 'tok123' }
        $json = Get-StrongboxSecretHeaders -Name 'tools.GitHub_Pat' -Header 'Authorization' -Prefix 'Bearer '
        ($json | ConvertFrom-Json).Authorization | Should -Be 'Bearer tok123'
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
