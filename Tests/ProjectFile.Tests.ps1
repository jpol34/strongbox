#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $savedHome = $env:STRONGBOX_HOME
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1') -Force

    function New-TestRepo {
        param([string] $Json, [string] $Origin = 'https://example.invalid/acme/widgets.git')
        $repo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        git init --quiet $repo
        if ($Origin) { git -C $repo remote add origin $Origin }
        if ($Json) { [System.IO.File]::WriteAllText((Join-Path $repo 'strongbox.json'), $Json) }
        $repo
    }

    function Read-From {
        param([string] $Folder, [hashtable] $With = @{})
        Push-Location -LiteralPath $Folder
        try { InModuleScope Strongbox -Parameters @{ With = $With } { param($With) Read-StrongboxProjectFile @With } }
        finally { Pop-Location }
    }

    function Get-ReadError {
        param([string] $Json)
        $repo = New-TestRepo $Json
        try { $null = Read-From $repo } catch { return $_.Exception.Message }
        throw 'The file was accepted.'
    }

    function Get-ErrorText { ($Error | ForEach-Object { $_ | Format-List * -Force | Out-String }) -join '' }

    $example = @'
{
  "secrets": [
    { "name": "widgets-gateway-key", "env": "GATEWAY_KEY", "purpose": "Calls to the gateway" },
    { "name": "POD_KEY", "optional": true }
  ],
  "targets": {
    "pod": { "kind": "run", "secrets": ["GATEWAY_KEY", "POD_KEY"] }
  }
}
'@
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
}

