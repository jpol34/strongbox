#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $manifestFile = Join-Path $repoRoot 'Strongbox' 'Strongbox.psd1'

    $publicNames = @(
        'Get-StrongboxSecret', 'Set-StrongboxSecret', 'Remove-StrongboxSecret'
        'Import-StrongboxSecretEnv', 'Export-StrongboxSecretUserSecrets'
        'Get-StrongboxSecretHeaders', 'Test-Strongbox', 'Get-StrongboxSecretList'
        'Get-StrongboxStaleSecrets', 'Export-StrongboxBackup', 'Import-StrongboxBackup'
        'Initialize-StrongboxSync', 'Push-StrongboxSecret', 'Pull-StrongboxSecret'
        'Get-StrongboxSyncStatus', 'New-StrongboxPassword'
        'New-StrongboxRecoveryKey', 'Set-StrongboxRecoveryKey'
        'Invoke-StrongboxBackup', 'Restore-StrongboxBackup'
        'Send-StrongboxBackupFile', 'Set-StrongboxBackupPlace'
        'Get-StrongboxHealth', 'Invoke-StrongboxRun', 'Invoke-StrongboxPageAction'
        'Sync-StrongboxVault', 'Get-StrongboxConflict', 'Resolve-StrongboxConflict'
        'Get-StrongboxHistory', 'Restore-StrongboxRevision'
        'New-StrongboxInvite', 'Connect-StrongboxDevice', 'Get-StrongboxDevice', 'Revoke-StrongboxDevice'
        'Disconnect-StrongboxDevice'
    )

    function Get-UnexplainedSkip {
        # -Skip takes no reason, so the only accepted form is Set-ItResult -Skipped -Because '<reason>'.
        param([string] $Path)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $commands = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
        foreach ($command in $commands) {
            $given = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] })
            $unexplained = switch ($command.GetCommandName()) {
                { $_ -in 'It', 'Describe', 'Context' } {
                    [bool]($given | Where-Object { 'Skip' -like "$($_.ParameterName)*" })
                }
                'Set-ItResult' {
                    $skipped = $given | Where-Object { 'Skipped' -like "$($_.ParameterName)*" }
                    $because = $given | Where-Object { 'Because' -like "$($_.ParameterName)*" } | Select-Object -First 1
                    $reason = if ($because) {
                        if ($because.Argument) { $because.Argument }
                        else { $command.CommandElements[$command.CommandElements.IndexOf($because) + 1] }
                    }
                    $blank = $reason -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                        [string]::IsNullOrWhiteSpace($reason.Value)
                    [bool]$skipped -and (-not $reason -or $blank)
                }
            }
            if ($unexplained) { '{0}:{1}' -f (Split-Path $Path -Leaf), $command.Extent.StartLineNumber }
        }
    }
}

Describe 'The module file' {
    It 'lists every public name once and nothing else' {
        $listed = @((Import-PowerShellDataFile -LiteralPath $manifestFile).FunctionsToExport)
        ($listed | Sort-Object) -join "`n" | Should -BeExactly (($publicNames | Sort-Object) -join "`n")
    }

    It 'exports exactly the functions that have a file' {
        $files = (Get-ChildItem -Path (Join-Path $repoRoot 'Strongbox' 'Public') -Filter '*.ps1').BaseName
        $module = Import-Module $manifestFile -Force -PassThru
        ($module.ExportedFunctions.Keys | Sort-Object) -join "`n" | Should -BeExactly (($files | Sort-Object) -join "`n")
    }
}

