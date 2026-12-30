#Requires -Version 7.0
#Requires -Modules Pester

BeforeDiscovery {
    $items = @(
        'local', 'backups', 'safety', 'backup-config.json', 'backup-state.json'
        'vaultwarden-backup-state.json', 'syncdb-backup-state.json', 'sync-state.json'
        'changes', 'conflicts', 'watch.json', 'watch-state.json', 'vault.lock', 'manifest.json'
        'local/change-key.dpapi', 'conflicts/abc.json'
    )
}

BeforeAll {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $moduleFile = Join-Path $repoRoot 'Strongbox' 'Strongbox.psd1'
    $savedHome = $env:STRONGBOX_HOME
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'before-each-test'
    Import-Module $moduleFile -Force

    function Get-LocalPath {
        param([hashtable] $With = @{})
        InModuleScope Strongbox -Parameters @{ With = $With } {
            param($With)
            Get-StrongboxLocalPath @With
        }
    }

    function Invoke-ChildPwsh {
        param([string] $Code)
        $script = Join-Path $TestDrive "$([guid]::NewGuid()).ps1"
        Set-Content -LiteralPath $script -Value @(
            'param($ModuleFile, $FakeHome)'
            '$ErrorActionPreference = "Stop"'
            'Set-Variable -Name HOME -Value $FakeHome -Force -Scope Global'
            'if ($HOME -ne $FakeHome) { throw "The home folder was not replaced." }'
            'Import-Module $ModuleFile -DisableNameChecking'
            $Code
        )
        $output = & (Get-Process -Id $PID).Path -NoProfile -File $script $moduleFile $fakeHome 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($output | ForEach-Object { "$_" }) }
    }

    function Find-LocalFolderName {
        # Comments may name the folder; code may not.
        param([string[]] $Path)
        foreach ($file in Get-ChildItem -Path $Path -File -Recurse -Force) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            if (-not $text) { continue }
            if ($file.Extension -in '.ps1', '.psm1', '.psd1') {
                $tokens = $null
                [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$null) | Out-Null
                $text = ($tokens | Where-Object Kind -ne 'Comment').Text -join "`n"
            }
            if ($text -match '\.strongbox(?![\w-])') { $file.Name }
        }
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
}

