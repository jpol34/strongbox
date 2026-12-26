#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:savedHome = $env:STRONGBOX_HOME
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1') -Force

    function New-TestRepo {
        param([string]$Json, [string]$Origin = 'https://example.invalid/acme/widgets.git')
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        git init --quiet $repo
        if ($Origin) { git -C $repo remote add origin $Origin }
        if ($Json) { [System.IO.File]::WriteAllText((Join-Path $repo 'strongbox.json'), $Json) }
        $repo
    }

    function Read-From {
        param([string]$Folder, [hashtable]$With = @{})
        Push-Location -LiteralPath $Folder
        try { InModuleScope Strongbox -Parameters @{ With = $With } { Read-StrongboxProjectFile @With } }
        finally { Pop-Location }
    }

    function Get-ReadError {
        param([string]$Json)
        $repo = New-TestRepo $Json
        try { $null = Read-From $repo } catch { return $_.Exception.Message }
        throw 'The file was accepted.'
    }

    $script:example = @'
{
  "secrets": [
    { "name": "widgets-gateway-key", "env": "GATEWAY_API_KEY", "purpose": "Calls to the gateway" },
    { "name": "POD_API_KEY", "optional": true }
  ],
  "targets": {
    "api": { "kind": "railway", "project": "p-1", "environment": "production", "service": "web", "secrets": ["GATEWAY_API_KEY"] },
    "pi": { "kind": "ssh", "host": "smallbox", "path": ".config/strongbox/example.env", "secrets": ["GATEWAY_API_KEY"] },
    "pod": { "kind": "run", "secrets": ["GATEWAY_API_KEY", "POD_API_KEY"] }
  }
}
'@
}

AfterAll {
    $env:STRONGBOX_HOME = $script:savedHome
}

