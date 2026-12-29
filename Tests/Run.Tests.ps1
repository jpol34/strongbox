#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedPath = $env:PATH
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    $script:pwsh = (Get-Process -Id $PID).Path

    # A copy of the command and the module, whose vault is a made-up file. No test here can reach a real one.
    $script:copy = Join-Path $TestDrive 'copy'
    New-Item -ItemType Directory -Path $copy | Out-Null
    foreach ($folder in 'bin', 'Strongbox') { Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..' $folder) -Destination $copy -Recurse }
    $script:module = Join-Path $copy 'Strongbox' 'Strongbox.psd1'
    $script:cli = Join-Path $copy 'bin' 'strongbox.ps1'
    Add-Content -LiteralPath (Join-Path $copy 'Strongbox' 'Strongbox.psm1') -Value @'

function Read-MadeUpVault { Get-Content -LiteralPath $env:MADE_UP_VAULT -Raw | ConvertFrom-Json -AsHashtable }
function Get-SecretVault { [CmdletBinding()] param($Name) [pscustomobject]@{ Name = $Name } }
function Get-SecretInfo {
    [CmdletBinding()] param($Name, $Vault)
    if (@((Read-MadeUpVault).GetEnumerator().Name) -contains $Name) { [pscustomobject]@{ Name = $Name } }
}
function Get-Secret {
    [CmdletBinding()] param($Name, $Vault, [switch] $AsPlainText)
    [IO.File]::AppendAllText("$env:MADE_UP_VAULT.reads", "$Name`n")
    $entry = (Read-MadeUpVault).GetEnumerator() | Where-Object Name -EQ $Name
    if (-not $entry) { throw "The secret $Name was not found." }
    $entry.Value
}
'@
    Get-Module Strongbox -All | Remove-Module -Force
    Import-Module $module -Force -DisableNameChecking

    # The first argument of the stub says what it does. It leaves the file named by STUB_STARTED, when that is set.
    $script:tools = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'the tools')).FullName
    if ($IsWindows) {
        $source = Join-Path $TestDrive 'stub.cs'
        Set-Content -LiteralPath $source -Value @'
using System;
using System.Collections;
using System.IO;
using System.Text;
using System.Threading;
static class Stub {
    static Stream output = Console.OpenStandardOutput(), errors = Console.OpenStandardError();
    static string Env(string name) { return Environment.GetEnvironmentVariable(name); }
    static void Write(byte[] bytes) { output.Write(bytes, 0, bytes.Length); output.Flush(); errors.Write(bytes, 0, bytes.Length); errors.Flush(); }
    static void Write(string text) { Write(new UTF8Encoding(false).GetBytes(text)); }
    static int Main(string[] args) {
        if (Env("STUB_STARTED") != null) { File.WriteAllText(Env("STUB_STARTED"), ""); }
        switch (args[0]) {
            case "print":
                Write("before " + Env(args[1]) + " after\n");
                return int.Parse(args[2]);
            case "split":
                foreach (var b in new UTF8Encoding(false).GetBytes(Env(args[1]))) { Write(new[] { b }); Thread.Sleep(15); }
                Write("\n");
                return 0;
            case "part":
                Write("x " + Env(args[1]).Substring(0, int.Parse(args[2])));
                return 0;
            case "encoded":
                Write(Encoding.GetEncoding(int.Parse(args[2])).GetBytes("<" + Env(args[1]) + ">"));
                return 0;
            case "bytes":
                Write(Convert.FromBase64String(args[1]));
                return 0;
            case "large":
                for (int i = 0; i < 20000; i++) { Write("line " + i + " " + (i % 100 == 0 ? Env(args[1]) : "plain") + "\n"); }
                return 0;
            case "file":
                using (var file = File.OpenRead(args[1])) { file.CopyTo(output, 4096); }
                return 0;
            case "stdin":
                Console.OpenStandardInput().CopyTo(output);
                return 0;
            case "wait":
                Write("ready\n");
                for (int i = 0; i < 600 && !File.Exists(args[1]); i++) { Thread.Sleep(100); }
                return 0;
            case "tree":
                var child = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(typeof(Stub).Assembly.Location, "wait never") { UseShellExecute = false });
                File.WriteAllText(args[1] + ".new", System.Diagnostics.Process.GetCurrentProcess().Id + " " + child.Id);
                File.Move(args[1] + ".new", args[1]);
                child.WaitForExit();
                return 0;
            case "env":
                foreach (DictionaryEntry e in Environment.GetEnvironmentVariables()) { File.AppendAllText(args[1], e.Key + "=" + e.Value + "\n"); }
                return 0;
            case "args":
                for (int i = 1; i < args.Length; i++) { Write("<" + args[i] + ">\n"); }
                return 0;
        }
        return 99;
    }
}
'@
        $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $tools 'stub.exe')" $source
        if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
        Set-Content -LiteralPath (Join-Path $tools 'batch.cmd') -Value "@ECHO off`r`n`"%~dp0stub.exe`" %*"
        Set-Content -LiteralPath (Join-Path $tools 'script.ps1') -Value '& "$PSScriptRoot\stub.exe" @args; exit $LASTEXITCODE'
        Set-Content -LiteralPath (Join-Path $tools 'broken.exe') -Value 'not a program'
        $script:gitFolder = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
    } else {
        $lines = @'
#!/usr/bin/env bash
both() { printf '%s' "$1"; printf '%s' "$1" >&2; }
[ -z "$STUB_STARTED" ] || : > "$STUB_STARTED"
mode=$1
shift
case $mode in
    print) both "before ${!1} after"$'\n'; exit "$2" ;;
    split) value=${!1}; for ((i = 0; i < ${#value}; i++)); do both "${value:i:1}"; sleep 0.015; done; both $'\n' ;;
    part) value=${!1}; both "x ${value:0:$2}" ;;
    bytes) base64 -d <<< "$1" ;;
    large) for ((i = 0; i < 20000; i++)); do ((i % 100)) && both "line $i plain"$'\n' || both "line $i ${!1}"$'\n'; done ;;
    file) cat "$1" ;;
    stdin) cat ;;
    wait) both $'ready\n'; for ((i = 0; i < 600; i++)); do [ -e "$1" ] && break; sleep 0.1; done ;;
    tree) sleep 60 & echo "$$ $!" > "$1.new"; mv "$1.new" "$1"; wait ;;
    env) env > "$1" ;;
    args) for word in "$@"; do both "<$word>"$'\n'; done ;;
    *) exit 99 ;;
esac
exit 0
'@
        [IO.File]::WriteAllText((Join-Path $tools 'stub'), $lines.Replace("`r", '') + "`n")
        [IO.File]::WriteAllText((Join-Path $tools 'broken'), "#!/no/such/program`n")
        foreach ($file in 'stub', 'broken') { chmod +x (Join-Path $tools $file) }
    }
    # Not a program on either system: no known extension, and no right to run it.
    Set-Content -LiteralPath (Join-Path $tools 'notes.txt') -Value 'text'

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function New-Repo([string] $Origin) {
        $path = New-Folder
        git init --quiet $path
        git -C $path remote add origin $Origin
        $path
    }
    function Save([string] $Name, [string] $Value) {
        $values[$Name] = $Value
        [IO.File]::WriteAllText($env:MADE_UP_VAULT, ($values | ConvertTo-Json))
    }
    function Set-ProjectFile([object[]] $Secrets) {
        [IO.File]::WriteAllText((Join-Path $script:repo 'strongbox.json'), (@{ secrets = @($Secrets) } | ConvertTo-Json -Depth 5))
    }
    function Start-Pwsh([string[]] $Arguments) {
        # A PowerShell of its own, because the output goes to the process's streams and not to the pipeline.
        $start = [Diagnostics.ProcessStartInfo]::new($pwsh)
        foreach ($argument in @('-NoProfile', '-NonInteractive') + $Arguments) { $start.ArgumentList.Add($argument) }
        $start.WorkingDirectory = (Get-Location).ProviderPath
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        [Diagnostics.Process]::Start($start)
    }
    function Start-Session([string] $Code) {
        $path = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).ps1"
        [IO.File]::WriteAllText($path, "`$ErrorActionPreference = 'Stop'`nImport-Module '$module' -DisableNameChecking`n$Code")
        Start-Pwsh '-File', $path
    }
    function Stop-Session($Process) {
        if (-not $Process.HasExited) { $Process.Kill($true); $Process.WaitForExit() }
        $Process.Dispose()
    }
    function Read-Session($Process, [byte[]] $InputBytes = @()) {
        try {
            $output = [IO.MemoryStream]::new()
            $errors = [IO.MemoryStream]::new()
            $reads = $Process.StandardOutput.BaseStream.CopyToAsync($output), $Process.StandardError.BaseStream.CopyToAsync($errors)
            $Process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length)
            $Process.StandardInput.Close()
            if (-not [Threading.Tasks.Task]::WaitAll($reads, 90000)) { throw 'The session did not end within 90 seconds.' }
            $Process.WaitForExit()
            [pscustomobject]@{
                ExitCode = $Process.ExitCode
                Bytes    = $output.ToArray()
                Out      = [Text.Encoding]::UTF8.GetString($output.ToArray())
                Err      = [Text.Encoding]::UTF8.GetString($errors.ToArray())
            }
        } finally { Stop-Session $Process }
    }
    function Invoke-Session([string] $Code, [byte[]] $InputBytes = @()) { Read-Session (Start-Session $Code) $InputBytes }
    function Invoke-Run([string] $Arguments, [byte[]] $InputBytes = @()) { Invoke-Session "exit (Invoke-StrongboxRun $Arguments)" $InputBytes }
    function Invoke-Cli([string[]] $Words) { Read-Session (Start-Pwsh (@('-File', $cli, 'run') + $Words)) }
    function Get-ThrownError([scriptblock] $Action) {
        try { $null = & $Action } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Get-ReadCount {
        $log = "$env:MADE_UP_VAULT.reads"
        (Test-Path -LiteralPath $log) ? @(Get-Content -LiteralPath $log).Count : 0
    }
    function Assert-NeverBegan { Test-Path -LiteralPath $env:STUB_STARTED | Should -BeFalse }
}

