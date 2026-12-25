#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedPath = $env:PATH
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1') -Force

    # STUB_MODE picks what the stub does:
    #   report  prints each argument and a line feed, a zero byte, then its stdin
    #   flood   copies stdin to stdout as it arrives, and fills stderr before reading anything
    #   leak    prints its stdin inside a message on stderr and exits 3
    #   values  prints STUB_TEXT on stderr and exits 4
    #   folder  prints its current folder
    #   quit    exits 5 without reading stdin
    #   sleep   starts a copy of itself, writes both process ids to STUB_FILE and waits a minute
    #   nap     waits a minute
    $source = Join-Path $TestDrive 'stub.cs'
    Set-Content -LiteralPath $source -Value @'
using System;
using System.IO;
using System.Text;
static class Stub {
    static void Write(Stream to, string text) { var b = new UTF8Encoding(false).GetBytes(text); to.Write(b, 0, b.Length); }
    static int Main(string[] args) {
        var input = Console.OpenStandardInput();
        var output = Console.OpenStandardOutput();
        var error = Console.OpenStandardError();
        switch (Environment.GetEnvironmentVariable("STUB_MODE")) {
            case "flood":
                Write(error, new string('e', 300000));
                input.CopyTo(output, 4096);
                return 0;
            case "leak":
                var held = new MemoryStream();
                input.CopyTo(held);
                Write(error, "rejected <");
                error.Write(held.ToArray(), 0, (int)held.Length);
                Write(error, "> by the server");
                return 3;
            case "values":
                input.CopyTo(Stream.Null);
                Write(error, Environment.GetEnvironmentVariable("STUB_TEXT"));
                return 4;
            case "folder":
                Write(output, Environment.CurrentDirectory);
                return 0;
            case "quit":
                return 5;
            case "sleep":
                var self = System.Diagnostics.Process.GetCurrentProcess();
                var start = new System.Diagnostics.ProcessStartInfo(self.MainModule.FileName);
                start.UseShellExecute = false;
                start.EnvironmentVariables["STUB_MODE"] = "nap";
                var child = System.Diagnostics.Process.Start(start);
                File.WriteAllText(Environment.GetEnvironmentVariable("STUB_FILE"), self.Id + " " + child.Id + " end");
                System.Threading.Thread.Sleep(60000);
                return 0;
            case "nap":
                System.Threading.Thread.Sleep(60000);
                return 0;
            default:
                foreach (var arg in args) { Write(output, arg + "\n"); }
                output.WriteByte(0);
                input.CopyTo(output);
                return 0;
        }
    }
}
'@
    $script:exeFolder = Join-Path $TestDrive 'exe folder'
    $script:cmdFolder = Join-Path $TestDrive 'cmd folder'
    $null = New-Item -ItemType Directory -Path $exeFolder, $cmdFolder
    $stub = Join-Path $exeFolder 'stub.exe'
    $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$stub" $source
    if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
    foreach ($name in 'ssh', 'railway', 'age', 'age-keygen') { Copy-Item $stub (Join-Path $exeFolder "$name.exe") }
    Copy-Item $stub (Join-Path $cmdFolder 'program.exe')
    foreach ($name in 'ssh', 'railway') {
        Set-Content -LiteralPath (Join-Path $cmdFolder "$name.cmd") -Value "@ECHO off`r`n`"%~dp0program.exe`" %*"
    }

    function Invoke-Tool([string] $Tool, [string[]] $Arguments, [byte[]] $InputBytes) {
        InModuleScope Strongbox -Parameters @{ Splat = $PSBoundParameters } { Invoke-StrongboxTool @Splat }
    }
    function Get-Bytes([string] $Text) { , [Text.Encoding]::UTF8.GetBytes($Text) }
    function Read-Report($Result) {
        $arguments, $stdin = [Text.Encoding]::UTF8.GetString($Result.Output) -split "`0", 2
        [pscustomobject]@{ Arguments = @($arguments -split "`n" | Select-Object -SkipLast 1); Stdin = $stdin }
    }
}