Describe 'Read-StrongboxProjectFile' {
    Context 'a good file' {
        It 'returns the project and its secrets, and nothing of the targets' {
            $file = Read-From (New-TestRepo $example)

            $file.PSObject.Properties.Name | Should -BeExactly @('Project', 'Secrets')
            $file.Project | Should -BeExactly 'acme/widgets'
            $file.Secrets[0].PSObject.Properties.Name | Should -BeExactly @('Name', 'Env', 'Purpose', 'Optional')
            $file.Secrets.Name | Should -BeExactly @('widgets-gateway-key', 'POD_KEY')
            $file.Secrets.Env | Should -BeExactly @('GATEWAY_KEY', 'POD_KEY')
            $file.Secrets[0].Purpose | Should -BeExactly 'Calls to the gateway'
            $file.Secrets[1].Purpose | Should -BeNullOrEmpty
            $file.Secrets.Optional | Should -Be @($false, $true)
        }

        It 'accepts a name that is no variable name as declared only' {
            $file = Read-From (New-TestRepo '{ "secrets": [{ "name": "example-app-gadget-key" }] }')
            $file.Secrets[0].Name | Should -BeExactly 'example-app-gadget-key'
            $file.Secrets[0].Env | Should -BeNullOrEmpty
        }

        It 'keeps a list of one as an array' {
            $file = Read-From (New-TestRepo '{ "secrets": [{ "name": "A" }] }')
            , $file.Secrets | Should -BeOfType [array]
            $file.Secrets.Count | Should -Be 1
        }

        It 'returns an empty array when secrets is empty' {
            $file = Read-From (New-TestRepo '{ "secrets": [] }')
            , $file.Secrets | Should -BeOfType [array]
            $file.Secrets.Count | Should -Be 0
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

        It 'ignores targets that hold <Case>' -ForEach @(
            @{ Case = 'nothing'; Targets = '{}' }
            @{ Case = 'a list'; Targets = '[1, "x"]' }
            @{ Case = 'null'; Targets = 'null' }
            @{ Case = 'an unknown kind and a secret that is not declared'; Targets = '{ "t": { "kind": "other", "secrets": ["NOPE"] } }' }
            @{ Case = 'the same key twice'; Targets = '{ "t": {}, "t": {} }' }
            @{ Case = 'a broken Unicode escape'; Targets = '{ "x\ud800": "\ud800" }' }
        ) {
            $Error.Clear()
            $file = Read-From (New-TestRepo ('{ "targets": ' + $Targets + ', "secrets": [{ "name": "A" }] }'))
            $file.Secrets.Name | Should -BeExactly 'A'
            $Error.Count | Should -Be 0
        }
    }

    Context 'the shapes of files that projects hold' {
        # An empty text in Env stands for a secret that is declared only.
        It 'reads <Case>' -ForEach @(
            @{
                Case     = 'six variables for a hosted service and a machine'
                Env      = 'DB_LOGIN', 'DB_PASS', 'INTAKE_KEY', 'INTAKE_SENDER_KEY', 'PAGES_PASS', 'PAGES_COOKIE_KEY'
                Optional = 0
                Json     = @'
{
  "secrets": [
    { "name": "DB_LOGIN", "purpose": "Made-up purpose 1" },
    { "name": "DB_PASS", "purpose": "Made-up purpose 2" },
    { "name": "INTAKE_KEY", "purpose": "Made-up purpose 3" },
    { "name": "INTAKE_SENDER_KEY", "purpose": "Made-up purpose 4" },
    { "name": "PAGES_PASS", "purpose": "Made-up purpose 5" },
    { "name": "PAGES_COOKIE_KEY", "purpose": "Made-up purpose 6" }
  ],
  "targets": {
    "railway": {
      "kind": "railway",
      "project": "00000000-0000-4000-8000-000000000001",
      "environment": "production",
      "service": "intake-api",
      "secrets": ["INTAKE_KEY", "INTAKE_SENDER_KEY", "PAGES_PASS", "PAGES_COOKIE_KEY"]
    },
    "box": {
      "kind": "ssh",
      "host": "smallbox",
      "path": ".config/strongbox/example.env",
      "secrets": [
        "DB_LOGIN",
        "DB_PASS",
        "INTAKE_KEY",
        "INTAKE_SENDER_KEY",
        "PAGES_PASS",
        "PAGES_COOKIE_KEY"
      ]
    }
  }
}
'@
            }
            @{
                Case     = 'optional names with dots, dashes and underscores, without targets'
                Env      = '', '', '', 'READER_KEY'
                Optional = 4
                Json     = @'
{
  "secrets": [
    { "name": "tools.forge.token", "purpose": "Made-up purpose 7", "optional": true },
    { "name": "tools.example-app.database-url", "purpose": "Made-up purpose 8", "optional": true },
    { "name": "caller-private-tool-key", "purpose": "Made-up purpose 9", "optional": true },
    { "name": "READER_KEY", "purpose": "Made-up purpose 10", "optional": true }
  ]
}
'@
            }
            @{
                Case     = 'one variable'
                Env      = , 'POD_KEY'
                Optional = 0
                Json     = @'
{
  "secrets": [
    { "name": "POD_KEY", "purpose": "Made-up purpose 11" }
  ]
}
'@
            }
            @{
                Case     = 'a name with its project between two variables'
                Env      = 'MODEL_KEY', 'SORTER_KEY', 'POD_KEY'
                Optional = 0
                Json     = @'
{
  "secrets": [
    { "name": "MODEL_KEY", "purpose": "Made-up purpose 12" },
    {
      "name": "SORTER_KEY::acme/live-text-example",
      "env": "SORTER_KEY",
      "purpose": "Made-up purpose 13"
    },
    { "name": "POD_KEY", "purpose": "Made-up purpose 14" }
  ],
  "targets": {
    "site": {
      "kind": "railway",
      "project": "00000000-0000-4000-8000-000000000002",
      "environment": "production",
      "service": "site",
      "secrets": ["SORTER_KEY"]
    }
  }
}
'@
            }
            @{
                Case     = 'two declared-only names and one with its own variable'
                Env      = '', '', 'ALERTS_KEY'
                Optional = 0
                Json     = @'
{
  "secrets": [
    { "name": "example-app-gadget-number", "purpose": "Made-up purpose 15" },
    { "name": "example-app-gadget-key", "purpose": "Made-up purpose 16" },
    {
      "name": "alerts-example-app-key",
      "env": "ALERTS_KEY",
      "purpose": "Made-up purpose 17"
    }
  ],
  "targets": {
    "copy-alerts": { "kind": "run", "secrets": ["ALERTS_KEY"] }
  }
}
'@
            }
            @{
                Case     = 'six declared-only names, the first one optional'
                Env      = '', '', '', '', '', ''
                Optional = 1
                Json     = @'
{
  "secrets": [
    {
      "name": "example-app-gadget-key",
      "purpose": "Made-up purpose 18",
      "optional": true
    },
    { "name": "example-app-widget-account-id", "purpose": "Made-up purpose 19" },
    {
      "name": "example-app-widget-account-key",
      "purpose": "Made-up purpose 20"
    },
    { "name": "example-app-widget-from-number", "purpose": "Made-up purpose 21" },
    { "name": "example-app-public-address", "purpose": "Made-up purpose 22" },
    { "name": "example-app-gadget-number", "purpose": "Made-up purpose 23" }
  ]
}
'@
            }
            @{
                Case     = 'seven names in mixed case after a dot, six of them optional'
                Env      = '', '', '', '', '', '', ''
                Optional = 6
                Json     = @'
{
  "secrets": [
    { "name": "private.ExampleDbKey", "purpose": "Made-up purpose 24" },
    { "name": "private.ExamplePartAClientId", "purpose": "Made-up purpose 25", "optional": true },
    { "name": "private.ExamplePartAClientKey", "purpose": "Made-up purpose 26", "optional": true },
    { "name": "private.ExamplePartBClientId", "purpose": "Made-up purpose 27", "optional": true },
    { "name": "private.ExamplePartBClientKey", "purpose": "Made-up purpose 28", "optional": true },
    { "name": "private.ExampleLookupKey", "purpose": "Made-up purpose 29", "optional": true },
    { "name": "private.ExampleModelKey", "purpose": "Made-up purpose 30", "optional": true }
  ]
}
'@
            }
            @{
                Case     = 'one name in mixed case after a dot'
                Env      = , ''
                Optional = 0
                Json     = @'
{
  "secrets": [
    { "name": "private.ExampleOwner", "purpose": "Made-up purpose 31" }
  ]
}
'@
            }
            @{
                Case     = 'four variables, two under other names, for four targets'
                Env      = 'POD_KEY', 'GATEWAY_KEY', 'SORTER_KEY', 'PACKAGES_READ_KEY'
                Optional = 0
                Json     = @'
{
  "secrets": [
    { "name": "POD_KEY", "purpose": "Made-up purpose 32" },
    {
      "name": "example-bench-gateway-key",
      "env": "GATEWAY_KEY",
      "purpose": "Made-up purpose 33"
    },
    {
      "name": "SORTER_KEY::acme/shop-example-classifier",
      "env": "SORTER_KEY",
      "purpose": "Made-up purpose 34"
    },
    { "name": "PACKAGES_READ_KEY", "purpose": "Made-up purpose 35" }
  ],
  "targets": {
    "pod": { "kind": "run", "secrets": ["POD_KEY", "GATEWAY_KEY"] },
    "job-one": { "kind": "run", "secrets": ["POD_KEY"] },
    "job-two": { "kind": "run", "secrets": ["SORTER_KEY", "GATEWAY_KEY"] },
    "railway": {
      "kind": "railway",
      "project": "00000000-0000-4000-8000-000000000003",
      "environment": "production",
      "service": "example-service",
      "secrets": ["GATEWAY_KEY"]
    }
  }
}
'@
            }
            @{
                Case     = 'six variables, two of them optional, for six commands'
                Env      = 'POD_KEY', 'WRITER_KEY', 'WRITER_MODEL', 'MODEL_KEY', 'SORTER_KEY', 'SORTER_BASE_URL'
                Optional = 2
                Json     = @'
{
  "secrets": [
    {
      "name": "POD_KEY",
      "purpose": "Made-up purpose 36"
    },
    { "name": "WRITER_KEY", "purpose": "Made-up purpose 37" },
    {
      "name": "WRITER_MODEL",
      "purpose": "Made-up purpose 38",
      "optional": true
    },
    { "name": "MODEL_KEY", "purpose": "Made-up purpose 39" },
    {
      "name": "SORTER_KEY::acme/garden",
      "env": "SORTER_KEY",
      "purpose": "Made-up purpose 40"
    },
    {
      "name": "SORTER_BASE_URL",
      "purpose": "Made-up purpose 41",
      "optional": true
    }
  ],
  "targets": {
    "pod": { "kind": "run", "secrets": ["POD_KEY"] },
    "job-one": { "kind": "run", "secrets": ["POD_KEY"] },
    "writing": { "kind": "run", "secrets": ["WRITER_KEY", "WRITER_MODEL"] },
    "m51": { "kind": "run", "secrets": ["MODEL_KEY"] },
    "score": { "kind": "run", "secrets": ["MODEL_KEY", "SORTER_KEY", "SORTER_BASE_URL"] },
    "score-http": {
      "kind": "run",
      "secrets": ["MODEL_KEY", "SORTER_KEY", "SORTER_BASE_URL", "POD_KEY"]
    }
  }
}
'@
            }
            @{
                Case     = 'seven names with dashes that all have their own variable'
                Env      = 'STORE_KEY', 'STORE_SIGNING_KEY', 'WRITER_KEY', 'SORTER_KEY', 'EXAMPLE_APP_ADDRESS', 'ALERTS_KEY', 'BOARD_KEY'
                Optional = 0
                Json     = @'
{
  "secrets": [
    {
      "name": "store-live-key",
      "env": "STORE_KEY",
      "purpose": "Made-up purpose 42"
    },
    {
      "name": "store-live-signing-key",
      "env": "STORE_SIGNING_KEY",
      "purpose": "Made-up purpose 43"
    },
    {
      "name": "writer-key",
      "env": "WRITER_KEY",
      "purpose": "Made-up purpose 44"
    },
    {
      "name": "sorter-key",
      "env": "SORTER_KEY",
      "purpose": "Made-up purpose 45"
    },
    {
      "name": "example-app-public-address",
      "env": "EXAMPLE_APP_ADDRESS",
      "purpose": "Made-up purpose 46"
    },
    {
      "name": "alerts-example-app-key",
      "env": "ALERTS_KEY",
      "purpose": "Made-up purpose 47"
    },
    {
      "name": "alerts-board-key",
      "env": "BOARD_KEY",
      "purpose": "Made-up purpose 48"
    }
  ],
  "targets": {
    "worker": {
      "kind": "railway",
      "project": "00000000-0000-4000-8000-000000000004",
      "environment": "production",
      "service": "example-worker",
      "secrets": ["STORE_KEY", "STORE_SIGNING_KEY"]
    }
  }
}
'@
            }
        ) {
            $Error.Clear()
            $file = Read-From (New-TestRepo $Json)
            $Error.Count | Should -Be 0

            $file.Project | Should -BeExactly 'acme/widgets'
            $written = ($Json | ConvertFrom-Json).secrets
            $file.Secrets.Name | Should -BeExactly $written.name
            $file.Secrets.Purpose | Should -BeExactly $written.purpose
            @($file.Secrets | ForEach-Object { "$($_.Env)" }) | Should -BeExactly $Env
            @($file.Secrets | Where-Object Optional).Count | Should -Be $Optional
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
                $file = InModuleScope Strongbox { Read-StrongboxProjectFile }
                $file.Project | Should -BeExactly 'acme/widgets'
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
            @{ Case = 'an unknown top-level key'; Place = 'top level, key 1'; Json = '{ "secrets": [], "PASTED": [] }' }
            @{ Case = 'targets that appear twice'; Place = 'top level, key 2'; Json = '{ "secrets": [], "targets": {}, "targets": { "PASTED": 1 } }' }
            @{ Case = 'missing secrets'; Place = 'secrets'; Json = '{}' }
            @{ Case = 'missing secrets beside targets'; Place = 'secrets'; Json = '{ "targets": { "PASTED": {} } }' }
            @{ Case = 'secrets as an object'; Place = 'secrets'; Json = '{ "secrets": {} }' }
            @{ Case = 'a secret that is text'; Place = 'secrets[0]'; Json = '{ "secrets": ["PASTED"] }' }
            @{ Case = 'a pasted value key'; Place = 'secrets[0], key 1'; Json = '{ "secrets": [{ "name": "A", "value": "PASTED" }] }' }
            @{ Case = 'a pasted key'; Place = 'secrets[0], key 0'; Json = '{ "secrets": [{ "PASTED": "A", "name": "A" }] }' }
            @{ Case = 'a key in the wrong case'; Place = 'secrets[0], key 1'; Json = '{ "secrets": [{ "name": "A", "Env": "PASTED" }] }' }
            @{ Case = 'a repeated key'; Place = 'secrets[0], key 1'; Json = '{ "secrets": [{ "name": "PASTED", "name": "A" }] }' }
            @{ Case = 'a pasted name beside a bad field'; Place = 'secrets[0].optional'; Json = '{ "secrets": [{ "name": "PASTED", "optional": 1 }] }' }
            @{ Case = 'a missing name'; Place = 'secrets[0].name'; Json = '{ "secrets": [{ "env": "A" }] }' }
            @{ Case = 'a blank name'; Place = 'secrets[0].name'; Json = '{ "secrets": [{ "name": " " }] }' }
            @{ Case = 'an env that is no variable name'; Place = 'secrets[0].env'; Json = '{ "secrets": [{ "name": "A", "env": "PASTED-1" }] }' }
            @{ Case = 'an env ending in a line break'; Place = 'secrets[0].env'; Json = '{ "secrets": [{ "name": "A", "env": "PASTED\n" }] }' }
            @{ Case = 'a purpose that is a number'; Place = 'secrets[0].purpose'; Json = '{ "secrets": [{ "name": "A", "purpose": 12 }] }' }
            @{ Case = 'optional as text'; Place = 'secrets[0].optional'; Json = '{ "secrets": [{ "name": "A", "optional": "PASTED" }] }' }
            @{ Case = 'a duplicate env'; Place = 'secrets[1].env'; Json = '{ "secrets": [{ "name": "a-b", "env": "PASTED" }, { "name": "c-d", "env": "PASTED" }] }' }
            @{ Case = 'an env that repeats a defaulted one in another case'; Place = 'secrets[1].env'; Json = '{ "secrets": [{ "name": "PASTED" }, { "name": "c-d", "env": "pasted" }] }' }
        ) {
            $Error.Clear()
            $message = Get-ReadError $Json
            $message | Should -Match ([regex]::Escape("`n  ${Place}: "))
            $message | Should -Not -Match 'PASTED'
            ($message -split "`n").Count | Should -Be 2 -Because 'there is one problem'
            Get-ErrorText | Should -Not -Match 'PASTED'
        }

        It 'lists every problem in one error' {
            $Error.Clear()
            $message = Get-ReadError '{ "secrets": [{ "name": "A", "value": "PASTED" }, { "name": "b", "env": "A" }, { "PASTED": 1, "PASTED": 2 }], "PASTED": 1 }'
            foreach ($place in 'top level, key 1', 'secrets[0], key 1', 'secrets[1].env', 'secrets[2], key 0', 'secrets[2], key 1', 'secrets[2].name') {
                $message | Should -Match ([regex]::Escape("`n  ${place}: "))
            }
            ($message -split "`n").Count | Should -Be 7
            Get-ErrorText | Should -Not -Match 'PASTED'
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
        ) {
            $Error.Clear()
            $message = Get-ReadError $Json
            $message | Should -Match ([regex]::Escape("`n  ${Place}: "))
            $message | Should -Match "`n  top level, key \d: "
            ($message -split "`n").Count | Should -Be 3 -Because 'there are two problems'
            $message | Should -Not -Match 'PASTED'
            Get-ErrorText | Should -Not -Match 'PASTED|GetString|UTF-16'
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
            Get-ErrorText | Should -Not -Match 'PASTED|invalid JSON literal|invalid start'
        }

        It 'refuses an empty file' {
            $repo = New-TestRepo
            [System.IO.File]::WriteAllText((Join-Path $repo 'strongbox.json'), '')
            { Read-From $repo } | Should -Throw '*not valid JSON*'
        }
    }
}