AfterAll {
    Get-Module Strongbox -All | Remove-Module -Force
    $env:STRONGBOX_HOME = $savedHome
    $env:PATH = $savedPath
    $env:STUB_STARTED = $null
    $env:MADE_UP_VAULT = $null
}

Describe 'strongbox run' {
    BeforeEach {
        $place = New-Folder
        $env:MADE_UP_VAULT = Join-Path $place 'vault.json'
        $env:STUB_STARTED = Join-Path $place 'started'
        $env:PATH = $tools + [IO.Path]::PathSeparator + $savedPath
        $script:values = [ordered]@{}
        $script:repo = New-Repo 'https://example.invalid/owner/repo.git'
        Push-Location -LiteralPath $repo
        Save 'first' 'made-up-1'
        Save 'second' 'made-up-2'
        Save 'declared-only' 'made-up-3'
        $script:declared = @(@{ name = 'first'; env = 'FIRST' }, @{ name = 'second'; env = 'SECOND' }, @{ name = 'declared-only' })
        Set-ProjectFile $declared
    }
    AfterEach { Pop-Location }

    Context 'the output' {
        It 'masks both streams and passes on exit code <_>' -ForEach 0, 1, 37 {
            $result = Invoke-Run "-Command stub, print, FIRST, $_"
            $result.Out | Should -BeExactly "before [strongbox:first] after`n"
            $result.Err | Should -BeExactly "before [strongbox:first] after`n"
            $result.ExitCode | Should -Be $_
        }

        It 'masks a value written one byte at a time' {
            $result = Invoke-Run '-Command stub, split, FIRST'
            $result.Out | Should -BeExactly "[strongbox:first]`n"
            $result.Err | Should -BeExactly "[strongbox:first]`n"
        }

        It 'shows a last piece without a line end, and hides one that is most of a value' {
            (Invoke-Run '-Command stub, part, FIRST, 3').Out | Should -BeExactly 'x mad'
            (Invoke-Run '-Command stub, part, FIRST, 8').Out | Should -BeExactly 'x [strongbox:first]'
        }

        It 'passes on bytes that are not text unchanged' {
            $bytes = [byte[]](0..255)
            (Invoke-Run "-Command stub, bytes, '$([Convert]::ToBase64String($bytes))'").Bytes | Should -Be $bytes
        }

        It 'keeps every line of a large output on both streams' {
            $result = Invoke-Run '-Command stub, large, FIRST'
            $expected = @(foreach ($i in 0..19999) { "line $i $($i % 100 -eq 0 ? '[strongbox:first]' : 'plain')`n" }) -join ''
            $result.Out -ceq $expected | Should -BeTrue
            $result.Err -ceq $expected | Should -BeTrue
        }

        It 'hides a key of many lines in a large output' {
            $random = [Random]::new(7)
            $body = foreach ($line in 1..50) { -join $(foreach ($i in 1..64) { [char]$random.Next(65, 91) }) }
            $key = (@('-----BEGIN MADE-UP KEY-----') + $body + '-----END MADE-UP KEY-----') -join "`n"
            Save 'KEY' $key
            Set-ProjectFile (@{ name = 'KEY' }, @{ name = 'first'; env = 'FIRST' })
            $path = Join-Path $TestDrive 'large.txt'
            $plain = ("[+] a step of the build ended - no errors`n$('-' * 70)`n") * 4000
            [IO.File]::WriteAllText($path, "$plain$key`n${plain}made-up-1`n")
            $result = Invoke-Run "-Command stub, file, '$path'"
            $result.Out -ceq "$plain[strongbox:KEY]`n$plain[strongbox:first]`n" | Should -BeTrue
        }

        It 'shows output while the program still runs' {
            $signal = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $process = Start-Session "exit (Invoke-StrongboxRun -Command stub, wait, '$signal')"
            try {
                $line = $process.StandardOutput.ReadLineAsync()
                $line.Wait(60000) | Should -BeTrue
                $line.Result | Should -BeExactly 'ready'
                $process.HasExited | Should -BeFalse
                [IO.File]::WriteAllText($signal, '')
                $process.WaitForExit(60000) | Should -BeTrue
                $process.ExitCode | Should -Be 0
            } finally { Stop-Session $process }
        }

        It 'names a value too short to mask on stderr, without showing it' {
            Save 'second' 'zq7'
            $result = Invoke-Run '-Command stub, args, x'
            $result.Out | Should -BeExactly "<x>`n"
            $result.Err | Should -Match 'not masked.*second'
            $result.Err | Should -Not -Match 'zq7'
        }
    }

    Context 'the program' {
        It 'gets stdin byte for byte' {
            $bytes = [byte[]]((0..255) * 300)
            $result = Invoke-Run '-Command stub, stdin' $bytes
            [Convert]::ToBase64String($result.Bytes) | Should -BeExactly ([Convert]::ToBase64String($bytes))
        }

        It 'gets its arguments intact' {
            $arguments = 'two words', 'say "hi there"', "it's", '', '--', '-c', '*.ps1', '$HOME', 'a;b|c&d', 'back\slash\', '--name=a b', "tab`tbed", "two`nlines"
            $list = @($arguments | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ', '
            $result = Invoke-Run "-Command stub, args, $list"
            $result.Out | Should -BeExactly (@($arguments | ForEach-Object { "<$_>`n" }) -join '')
            $result.ExitCode | Should -Be 0
        }

        It 'ends when the call is stopped, and so does what it started' {
            $ids = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $process = Start-Session @"
`$shell = [powershell]::Create()
`$null = `$shell.AddScript("Set-Location '$repo'; Import-Module '$module' -DisableNameChecking; Invoke-StrongboxRun -Command stub, tree, '$ids'")
`$null = `$shell.BeginInvoke()
`$clock = [Diagnostics.Stopwatch]::StartNew()
while (-not [IO.File]::Exists('$ids') -and `$clock.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 50 }
`$both = foreach (`$id in [IO.File]::ReadAllText('$ids').Trim() -split ' ') { Get-Process -Id `$id }
[Console]::Error.WriteLine("running=`$(`$both.HasExited)")
`$shell.Stop()
[Console]::Error.WriteLine("ended=`$(`$both | ForEach-Object { `$_.WaitForExit(20000) })")
"@
            try {
                $said = $process.StandardError.ReadToEndAsync()
                $process.WaitForExit(90000) | Should -BeTrue
                $said.Result | Should -Match 'running=False False\s+ended=True True'
            } finally { Stop-Session $process }
        }

        It 'is started by its path from the current folder, and never by its bare name' {
            $env:PATH = $savedPath
            $file = $IsWindows ? 'stub.exe' : 'stub'
            $local = $IsWindows ? 'local.exe' : 'local'
            [IO.File]::Copy((Join-Path $tools $file), (Join-Path $repo $local))
            (Invoke-Run "-Command ./$local, args, x").Out | Should -BeExactly "<x>`n"
            (Get-ThrownError { Invoke-StrongboxRun -Command local, args, x }).FullyQualifiedErrorId | Should -Match '^StrongboxCommandRefused(,|$)'
        }

        It 'is not found through a relative folder on the PATH' {
            $null = New-Item -ItemType Directory -Path (Join-Path $repo 'planted')
            $file = $IsWindows ? 'stub.exe' : 'stub'
            [IO.File]::Copy((Join-Path $tools $file), (Join-Path $repo 'planted' $file))
            $env:PATH = 'planted' + [IO.Path]::PathSeparator + $savedPath
            (Get-ThrownError { Invoke-StrongboxRun -Command stub, args }).FullyQualifiedErrorId | Should -Match '^StrongboxCommandRefused(,|$)'
            Assert-NeverBegan
        }

        It 'gives an error when the system refuses to start it' {
            (Get-ThrownError { Invoke-StrongboxRun -Command broken }).FullyQualifiedErrorId | Should -Match '^StrongboxRunFailed(,|$)'
        }

        It 'is refused with <Case>, and no secret is read' -ForEach @(
            @{ Case = 'no command'; Command = @(); Says = 'name a program' }
            @{ Case = 'an empty command'; Command = @(''); Says = 'name a program' }
            @{ Case = 'a name that does not exist'; Command = 'nowhere', 'x'; Says = "'nowhere'" }
            @{ Case = 'a file that is no program'; Command = @('notes.txt'); Says = "'notes.txt'" }
            @{ Case = 'a zero byte in an argument'; Command = 'stub', "a`0b"; Says = 'zero byte' }
        ) {
            $failure = Get-ThrownError { Invoke-StrongboxRun -Command $Command }
            $failure.FullyQualifiedErrorId | Should -Match '^StrongboxCommandRefused(,|$)'
            $failure.Exception.Message | Should -Match $Says
            Get-ReadCount | Should -Be 0
            Assert-NeverBegan
        }
    }

    Context 'the secrets' {
        It 'go to the program, and not to the caller' {
            $seen = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).txt"
            $result = Invoke-Session @"
`$before = [Environment]::GetEnvironmentVariables()
`$code = Invoke-StrongboxRun -Command stub, env, '$seen'
`$after = [Environment]::GetEnvironmentVariables()
"same=`$(-not (Compare-Object @(`$before.Keys | Sort-Object) @(`$after.Keys | Sort-Object)))"
"held=`$(@(`$after.Values) -match 'made-up-\d')"
exit `$code
"@
            $result.Out | Should -Match 'same=True\s+held=\s*$'
            $child = Get-Content -LiteralPath $seen
            $child | Should -Contain 'FIRST=made-up-1'
            $child | Should -Contain 'SECOND=made-up-2'
            $child -match 'made-up-3' | Should -BeNullOrEmpty
        }

        It 'come from -Env too, which wins over the file' {
            Set-ProjectFile @(@{ name = 'absent'; env = 'FIRST' }, @{ name = 'second'; env = 'SECOND' })
            $result = Invoke-Run "-Env @{ FIRST = 'declared-only'; EXTRA = 'first' } -Command stub, print, FIRST, 0"
            $result.Out | Should -BeExactly "before [strongbox:declared-only] after`n"
            (Invoke-Run "-Env @{ FIRST = 'declared-only'; EXTRA = 'first' } -Command stub, print, EXTRA, 0").Out | Should -BeExactly "before [strongbox:first] after`n"
            (Invoke-Run "-Env @{ FIRST = 'declared-only' } -Command stub, print, SECOND, 0").Out | Should -BeExactly "before [strongbox:second] after`n"
        }

        It 'come from -Env alone outside a repo' {
            Push-Location -LiteralPath (New-Folder)
            try { $result = Invoke-Run "-Env @{ ONLY = 'first' } -Command stub, print, ONLY, 0" } finally { Pop-Location }
            $result.Out | Should -BeExactly "before [strongbox:first] after`n"
        }

        It 'are refused when neither the file nor -Env names any' {
            [IO.File]::Delete((Join-Path $repo 'strongbox.json'))
            $failure = Get-ThrownError { Invoke-StrongboxRun -Command stub, args }
            $failure.FullyQualifiedErrorId | Should -Match '^StrongboxRunRefused(,|$)'
            $failure.Exception.Message | Should -Match '--env.*strongbox\.json'
            Assert-NeverBegan
        }

        It 'are refused for <Case>, without repeating it' -ForEach @(
            @{ Case = 'a bad variable name'; Given = @{ 'made-up name' = 'first' } }
            @{ Case = 'a blank secret name'; Given = @{ WRONG = ' ' } }
        ) {
            $failure = Get-ThrownError { Invoke-StrongboxRun -Env $Given -Command stub, args }
            $failure.FullyQualifiedErrorId | Should -Match '^StrongboxRunRefused(,|$)'
            $failure.Exception.Message | Should -Not -Match 'made-up name|WRONG'
            Assert-NeverBegan
        }

        It 'hide a global one of the same name where the project has its own' {
            Save 'first::owner/repo' 'made-up-4'
            (Invoke-Run '-Command stub, print, FIRST, 0').Out | Should -BeExactly "before [strongbox:first::owner/repo] after`n"
        }

        It 'start nothing when some are absent, and each is named' {
            Set-ProjectFile ($declared + @(@{ name = 'absent-1'; env = 'ONE' }, @{ name = 'absent-2'; env = 'TWO' }))
            Save 'blank' ''
            $failure = Get-ThrownError { Invoke-StrongboxRun -Env @{ THREE = 'absent-3'; FOUR = 'blank' } -Command stub, print, FIRST, 0 }
            $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSecretAbsent(,|$)'
            foreach ($name in 'absent-1', 'absent-2', 'absent-3', 'blank') { $failure.Exception.Message | Should -Match "'$name'" }
            Assert-NeverBegan
        }

        It 'are left out when optional and absent, and named on stderr' {
            Set-ProjectFile ($declared + @(@{ name = 'absent'; env = 'MAYBE'; optional = $true }))
            $result = Invoke-Run '-Command stub, args, x'
            $result.Out | Should -BeExactly "<x>`n"
            $result.Err | Should -Match 'optional.*MAYBE'
        }

        It 'are read once for two variables' {
            Set-ProjectFile @(@{ name = 'first'; env = 'ONE' }, @{ name = 'FIRST'; env = 'TWO' })
            (Invoke-Run '-Command stub, print, TWO, 0').Out | Should -BeExactly "before [strongbox:first] after`n"
            Get-ReadCount | Should -Be 1
        }

        It 'are refused by name when a value <Case>' -ForEach @(
            @{ Case = 'holds a zero byte'; Value = "made-up-1`0made-up-2" }
            @{ Case = 'is longer than a Windows variable can be'; Value = 'made-up-1' * 4000 }
        ) {
            if (-not $IsWindows -and -not $Value.Contains([char]0)) {
                Set-ItResult -Skipped -Because 'the limit is one of Windows'
                return
            }
            Save 'first' $Value
            $Error.Clear()
            $failure = Get-ThrownError { Invoke-StrongboxRun -Command stub, args }
            $failure.FullyQualifiedErrorId | Should -Match '^StrongboxValueRefused(,|$)'
            $failure.Exception.Message | Should -Match "'first'"
            ($Error | Out-String) + ($Error | Format-List * -Force | Out-String) | Should -Not -Match 'made-up-\d'
            Assert-NeverBegan
        }
    }

    Context 'the command' {
        It 'masks the self-test value and exits 3' {
            Save 'tools.StrongboxSelfTest' 'made-up-self-test'
            $result = Invoke-Cli '--env', 'CHECK=tools.StrongboxSelfTest', 'stub', 'print', 'CHECK', '3'
            $result.Out | Should -BeExactly "before [strongbox:tools.StrongboxSelfTest] after`n"
            $result.Err | Should -BeExactly "before [strongbox:tools.StrongboxSelfTest] after`n"
            $result.ExitCode | Should -Be 3
        }

        It 'takes --env more than once, in both forms' {
            $words = '--env', 'ONE=first', '--env=TWO=second', '--', 'stub', 'print'
            (Invoke-Cli ($words + 'ONE', '0')).Out | Should -BeExactly "before [strongbox:first] after`n"
            (Invoke-Cli ($words + 'TWO', '0')).Out | Should -BeExactly "before [strongbox:second] after`n"
        }

        It 'passes arguments on unchanged' {
            $arguments = 'two words', 'say "hi"', '--', '', '-p:A=B', '--env', 'X=y', '-c', '--help', '007', 'a,b', '-q:', 'z'
            $result = Invoke-Cli (@('--', 'stub', 'args') + $arguments)
            $result.Out | Should -BeExactly (@($arguments | ForEach-Object { "<$_>`n" }) -join '')
            $result.ExitCode | Should -Be 0
        }

        It 'passes arguments on through the function of the PowerShell profile' {
            $line = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Install-StrongboxCli.ps1')) -match '^function strongbox '
            $line | Should -HaveCount 1
            $function = $line[0].Replace('$scriptPath', $cli)
            $result = Invoke-Session "$function`nstrongbox run -- stub args log -- file -p:A=B '' 'say `"hi`"' 007`nexit `$LASTEXITCODE"
            $result.Err | Should -BeExactly $result.Out
            $result.Out | Should -BeExactly "<log>`n<-->`n<file>`n<-p:A=B>`n<>`n<say `"hi`">`n<007>`n"
        }

        It 'puts a word together again that PowerShell cut, as typed <Case>' -ForEach @(
            @{ Case = 'in a call'; Code = "strongbox run stub args {0}" }
            @{ Case = 'after a --'; Code = "strongbox run -- stub args {0}" }
            @{ Case = 'through a second such function'; Code = "function outer { strongbox @args }`nouter run -- stub args {0}" }
        ) {
            $typed = "-a.b:c -p:A=B '-q:' z -v: w 'a'b -a[b] -Dfoo=1.2 -n:007 -C . -x`"y z`""
            $result = Invoke-Session "function strongbox { & '$cli' @args }`n$($Code.Replace('{0}', $typed))`nexit `$LASTEXITCODE"
            $words = '-a.b:c', '-p:A=B', '-q:', 'z', '-v:', 'w', 'ab', '-a[b]', '-Dfoo=1.2', '-n:007', '-C', '.', '-xy z'
            $result.Out | Should -BeExactly (@($words | ForEach-Object { "<$_>`n" }) -join '')
        }

        It 'passes the words of a list on as they are' {
            $result = Invoke-Session "`$words = '-C', '.', '-I', '../x', '-a.b:c'`n& '$cli' run -- stub args @words"
            $result.Out | Should -BeExactly "<-C>`n<.>`n<-I>`n<../x>`n<-a.b:c>`n"
        }

        It 'refuses a word that may have been cut: <Code>' -ForEach @(
            @{ Code = 'function build { param($Config) strongbox run -- stub args @args }; build release -Dzq7=1.2 @extra' }
            @{ Code = 'function outer { param($First) strongbox run -- stub args @args }; outer 1 -a.b @extra' }
            @{ Code = 'function outer { param($Dir) strongbox run -- stub args @args }; outer -Dir d -a.b @extra' }
            @{ Code = 'function outer { $f, $args = $args; strongbox run -- stub args @args }; outer p -a.b @extra' }
            @{ Code = 'function outer { param($First) strongbox run -- stub args @args }; outer 1 -p:zq7' }
            @{ Code = 'function outer { param($First) strongbox run -- stub args @args }; outer 1 -I./zq7' }
            @{ Code = 'function outer { $copy = $args; strongbox run -- stub args @copy }; outer -I./zq7' }
            @{ Code = 'function outer { param([Parameter(ValueFromRemainingArguments)] $w) strongbox run -- stub args @w }; outer x -a.b' }
            @{ Code = 'strongbox run -- stub args -I./zq7 @extra' }
            @{ Code = 'strongbox run -- stub args -a{b}' }
            @{ Code = '$words = "-a", ".zq7"; strongbox run -- stub args @words' }
        ) {
            $result = Invoke-Session "function strongbox { & '$cli' @args }`n`$extra = '--verbose', 'file'`n$Code"
            $result.ExitCode | Should -Be 1
            $result.Out | Should -BeExactly ''
            $said = $result.Err -replace '\e\[[\d;]*m' -replace '[\s|]+', ' '
            $said | Should -Match 'PowerShell may have cut a word in two'
            $said | Should -Not -Match 'zq7'
            Assert-NeverBegan
        }

        It 'gives the program exactly the typed words or starts nothing, for generated calls' {
            # In this copy the module only shows what the program would get, so that one session can make every call.
            $fake = New-Folder
            Copy-Item -LiteralPath (Join-Path $copy 'bin') -Destination $fake -Recurse
            $null = New-Item -ItemType Directory -Path (Join-Path $fake 'Strongbox')
            Set-Content -LiteralPath (Join-Path $fake 'Strongbox' 'Strongbox.psd1') -Value "@{ RootModule = 'Strongbox.psm1'; ModuleVersion = '1.0.0'; FunctionsToExport = '*' }"
            Set-Content -LiteralPath (Join-Path $fake 'Strongbox' 'Strongbox.psm1') -Value 'function Invoke-StrongboxRun { param($Env, $Command) $global:got = $Command; 0 }'

            $random = [Random]::new(20261229)
            $pick = { param($From) $From[$random.Next($From.Count)] }
            # Each as it is typed, and as it should arrive.
            $plain = @(@('file', 'file'), @("'a b'", 'a b'), @('-c', '-c'), @('--k:v', '--k:v'), @('--a.b', '--a.b'), @('007', '007'), @('1.50', '1.50'), @("'-q.r'", '-q.r'), @('$var', 'value'), @('"x$var"', 'xvalue'), @('.', '.'), @('../up', '../up'))
            $cut = @(@('-a.b', '-a.b'), @('-p:A=B', '-p:A=B'), @('-D=1.2', '-D=1.2'), @('-I./x', '-I./x'), @('-a[0]', '-a[0]'), @("'a'b", 'ab'), @('-p:$var', '-p:value'), @('-n:007', '-n:007'))
            $shapes = @(
                @{ Head = 'strongbox run -- x'; Before = '' }
                @{ Head = 'strongbox run x'; Before = '' }
                @{ Head = '& $cli run x'; Before = '' }
                @{ Head = 'handOn run -- x'; Before = 'function handOn { strongbox @args }' }
                @{ Head = 'outer'; Before = 'function outer { strongbox run -- x @args }' }
                @{ Head = 'outer first'; Before = 'function outer { param($One) strongbox run -- x @args }' }
                @{ Head = 'outer -One first'; Before = 'function outer { param($One) strongbox run -- x @args }' }
                @{ Head = 'outer first'; Before = 'function outer { $args = @($args | Select-Object -Skip 1); strongbox run -- x @args }' }
                @{ Head = 'outer first run x'; Before = 'function outer { $args = @($args | Select-Object -Skip 1); strongbox @args }' }
                @{ Head = 'outer'; Before = 'function outer { $copy = $args; strongbox run -- x @copy }' }
                @{ Head = 'outer'; Before = 'function outer { param([Parameter(ValueFromRemainingArguments)] $Zzz) strongbox run -- x @Zzz }' }
            )
            $cases = foreach ($i in 1..900) {
                $shape = & $pick $shapes
                $typed = [Collections.Generic.List[string]]::new()
                $wanted = [Collections.Generic.List[string]]::new()
                $wanted.Add('x')
                $hasCut = $false
                foreach ($j in 0..$random.Next(5)) {
                    switch ($random.Next(8)) {
                        { $_ -lt 5 } { $word = & $pick $plain; $typed.Add($word[0]); $wanted.Add($word[1]); break }
                        { $_ -lt 7 } { $word = & $pick $cut; $typed.Add($word[0]); $wanted.Add($word[1]); $hasCut = $true; break }
                        default { $typed.Add('@extra'); $wanted.Add('--verbose'); $wanted.Add('more') }
                    }
                }
                [pscustomobject]@{ Code = "$($shape.Before)`n$($shape.Head) $($typed -join ' ')"; Wanted = $wanted -join '|'; HasCut = $hasCut }
            }
            $list = Join-Path $fake 'cases.json'
            [IO.File]::WriteAllText($list, (ConvertTo-Json @($cases)))
            $result = Invoke-Session @"
`$cli = '$(Join-Path $fake 'bin' 'strongbox.ps1')'
function strongbox { & `$cli @args }
`$var = 'value'
`$extra = '--verbose', 'more'
`$counts = @{ whole = 0; joined = 0; refused = 0 }
foreach (`$case in Get-Content -LiteralPath '$list' -Raw | ConvertFrom-Json) {
    `$global:got = `$null
    `$failure = `$null
    try { & ([scriptblock]::Create(`$case.Code)) } catch { `$failure = "`$_" }
    if (`$null -ne `$global:got) {
        if ((`$global:got -join '|') -cne `$case.Wanted) { "WRONG `$(`$case.Code) GOT `$(`$global:got -join '|')" }
        `$counts[(`$case.HasCut ? 'joined' : 'whole')]++
    } elseif (`$failure -match 'may have cut a word in two') { `$counts.refused++ } elseif (`$failure -notmatch 'parameter name .* is ambiguous') { "FAILED `$(`$case.Code): `$failure" }
}
"whole=`$(`$counts.whole -gt 100) joined=`$(`$counts.joined -gt 50) refused=`$(`$counts.refused -gt 50)"
"@
            $result.Out.Trim() | Should -BeExactly 'whole=True joined=True refused=True'
        }

        It 'sets the exit code in the session of its caller, which goes on' {
            $result = Invoke-Session "& '$cli' run stub print FIRST 3`n`"code `$LASTEXITCODE`""
            $result.Out | Should -Match '^before \[strongbox:first\] after\ncode 3\s*$'
        }

        It 'refuses <Case>, and exits 1' -ForEach @(
            @{ Case = 'no program'; Words = @(); Says = 'Usage: strongbox run' }
            @{ Case = 'a -- with nothing after it'; Words = @('--'); Says = 'Usage: strongbox run' }
            @{ Case = '--env with nothing after it'; Words = @('--env'); Says = '--env needs VAR=secret.name' }
            @{ Case = '--env without a secret'; Words = '--env', 'zq7', 'stub', 'args'; Says = '--env needs VAR=secret.name' }
            @{ Case = 'another option'; Words = '--zq7', 'stub', 'args'; Says = 'an option this command does not have' }
        ) {
            $result = Invoke-Cli $Words
            $result.ExitCode | Should -Be 1
            $result.Out | Should -BeExactly ''
            $said = $result.Err -replace '\e\[[\d;]*m' -replace '[\s|]+', ' '
            $said | Should -Match ([regex]::Escape($Says))
            $said | Should -Not -Match 'zq7'
            Assert-NeverBegan
        }

        It 'says in the help how a -- reaches the program in PowerShell' {
            $result = Read-Session (Start-Pwsh '-File', $cli, 'help')
            $result.Out | Should -Match "In PowerShell, a '--'"
            $result.Out | Should -Match 'strongbox run -- git log -- file'
        }
    }

    Context 'on Windows' {
        BeforeEach {
            if (-not $IsWindows) { Set-ItResult -Skipped -Because 'these kinds of program exist on Windows only' }
        }

        It 'masks both streams of <Program> and passes on exit code <Code>' -ForEach @(
            foreach ($program in 'batch', 'script') { foreach ($code in 0, 1, 37) { @{ Program = $program; Code = $code } } }
        ) {
            $result = Invoke-Run "-Command $Program, print, FIRST, $Code"
            $result.Out | Should -BeExactly "before [strongbox:first] after`n"
            $result.Err | Should -BeExactly "before [strongbox:first] after`n"
            $result.ExitCode | Should -Be $Code
        }

        It 'masks a value written in code page <Page>' -ForEach @(@{ Page = 1200 }, @{ Page = 1252 }, @{ Page = 437 }) {
            Save 'first' "caf$([char]0xE9)-made-up"
            $result = Invoke-Run "-Command stub, encoded, FIRST, $Page"
            [Text.Encoding]::GetEncoding($Page).GetString($result.Bytes) | Should -BeExactly '<[strongbox:first]>'
        }

        It 'passes arguments to <_> intact' -ForEach 'stub', 'batch', 'script' {
            $arguments = 'two words', 'say "hi there"', '"', 'a" & echo b', '%PATH%', '100%', 'a^b|c<d>e!f&g', 'back\slash\', 'quote\"d', "it's", '', '*.ps1', '--name=a b', "tab`tbed", 'log', '--', 'file'
            $list = @($arguments | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ', '
            $result = Invoke-Run "-Command $_, args, $list"
            $result.Out | Should -BeExactly (@($arguments | ForEach-Object { "<$_>`n" }) -join '')
            $result.ExitCode | Should -Be 0
        }

        It 'passes a script to Git''s bash in <Folder> intact' -ForEach @(@{ Folder = 'bin' }, @{ Folder = 'usr\bin' }) {
            # git --exec-path is <Git>/mingw64/libexec/git-core, whichever git.exe is first on the PATH.
            $env:PATH = "$([IO.Path]::GetFullPath("$(git --exec-path)\..\..\..\$Folder"));$env:PATH"
            $script = 'printf "%s|" "$FIRST" "a\\b" ''c  d'' ''e\\f'' *.none'
            $result = Invoke-Run "-Command bash, '-c', '$($script.Replace("'", "''"))'"
            $result.Err | Should -BeExactly ''
            $result.Out | Should -BeExactly '[strongbox:first]|a\b|c  d|e\\f|*.none|'
        }

        It 'starts a program without its extension by a path with a backslash' {
            [IO.File]::Copy((Join-Path $tools 'stub.exe'), (Join-Path $repo 'local.exe'))
            (Invoke-Run '-Command .\local, args, x').Out | Should -BeExactly "<x>`n"
        }

        It 'starts a .cmd in a folder with percent signs and an ampersand' {
            $folder = (New-Item -ItemType Directory -Path (Join-Path $repo '50%PATH% & more')).FullName
            foreach ($file in 'stub.exe', 'batch.cmd') { [IO.File]::Copy((Join-Path $tools $file), (Join-Path $folder $file)) }
            (Invoke-Run "-Command '.\50%PATH% & more\batch', args, x").Out | Should -BeExactly "<x>`n"
        }

        It 'refuses <Case>' -ForEach @(
            @{ Case = 'a line break in an argument to a .cmd'; Command = 'batch', "a`nb"; Says = 'line break' }
            @{ Case = 'arguments too long for a .cmd'; Command = 'batch', ('a' * 9000); Says = 'too long' }
            @{ Case = 'arguments too long for Windows'; Command = 'stub', ('a' * 33000); Says = 'too long' }
        ) {
            $failure = Get-ThrownError { Invoke-StrongboxRun -Command $Command }
            $failure.FullyQualifiedErrorId | Should -Match '^StrongboxCommandRefused(,|$)'
            $failure.Exception.Message | Should -Match $Says
            Get-ReadCount | Should -Be 0
            Assert-NeverBegan
        }
    }

    Context 'on Linux' {
        BeforeEach {
            if ($IsWindows) { Set-ItResult -Skipped -Because 'these kinds of program exist on Linux only' }
        }

        It 'masks what sh prints and passes on its exit code' {
            $result = Invoke-Run "-Command sh, '-c', 'echo `"`$FIRST`"; echo `"`$1`" >&2; exit 3', name, 'a  `$HOME *'"
            $result.Out | Should -BeExactly "[strongbox:first]`n"
            $result.Err | Should -BeExactly "a  `$HOME *`n"
            $result.ExitCode | Should -Be 3
        }

        It 'masks what a binary prints and passes on its exit code' {
            (Invoke-Run '-Command printenv, FIRST').Out | Should -BeExactly "[strongbox:first]`n"
            (Invoke-Run '-Command printenv, NOT_THERE').ExitCode | Should -Be 1
        }

        It 'tells variables apart by case' {
            $code = '$given = [hashtable]::new([StringComparer]::Ordinal); $given.first = "second"; exit (Invoke-StrongboxRun -Env $given -Command printenv, FIRST, first)'
            (Invoke-Session $code).Out | Should -BeExactly "[strongbox:first]`n[strongbox:second]`n"
        }
    }
}