Describe 'Get-StrongboxLocalPath' {
    BeforeEach {
        $fakeHome = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $fakeHome | Out-Null
        $folder = Join-Path $TestDrive ([guid]::NewGuid()) 'strong box'
        $env:STRONGBOX_HOME = $folder
    }

    It 'returns the folder that STRONGBOX_HOME names and makes it' {
        Get-LocalPath | Should -BeExactly $folder
        Test-Path -LiteralPath $folder -PathType Container | Should -BeTrue
    }

    It 'finds <_> under STRONGBOX_HOME' -ForEach $items {
        Get-LocalPath @{ Item = $_ } | Should -BeExactly (Join-Path $folder $_)
    }

    It 'finds every file and folder under STRONGBOX_HOME in a child process' -ForEach @(@{ Names = $items }) {
        $list = ($Names | ForEach-Object { "'$_'" }) -join ', '
        $run = Invoke-ChildPwsh "& (Get-Module Strongbox) { Get-StrongboxLocalPath; $list | ForEach-Object { Get-StrongboxLocalPath -Item `$_ } }"
        $run.ExitCode | Should -Be 0 -Because ($run.Output -join "`n")
        $expected = @($folder) + @($Names | ForEach-Object { Join-Path $folder $_ })
        $run.Output -join "`n" | Should -BeExactly ($expected -join "`n")
        Join-Path $fakeHome '.strongbox' | Should -Not -Exist
    }

    It 'returns .strongbox in the home folder without STRONGBOX_HOME and makes it' {
        $env:STRONGBOX_HOME = $null
        $run = Invoke-ChildPwsh '& (Get-Module Strongbox) { Get-StrongboxLocalPath }'
        $run.Output -join "`n" | Should -BeExactly (Join-Path $fakeHome '.strongbox')
        Join-Path $fakeHome '.strongbox' | Should -Exist
    }

    It 'leaves a folder that is there as it is' {
        New-Item -ItemType Directory -Path $folder | Out-Null
        Set-Content -LiteralPath (Join-Path $folder 'watch.json') -Value 'kept'
        $before = if ($IsWindows) { (Get-Acl -LiteralPath $folder).Sddl } else { (Get-Item -LiteralPath $folder).UnixFileMode }
        Get-LocalPath | Should -BeExactly $folder
        $after = if ($IsWindows) { (Get-Acl -LiteralPath $folder).Sddl } else { (Get-Item -LiteralPath $folder).UnixFileMode }
        $after | Should -Be $before
        Get-Content -LiteralPath (Join-Path $folder 'watch.json') | Should -BeExactly 'kept'
    }

    It 'gives a new folder mode 0700 on Linux' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'file modes are there on Linux only' }
        Get-LocalPath | Out-Null
        & stat -c '%a' $folder | Should -BeExactly '700'
    }

    It 'lets only the user into a new folder and its files on Windows' {
        if (-not $IsWindows) { Set-ItResult -Skipped -Because 'access lists are there on Windows only' }
        $file = Get-LocalPath @{ Item = 'watch.json' }
        Set-Content -LiteralPath $file -Value 'x'
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        foreach ($path in $folder, $file) {
            $rules = (Get-Acl -LiteralPath $path).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
            $rules.IdentityReference.Value | Sort-Object -Unique | Should -BeExactly $me.Value
        }
    }

    It 'throws and names STRONGBOX_HOME when it is the relative path <Value>' -ForEach @(
        @{ Value = 'some-folder' }, @{ Value = './some-folder' }, @{ Value = '~/some-folder' }, @{ Value = ' ' }
    ) {
        $env:STRONGBOX_HOME = $Value
        $run = Invoke-ChildPwsh '& (Get-Module Strongbox) { try { Get-StrongboxLocalPath } catch { "threw: $_" } }'
        $run.Output -join ' ' | Should -BeLike "threw: *STRONGBOX_HOME*'$Value'*"
        Join-Path $fakeHome '.strongbox' | Should -Not -Exist
    }

    It 'throws and names STRONGBOX_HOME when it is a file' {
        $env:STRONGBOX_HOME = Join-Path $fakeHome 'a-file'
        Set-Content -LiteralPath $env:STRONGBOX_HOME -Value 'x'
        $run = Invoke-ChildPwsh '& (Get-Module Strongbox) { try { Get-StrongboxLocalPath } catch { "threw: $_" } }'
        $run.Output -join ' ' | Should -BeLike "threw: *STRONGBOX_HOME*$($env:STRONGBOX_HOME)*"
        Join-Path $fakeHome '.strongbox' | Should -Not -Exist
    }

    It 'throws for the item <_>, which lies outside the folder' -ForEach '../x', 'local/../../x', '..' {
        { Get-LocalPath @{ Item = $_ } } | Should -Throw '*outside*'
    }
}

Describe 'The name of the local folder' {
    It 'stands in no code but LocalPath.ps1 and the old sync files' {
        $found = Find-LocalFolderName -Path ('Strongbox', 'bin', 'ui' | ForEach-Object { Join-Path $repoRoot $_ })
        $found | Where-Object { $_ -ne 'Get-StrongboxSyncCachePath.ps1' } | Should -BeExactly 'LocalPath.ps1'
    }

    It 'is found in <Name>' -ForEach @(
        @{ Name = 'a.ps1'; Text = "Join-Path `$HOME '.strongbox'" }
        @{ Name = 'b.ps1'; Text = '"$HOME/.strongbox/watch.json"' }
        @{ Name = 'c.js'; Text = "const folder = home + '/.strongbox'" }
    ) {
        $path = Join-Path $TestDrive $Name
        Set-Content -LiteralPath $path -Value $Text
        Find-LocalFolderName -Path $path | Should -BeExactly $Name
    }

    It 'is not found in a comment or in a longer name' {
        $path = Join-Path $TestDrive 'd.ps1'
        Set-Content -LiteralPath $path -Value '# ~/.strongbox', '$backup.strongboxBackup'
        Find-LocalFolderName -Path $path | Should -BeNullOrEmpty
    }
}