AfterAll {
    $env:PATH = $savedPath
    $env:STRONGBOX_HOME = $savedHome
    $env:STUB_MODE = $null
    $env:STUB_TEXT = $null
    $env:STUB_FILE = $null
}

Describe 'Invoke-StrongboxTool' {
    BeforeEach {
        $env:STUB_MODE = 'report'
        $env:PATH = $exeFolder
    }

    Context 'through a <Kind>' -ForEach @(@{ Kind = '.exe' }, @{ Kind = '.cmd' }) {
        BeforeEach { $env:PATH = $Kind -eq '.exe' ? $exeFolder : $cmdFolder }

        It 'shows the value on stdin only' {
            $result = Invoke-Tool railway @('variable', 'set', 'EXAMPLE', '--stdin') (Get-Bytes 'made-up-value')
            $result.ExitCode | Should -Be 0
            $report = Read-Report $result
            $report.Arguments | Should -Be @('variable', 'set', 'EXAMPLE', '--stdin')
            $report.Stdin | Should -BeExactly 'made-up-value'
        }

        It 'passes arguments with spaces, backslashes and brackets unchanged' {
            $arguments = 'a b', '', 'C:\some folder\', 'back\\slash\', '(x) [y] {z}', "it's", '*', 'a,b;c=d', "caf$([char]0xE9)"
            (Read-Report (Invoke-Tool railway $arguments)).Arguments | Should -Be $arguments
        }

        It 'round-trips every byte value' {
            $bytes = [byte[]](0..255)
            $output = (Invoke-Tool railway @() $bytes).Output
            , $output | Should -BeOfType [byte[]]
            [Convert]::ToHexString($output) | Should -Be ('00' + [Convert]::ToHexString($bytes))
        }

        It 'passes on a single zero byte' {
            [Convert]::ToHexString((Invoke-Tool railway @() ([byte[]]@(0))).Output) | Should -Be '0000'
        }

        It 'round-trips large input while both output streams fill' {
            $env:STUB_MODE = 'flood'
            $bytes = [byte[]]::new(5MB)
            [Random]::new(1).NextBytes($bytes)
            $result = Invoke-Tool railway @() $bytes
            $result.ErrorText.Length | Should -Be 300000
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($result.Output)) |
                Should -Be ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)))
        }

        It 'returns a non-zero exit with the value masked from the error text' {
            $env:STUB_MODE = 'leak'
            $result = Invoke-Tool railway @('variable') (Get-Bytes 'made-up-$value.*')
            $result.ExitCode | Should -Be 3
            $result.ErrorText | Should -BeExactly 'rejected <[masked]> by the server'
        }

        It 'returns the exit code of a program that never reads its input' {
            $env:STUB_MODE = 'quit'
            (Invoke-Tool railway @() ([byte[]]::new(5MB))).ExitCode | Should -Be 5
        }

        It 'gives a program without input an empty stdin' {
            (Read-Report (Invoke-Tool railway @('whoami'))).Stdin | Should -BeExactly ''
        }

        It 'connects over ssh without prompts and with a time limit' {
            (Read-Report (Invoke-Tool ssh @('example-host', 'true'))).Arguments |
                Should -Be @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', 'example-host', 'true')
        }

        It 'refuses an argument that contains the input, without repeating it' {
            $failure = { Invoke-Tool railway @('set', 'KEY=made-up-value') (Get-Bytes "made-up-value`n") } | Should -Throw -PassThru
            $failure.Exception.Message | Should -BeLike 'Argument 2 for railway contains*'
            "$failure $($failure.Exception)" | Should -Not -Match 'made-up-value'
        }

        It 'reaches a host whose name equals a value in the file it sends' {
            $text = "POSTGRES_USER=beacond`nEXAMPLE_PASSWORD=made-up-value`n"
            $command = 'tee .config/strongbox/beacond.env'
            $result = Invoke-Tool ssh @('beacond', $command) (Get-Bytes $text)
            $result.ExitCode | Should -Be 0
            $report = Read-Report $result
            $report.Arguments | Select-Object -Last 2 | Should -Be @('beacond', $command)
            $report.Stdin | Should -BeExactly $text
        }

        It 'leaves no process behind when the call is stopped midway' {
            $env:STUB_MODE = 'sleep'
            $env:STUB_FILE = Join-Path $TestDrive "ids-$([guid]::NewGuid()).txt"
            $processes = @()
            $shell = [powershell]::Create()
            try {
                $null = $shell.AddScript({
                    param($Module)
                    Import-Module $Module
                    & (Get-Module Strongbox) { Invoke-StrongboxTool railway @() }
                }).AddArgument((Get-Module Strongbox).Path)
                $null = $shell.BeginInvoke()
                $limit = [DateTime]::UtcNow.AddSeconds(30)
                do {
                    Start-Sleep -Milliseconds 100
                    $ids = "$(Get-Content -LiteralPath $env:STUB_FILE -ErrorAction Ignore)"
                } until ($ids.EndsWith('end') -or [DateTime]::UtcNow -gt $limit)
                $ids | Should -Match '^\d+ \d+ end$'
                $processes = @($ids.Split(' ')[0, 1] | ForEach-Object { Get-Process -Id $_ })
                if ($Kind -eq '.cmd') {
                    $processes += $processes[0].Parent
                    $processes[2].ProcessName | Should -Be 'cmd'
                }
                # An open handle keeps each id from being given to another process.
                $null = $processes.Handle

                $shell.Stop()
                foreach ($process in $processes) { $process.WaitForExit(5000) | Should -BeTrue }
            } finally {
                foreach ($process in $processes) { if (-not $process.HasExited) { $process.Kill() } }
                $shell.Dispose()
            }
        }
    }

    It 'refuses input that is <Name>, without repeating it' -ForEach @(
        @{ Name = 'a string'; Value = 'made-up-value' }
        @{ Name = 'a string of digits'; Value = '123' }
        @{ Name = 'a list of strings'; Value = @('made-up-value', '123') }
    ) {
        $failure = {
            InModuleScope Strongbox -Parameters @{ Value = $Value } { Invoke-StrongboxTool age @() -InputBytes $Value }
        } | Should -Throw -PassThru
        $failure.Exception.Message | Should -BeExactly 'InputBytes must be a byte array. Nothing was started.'
        "$failure $($failure.Exception)" | Should -Not -Match 'made-up-value'
    }

    It 'passes shell characters to an .exe unchanged' {
        $arguments = 'a&b', '%PATH%', 'a^b', 'say "hi"', '\"', 'a|b>c<d', '!x!', "two`nlines"
        $text = [Text.Encoding]::UTF8.GetString((Invoke-Tool age $arguments).Output)
        $text | Should -BeExactly (($arguments -join "`n") + "`n`0")
    }

    It 'passes arguments unchanged to a program that comes with Git' {
        $gitFolder = Join-Path $env:ProgramFiles 'Git\usr\bin'
        if (-not (Test-Path (Join-Path $gitFolder 'printf.exe'))) { Set-ItResult -Skipped -Because 'Git is not installed' }
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'git')
        Copy-Item (Join-Path $gitFolder 'printf.exe') (Join-Path $folder 'age.exe')
        Copy-Item (Join-Path $gitFolder 'msys-*.dll') $folder
        $env:PATH = $folder.FullName
        $arguments = '*', "'q'", 'a "b" c', 'a\b', 'back\\slash\', '@file', '{a,b}', '$HOME `x`', '~', '\"', "two`nlines"
        $text = [Text.Encoding]::UTF8.GetString((Invoke-Tool age (@('%s\n') + $arguments)).Output)
        $text | Should -BeExactly (($arguments -join "`n") + "`n")
    }

    It 'refuses <Name> in an argument to a .cmd and starts nothing' -ForEach @(
        @{ Name = 'an ampersand'; Text = 'a&b' }
        @{ Name = 'a percent sign'; Text = '%PATH%' }
        @{ Name = 'a caret'; Text = 'a^b' }
        @{ Name = 'a double quote'; Text = 'a"b' }
        @{ Name = 'a pipe'; Text = 'a|b' }
        @{ Name = 'a redirect'; Text = 'a>b' }
        @{ Name = 'an input redirect'; Text = 'a<b' }
        @{ Name = 'an exclamation mark'; Text = 'a!b' }
        @{ Name = 'a line break'; Text = "a`nb" }
    ) {
        $env:PATH = $cmdFolder
        { Invoke-Tool railway @('ok', $Text) } | Should -Throw 'Argument 2 for railway contains a character*railway.cmd*'
    }

    It 'refuses a zero byte in an argument to an .exe' {
        { Invoke-Tool age @("a`0b") } | Should -Throw 'Argument 1 for age contains a zero byte*'
    }

    It 'masks each line and each value of a file sent as input' {
        $env:STUB_MODE = 'values'
        $env:STUB_TEXT = "line 2: first-made-up, FIRST='first-made-up'; second-made-up; plain"
        $result = Invoke-Tool ssh @('example-host') (Get-Bytes "FIRST='first-made-up'`nSECOND=second-made-up`n")
        $result.ExitCode | Should -Be 4
        $result.ErrorText | Should -BeExactly 'line 2: [masked], [masked]; [masked]; plain'
    }

    It 'refuses an argument holding one line of a file sent as input' {
        { Invoke-Tool ssh @('example-host', "echo FIRST='first-made-up'") (Get-Bytes "FIRST='first-made-up'`nSECOND='other'`n") } |
            Should -Throw 'Argument 2 for ssh contains*'
    }

    It 'masks a value the program printed without its outer spaces' {
        $env:STUB_MODE = 'values'
        $env:STUB_TEXT = 'got made-up-value here'
        (Invoke-Tool railway @() (Get-Bytes "  made-up-value `r`n")).ErrorText | Should -BeExactly 'got [masked] here'
    }

    It 'leaves the error text alone when the input is empty' {
        $env:STUB_MODE = 'values'
        $env:STUB_TEXT = 'signed out'
        (Invoke-Tool railway @('whoami') ([byte[]]@())).ErrorText | Should -BeExactly 'signed out'
    }

    It 'runs in the current PowerShell folder' {
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'work')
        $env:STUB_MODE = 'folder'
        Push-Location $folder
        try { $result = Invoke-Tool age @() } finally { Pop-Location }
        [Text.Encoding]::UTF8.GetString($result.Output) | Should -Be $folder.FullName
    }

    It 'does not let a .cmd pick up a program from the current folder' {
        $folder = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'planted')
        Copy-Item (Join-Path $exeFolder 'stub.exe') (Join-Path $folder 'node.exe')
        $shims = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'shims')
        Set-Content -LiteralPath (Join-Path $shims 'railway.cmd') -Value "@ECHO off`r`nnode %*"
        $env:PATH = $shims.FullName
        Push-Location $folder
        try { $result = Invoke-Tool railway @('variable') (Get-Bytes 'made-up-value') } finally { Pop-Location }
        $result.ExitCode | Should -Not -Be 0
        $result.Output.Length | Should -Be 0
    }

    It 'names a missing <Tool> and how to install it' -ForEach @(
        @{ Tool = 'ssh'; Install = 'OpenSSH' }
        @{ Tool = 'railway'; Install = 'npm install -g @railway/cli' }
        @{ Tool = 'age'; Install = 'winget install FiloSottile.age' }
        @{ Tool = 'age-keygen'; Install = 'winget install FiloSottile.age' }
    ) {
        $env:PATH = Join-Path $TestDrive 'nowhere'
        $failure = { Invoke-Tool $Tool @() } | Should -Throw -PassThru
        $failure.Exception.Message | Should -Match ([regex]::Escape("$Tool was not found"))
        $failure.Exception.Message | Should -Match ([regex]::Escape($Install))
    }

    It 'starts no program outside the four' {
        { Invoke-Tool cmd @('/c', 'exit') } | Should -Throw '*ssh,railway,age,age-keygen*'
    }
}