Describe 'Read-StrongboxProjectFile' {
    Context 'a good file' {
        It 'returns the project, secrets and targets' {
            $file = Read-From (New-TestRepo $example)

            $file.Project | Should -BeExactly 'acme/widgets'
            $file.Secrets.Name | Should -BeExactly @('widgets-gateway-key', 'POD_API_KEY')
            $file.Secrets.Env | Should -BeExactly @('GATEWAY_API_KEY', 'POD_API_KEY')
            $file.Secrets[0].Purpose | Should -BeExactly 'Calls to the gateway'
            $file.Secrets.Optional | Should -Be @($false, $true)

            $file.Targets.Id | Should -BeExactly @('api', 'pi', 'pod')
            $file.Targets.Kind | Should -BeExactly @('railway', 'ssh', 'run')
            $file.Targets[0].Project | Should -BeExactly 'p-1'
            $file.Targets[0].Environment | Should -BeExactly 'production'
            $file.Targets[0].Service | Should -BeExactly 'web'
            $file.Targets[1].Host | Should -BeExactly 'smallbox'
            $file.Targets[1].Path | Should -BeExactly '.config/strongbox/example.env'
            $file.Targets[2].Secrets | Should -BeExactly @('GATEWAY_API_KEY', 'POD_API_KEY')
        }

        It 'accepts a name that is no variable name as declared only' {
            $file = Read-From (New-TestRepo '{ "secrets": [{ "name": "example-app-harness-api-key" }] }')
            $file.Secrets[0].Name | Should -BeExactly 'example-app-harness-api-key'
            $file.Secrets[0].Env | Should -BeNullOrEmpty
        }

        It 'keeps one-item lists as arrays' {
            $file = Read-From (New-TestRepo '{ "secrets": [{ "name": "A" }], "targets": { "t": { "kind": "run", "secrets": ["A"] } } }')
            , $file.Secrets | Should -BeOfType [array]
            , $file.Targets | Should -BeOfType [array]
            , $file.Targets[0].Secrets | Should -BeOfType [array]
            $file.Targets[0].Secrets[0] | Should -BeExactly 'A'
        }

        It 'returns empty arrays when secrets is empty and targets is left out' {
            $file = Read-From (New-TestRepo '{ "secrets": [] }')
            , $file.Secrets | Should -BeOfType [array]
            $file.Secrets.Count | Should -Be 0
            , $file.Targets | Should -BeOfType [array]
            $file.Targets.Count | Should -Be 0
        }

        It 'reads whole Unicode escapes and escaped backslashes in keys and text' {
            $file = Read-From (New-TestRepo '{ "secrets": [{ "n\u0061me": "\ud83d\uDE00 \\ud800" }] }')
            $file.Secrets[0].Name | Should -BeExactly "$([char]::ConvertFromUtf32(0x1F600)) \ud800"
        }

        It 'reads a file that starts with a byte order mark' {
            $repo = New-TestRepo
            [System.IO.File]::WriteAllText((Join-Path $repo 'strongbox.json'), $example, [System.Text.UTF8Encoding]::new($true))
            (Read-From $repo).Secrets.Count | Should -Be 2
        }
    }

    Context 'finding the file' {
        It 'returns null without an error when the repo has no file' {
            $repo = New-TestRepo
            $Error.Clear()
            Read-From $repo | Should -BeNullOrEmpty
            $Error.Count | Should -Be 0
        }

        It 'returns null without an error outside a repo' {
            $folder = (New-Item -ItemType Directory (Join-Path $TestDrive 'plain')).FullName
            $Error.Clear()
            Read-From $folder | Should -BeNullOrEmpty
            $Error.Count | Should -Be 0
        }

        It 'works from a subfolder and leaves the current folder alone' {
            $repo = New-TestRepo $example
            $sub = (New-Item -ItemType Directory (Join-Path $repo 'src' 'deep')).FullName
            Push-Location -LiteralPath $sub
            try {
                (Read-From $sub).Project | Should -BeExactly 'acme/widgets'
                $PWD.ProviderPath | Should -Be $sub
            } finally { Pop-Location }
        }

        It 'works from a git worktree, reading its own copy' {
            $repo = New-TestRepo $example
            git -C $repo add strongbox.json
            git -C $repo -c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false -c core.hooksPath=none commit --quiet -m first
            $tree = "$repo-tree"
            git -C $repo worktree add --quiet $tree -b side 2>$null
            [System.IO.File]::WriteAllText((Join-Path $tree 'strongbox.json'), '{ "secrets": [{ "name": "ONLY_HERE" }] }')

            $file = Read-From $tree
            $file.Project | Should -BeExactly 'acme/widgets'
            $file.Secrets.Name | Should -BeExactly 'ONLY_HERE'
        }

        It 'takes a file or a folder as -Path, with the project it belongs to' {
            $repo = New-TestRepo $example
            foreach ($path in $repo, (Join-Path $repo 'strongbox.json')) {
                $file = Read-From $TestDrive @{ Path = $path }
                $file.Project | Should -BeExactly 'acme/widgets'
                $file.Secrets.Count | Should -Be 2
            }
            Read-From $TestDrive @{ Path = (Join-Path $repo 'none.json') } | Should -BeNullOrEmpty
        }
    }

    Context 'a bad file' {
        It 'refuses <Case> at <Place>' -ForEach @(
            @{ Case = 'a root that is a list'; Place = 'top level'; Json = '[]' }
            @{ Case = 'an unknown top-level key'; Place = 'top level, key 1'; Json = '{ "secrets": [], "secret": [] }' }
            @{ Case = 'missing secrets'; Place = 'secrets'; Json = '{}' }
            @{ Case = 'secrets as an object'; Place = 'secrets'; Json = '{ "secrets": {} }' }
            @{ Case = 'a secret that is text'; Place = 'secrets[0]'; Json = '{ "secrets": ["PASTED"] }' }
            @{ Case = 'a pasted value key'; Place = 'secrets[0], key 1'; Json = '{ "secrets": [{ "name": "A", "value": "PASTED" }] }' }
            @{ Case = 'a key in the wrong case'; Place = 'secrets[0], key 1'; Json = '{ "secrets": [{ "name": "A", "Env": "PASTED" }] }' }
            @{ Case = 'a repeated key'; Place = 'secrets[0], key 1'; Json = '{ "secrets": [{ "name": "PASTED", "name": "A" }] }' }
            @{ Case = 'a missing name'; Place = 'secrets[0].name'; Json = '{ "secrets": [{ "env": "A" }] }' }
            @{ Case = 'a blank name'; Place = 'secrets[0].name'; Json = '{ "secrets": [{ "name": " " }] }' }
            @{ Case = 'an env that is no variable name'; Place = 'secrets[0].env'; Json = '{ "secrets": [{ "name": "A", "env": "PASTED-1" }] }' }
            @{ Case = 'an env ending in a line break'; Place = 'secrets[0].env'; Json = '{ "secrets": [{ "name": "A", "env": "PASTED\n" }] }' }
            @{ Case = 'a purpose that is a number'; Place = 'secrets[0].purpose'; Json = '{ "secrets": [{ "name": "A", "purpose": 12 }] }' }
            @{ Case = 'optional as text'; Place = 'secrets[0].optional'; Json = '{ "secrets": [{ "name": "A", "optional": "PASTED" }] }' }
            @{ Case = 'a duplicate env'; Place = 'secrets[1].env'; Json = '{ "secrets": [{ "name": "a-b", "env": "PASTED" }, { "name": "c-d", "env": "PASTED" }] }' }
            @{ Case = 'an env that repeats a defaulted one in another case'; Place = 'secrets[1].env'; Json = '{ "secrets": [{ "name": "PASTED" }, { "name": "c-d", "env": "pasted" }] }' }
            @{ Case = 'targets as a list'; Place = 'targets'; Json = '{ "secrets": [], "targets": [] }' }
            @{ Case = 'a target that is text'; Place = 'targets[0]'; Json = '{ "secrets": [], "targets": { "t": "PASTED" } }' }
            @{ Case = 'target ids that differ only in case'; Place = 'targets[1]'; Json = '{ "secrets": [], "targets": { "t": { "kind": "run", "secrets": [] }, "T": { "kind": "run", "secrets": [] } } }' }
            @{ Case = 'an unknown kind'; Place = 'targets[0].kind'; Json = '{ "secrets": [], "targets": { "t": { "kind": "PASTED", "secrets": [] } } }' }
            @{ Case = 'a missing kind'; Place = 'targets[0].kind'; Json = '{ "secrets": [], "targets": { "t": { "secrets": [] } } }' }
            @{ Case = 'a target without secrets'; Place = 'targets[0].secrets'; Json = '{ "secrets": [], "targets": { "t": { "kind": "run" } } }' }
            @{ Case = 'an unknown target key'; Place = 'targets[0], key 2'; Json = '{ "secrets": [], "targets": { "t": { "kind": "run", "secrets": [], "value": "PASTED" } } }' }
            @{ Case = 'a key of another kind'; Place = 'targets[0], key 2'; Json = '{ "secrets": [], "targets": { "t": { "kind": "run", "secrets": [], "host": "PASTED" } } }' }
            @{ Case = 'a railway target without a service'; Place = 'targets[0].service'; Json = '{ "secrets": [], "targets": { "t": { "kind": "railway", "project": "p", "environment": "e", "secrets": [] } } }' }
            @{ Case = 'an undeclared env'; Place = 'targets[0].secrets[1]'; Json = '{ "secrets": [{ "name": "A" }], "targets": { "t": { "kind": "run", "secrets": ["A", "PASTED"] } } }' }
            @{ Case = 'a declared-only name in a target'; Place = 'targets[0].secrets[0]'; Json = '{ "secrets": [{ "name": "PASTED-1" }], "targets": { "t": { "kind": "run", "secrets": ["PASTED-1"] } } }' }
            @{ Case = 'an env listed twice in a target'; Place = 'targets[0].secrets[1]'; Json = '{ "secrets": [{ "name": "PASTED" }], "targets": { "t": { "kind": "run", "secrets": ["PASTED", "PASTED"] } } }' }
            @{ Case = 'a listed env that is a number'; Place = 'targets[0].secrets[0]'; Json = '{ "secrets": [], "targets": { "t": { "kind": "run", "secrets": [12] } } }' }
        ) {
            $message = Get-ReadError $Json
            $message | Should -Match ([regex]::Escape("`n  ${Place}: "))
            $message | Should -Not -Match 'PASTED'
            ($message -split "`n").Count | Should -Be 2 -Because 'there is one problem'
        }

        It 'refuses the ssh path <Path>' -ForEach @(
            '/etc/PASTED', '\\PASTED', 'C:/PASTED', 'C:PASTED', '~/PASTED', '../PASTED', 'PASTED/../../x', 'PASTED\\..\\x', 'PASTED/..' | ForEach-Object { @{ Path = $_ } }
        ) {
            $message = Get-ReadError ('{ "secrets": [], "targets": { "t": { "kind": "ssh", "host": "h", "path": "' + $Path + '", "secrets": [] } } }')
            $message | Should -Match 'targets\[0]\.path: '
            $message | Should -Not -Match 'PASTED'
        }

        It 'lists every problem in one error' {
            $message = Get-ReadError @'
{
  "secrets": [{ "name": "A", "value": "PASTED" }, { "name": "b", "env": "A" }],
  "targets": {
    "x": { "kind": "ftp", "secrets": ["NOPE"] },
    "y": { "kind": "ssh", "host": "h", "path": "/abs", "secrets": [] }
  }
}
'@
            foreach ($place in 'secrets[0], key 1', 'secrets[1].env', 'targets[0].kind', 'targets[0].secrets[0]', 'targets[1].path') {
                $message | Should -Match ([regex]::Escape("${place}: "))
            }
        }

        It 'never repeats <Case>' -ForEach @(
            @{ Case = 'a top-level key'; Place = 'top level, key 1'; Json = '{ "secrets": [], "PASTED": "A" }' }
            @{ Case = 'a key of a secret'; Place = 'secrets[0], key 0'; Json = '{ "secrets": [{ "PASTED": "A", "name": "A" }] }' }
            @{ Case = 'a repeated unknown key'; Place = 'secrets[0], key 2'; Json = '{ "secrets": [{ "name": "A", "PASTED": 1, "PASTED": 2 }] }' }
            @{ Case = 'a key of a target'; Place = 'targets[0], key 2'; Json = '{ "secrets": [], "targets": { "t": { "kind": "run", "secrets": [], "PASTED": "A" } } }' }
            @{ Case = 'a key of a target of unknown kind'; Place = 'targets[0], key 2'; Json = '{ "secrets": [], "targets": { "t": { "kind": "PASTED", "secrets": [], "PASTED": "A" } } }' }
            @{ Case = 'the id of an empty target'; Place = 'targets[0].kind'; Json = '{ "secrets": [], "targets": { "PASTED": {} } }' }
            @{ Case = 'the id of a target that is text'; Place = 'targets[0]'; Json = '{ "secrets": [], "targets": { "PASTED": "PASTED" } }' }
            @{ Case = 'the id of a target with bad fields'; Place = 'targets[0].path'; Json = '{ "secrets": [], "targets": { "PASTED": { "kind": "ssh", "host": "-PASTED", "path": "/PASTED", "secrets": ["PASTED"] } } }' }
            @{ Case = 'a target id that appears twice'; Place = 'targets[1]'; Json = '{ "secrets": [], "targets": { "PASTED": { "kind": "run", "secrets": [] }, "pasted": { "kind": "run", "secrets": [] } } }' }
        ) {
            $Error.Clear()
            $message = Get-ReadError $Json
            $message | Should -Match ([regex]::Escape("`n  ${Place}: "))
            $message | Should -Not -Match 'PASTED'
            ($Error | ForEach-Object { $_ | Format-List * -Force | Out-String }) -join '' | Should -Not -Match 'PASTED'
        }

        It 'says where counting starts, and which keys are allowed beside an unknown or repeated one' {
            $message = Get-ReadError '{ "secrets": [{ "name": "A", "name": "B", "value": "PASTED" }] }'
            $message | Should -Match 'positions count from 0'
            foreach ($key in 1, 2) {
                $message | Should -Match "secrets\[0], key ${key}: .*allowed here: name, env, purpose, optional"
            }
        }

        It 'lists a broken Unicode escape in <Case> with the other problems' -ForEach @(
            @{ Case = 'a name'; Place = 'secrets[0].name'; Json = '{ "secrets": [{ "name": "PASTED\ud800" }], "bad": 1 }' }
            @{ Case = 'an env, after an escaped backslash'; Place = 'secrets[0].env'; Json = '{ "secrets": [{ "name": "A", "env": "PASTED\\\udc00" }], "bad": 1 }' }
            @{ Case = 'a top-level key'; Place = 'top level, key 1'; Json = '{ "secrets": [], "PASTED\ud800": 1, "bad": 1 }' }
            @{ Case = 'a key of a secret'; Place = 'secrets[0], key 1'; Json = '{ "secrets": [{ "name": "A", "PASTED\ud800": 1 }], "bad": 1 }' }
            @{ Case = 'a target id'; Place = 'targets[0]'; Json = '{ "secrets": [], "targets": { "PASTED\ud800": { "kind": "run", "secrets": [] } }, "bad": 1 }' }
            @{ Case = 'a key of a target'; Place = 'targets[0], key 0'; Json = '{ "secrets": [], "targets": { "t": { "PASTED\ud800": 1, "kind": "run", "secrets": [] } }, "bad": 1 }' }
            @{ Case = 'a kind'; Place = 'targets[0].kind'; Json = '{ "secrets": [], "targets": { "t": { "kind": "PASTED\ud800", "secrets": [] } }, "bad": 1 }' }
            @{ Case = 'a host'; Place = 'targets[0].host'; Json = '{ "secrets": [], "targets": { "t": { "kind": "ssh", "host": "PASTED\ud800\u0041", "path": "p", "secrets": [] } }, "bad": 1 }' }
            @{ Case = 'a listed env'; Place = 'targets[0].secrets[0]'; Json = '{ "secrets": [], "targets": { "t": { "kind": "run", "secrets": ["PASTED\ud800"] } }, "bad": 1 }' }
        ) {
            $Error.Clear()
            $message = Get-ReadError $Json
            $message | Should -Match ([regex]::Escape("`n  ${Place}: "))
            $message | Should -Match "`n  top level, key \d: "
            ($message -split "`n").Count | Should -Be 3 -Because 'there are two problems'
            $message | Should -Not -Match 'PASTED'
            ($Error | ForEach-Object { $_ | Format-List * -Force | Out-String }) -join '' | Should -Not -Match 'PASTED|GetString|UTF-16'
        }

        It 'gives the line of bad JSON and none of its text' -ForEach @(
            @{ Json = "{`n  `"secrets`": [tPASTED]`n}" }
            @{ Json = "{`n  // PASTED`n  `"secrets`": [] }" }
            @{ Json = "{`n  `"secrets`": [] } PASTED" }
        ) {
            $Error.Clear()
            $message = Get-ReadError $Json
            $message | Should -Match 'line 2'
            $message | Should -Not -Match 'PASTED'
            ($Error | ForEach-Object { $_ | Format-List * -Force | Out-String }) -join '' | Should -Not -Match "'tPASTED|invalid JSON literal|invalid start"
        }

        It 'refuses an empty file' {
            $repo = New-TestRepo
            [System.IO.File]::WriteAllText((Join-Path $repo 'strongbox.json'), '')
            { Read-From $repo } | Should -Throw '*not valid JSON*'
        }
    }

    It 'refuses a target <Key> that a tool would read as an option, or that holds a control character' -ForEach @(
        'host', 'path', 'project', 'environment', 'service' | ForEach-Object { @{ Key = $_ } }
    ) {
        $keys = $Key -in 'host', 'path' ? @('ssh', 'host', 'path') : @('railway', 'project', 'environment', 'service')
        foreach ($bad in '-oPASTED', ' -PASTED', 'a\nPASTED') {
            $rest = $keys[1..9] | ForEach-Object { '"{0}": "{1}"' -f $_, ($_ -eq $Key ? $bad : 'fine-name') }
            $message = Get-ReadError ('{ "secrets": [], "targets": { "t": { "kind": "' + $keys[0] + '", "secrets": [], ' + ($rest -join ', ') + ' } } }')
            $message | Should -Match "targets\[0]\.${Key}: must not start with a dash"
            $message | Should -Not -Match 'PASTED'
        }
    }
}