Describe 'Skipped tests' {
    It 'all give a reason' {
        $found = Get-ChildItem -Path $PSScriptRoot -Filter '*.Tests.ps1' -Recurse |
            ForEach-Object { Get-UnexplainedSkip -Path $_.FullName }
        $found | Should -BeNullOrEmpty
    }

    It 'reports <Case>' -ForEach @(
        @{ Case = 'a skipped test'; Text = "It 'x' -Skip { }" }
        @{ Case = 'a test skipped by a condition'; Text = "It 'x' -Skip:(-not `$IsLinux) { }" }
        @{ Case = 'a skipped group'; Text = "Describe 'x' -Skip { }" }
        @{ Case = 'a skip result without a reason'; Text = "It 'x' { Set-ItResult -Skipped }" }
        @{ Case = 'a skip result with a blank reason'; Text = "It 'x' { Set-ItResult -Skipped -Because ' ' }" }
    ) {
        $file = Join-Path $TestDrive 'Bad.Tests.ps1'
        Set-Content -LiteralPath $file -Value $Text
        Get-UnexplainedSkip -Path $file | Should -BeExactly 'Bad.Tests.ps1:1'
    }

    It 'accepts a skip that says why' {
        $file = Join-Path $TestDrive 'Good.Tests.ps1'
        Set-Content -LiteralPath $file -Value "It 'x' { Set-ItResult -Skipped -Because 'it needs Linux' }"
        Get-UnexplainedSkip -Path $file | Should -BeNullOrEmpty
    }
}

Describe 'run-all.sh' {
    BeforeEach {
        if (-not $IsLinux) {
            Set-ItResult -Skipped -Because 'the shell tests run on Linux only'
        }
        $folder = Join-Path $TestDrive ([guid]::NewGuid())
        $stubs = Join-Path $folder 'bin'
        New-Item -ItemType Directory -Path $stubs | Out-Null
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'deploy' 'run-all.sh') -Destination $folder

        function Add-ShellTest {
            param([string] $Name, [string[]] $Lines)
            Set-Content -LiteralPath (Join-Path $folder "$Name.test.sh") -Value (@('#!/usr/bin/env bash') + $Lines)
        }
        function Add-Stub {
            param([string] $Name, [int] $ExitCode)
            $file = Join-Path $stubs $Name
            Set-Content -LiteralPath $file -Value '#!/bin/sh', "exit $ExitCode"
            & chmod +x $file
        }
        function Invoke-RunAll {
            $output = & env "HOME=$folder" "PATH=${stubs}:/usr/bin:/bin" bash (Join-Path $folder 'run-all.sh') 2>&1
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output -join "`n" }
        }
    }

    It 'passes when there is no shell test' {
        (Invoke-RunAll).ExitCode | Should -Be 0
    }

    It 'runs every test, also after one failed, and fails' {
        Add-ShellTest 'a' 'exit 3'
        Add-ShellTest 'b' 'echo b-ran'
        $run = Invoke-RunAll
        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'b-ran'
        $run.Output | Should -Match 'FAIL a\.test\.sh'
        $run.Output | Should -Match 'PASS b\.test\.sh'
    }

    It 'skips a test that needs <Need> where it is missing and prints the reason' -ForEach @(
        @{ Need = 'nix' }, @{ Need = 'user-systemd' }, @{ Need = 'vaultwarden' }
    ) {
        Add-Stub 'systemctl' 1
        Add-ShellTest 'a' "# needs: $Need", 'exit 1'
        $run = Invoke-RunAll
        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match "SKIP a\.test\.sh.*$Need"
    }

    It 'runs a test that needs <Need> where it is there' -ForEach @(
        @{ Need = 'nix'; Program = 'nix' }
        @{ Need = 'user-systemd'; Program = 'systemctl' }
        @{ Need = 'vaultwarden'; Program = 'vaultwarden' }
        @{ Need = 'pwsh'; Program = 'pwsh' }
    ) {
        Add-Stub $Program 0
        Add-ShellTest 'a' "# needs: $Need", 'echo a-ran; exit 1'
        $run = Invoke-RunAll
        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'a-ran'
    }

    It 'fails on a need it does not know' {
        Add-ShellTest 'a' '# needs: nixx', 'exit 0'
        $run = Invoke-RunAll
        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'nixx'
    }
}
