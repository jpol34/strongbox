#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedPath = $env:PATH
    $script:savedClaude = $env:CLAUDECODE
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    $script:module = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $module -Force

    # The first argument of the stub says what it does. It leaves the file named by STUB_STARTED, when that is set.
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
    $script:tools = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'the tools')).FullName
    $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $tools 'stub.exe')" $source
    if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
    Set-Content -LiteralPath (Join-Path $tools 'batch.cmd') -Value "@ECHO off`r`n`"%~dp0stub.exe`" %*"
    Set-Content -LiteralPath (Join-Path $tools 'script.ps1') -Value '& "$PSScriptRoot\stub.exe" @args; exit $LASTEXITCODE'
    Set-Content -LiteralPath (Join-Path $tools 'broken.exe') -Value 'not a program'
    Set-Content -LiteralPath (Join-Path $tools 'notes.txt') -Value 'text'
    $script:gitFolder = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source

    # A made-up key of 52 lines, nine one-line values, and ordinary output with ruled lines, as test runners print.
    function New-KeyText {
        $random = [Random]::new(7)
        $letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
        $body = foreach ($line in 1..50) { -join $(foreach ($i in 1..64) { $letters[$random.Next(64)] }) }
        (@('-----BEGIN MADE-UP KEY-----') + $body + '-----END MADE-UP KEY-----') -join "`n"
    }
    function New-ValueSet {
        $values = [ordered]@{ KEY = New-KeyText }
        foreach ($i in 1..9) { $values["V$i"] = "made-up-value-$i-$('x' * $i)" }
        $values
    }
    function New-OrdinaryText([int] $Length) {
        $block = (@(foreach ($i in 1..12) { "[+] step $i of the build ended in $($i * 37) ms - no errors" }) + ('-' * 70) -join "`n") + "`n"
        ($block * [Math]::Ceiling($Length / $block.Length)).Substring(0, $Length)
    }
    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function Save([string] $Name, [string] $Value) {
        InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value } { Save-StrongboxRecord -Name $N -Value $V }
    }
    function Set-ProjectFile([object[]] $Secrets, [string[]] $Pod = @(), [string[]] $Api = @()) {
        $file = @{
            secrets = @($Secrets)
            targets = @{
                pod = @{ kind = 'run'; secrets = @($Pod) }
                api = @{ kind = 'railway'; project = 'made-up-id'; environment = 'production'; service = 'api'; secrets = @($Api) }
            }
        }
        [IO.File]::WriteAllText((Join-Path $script:repo 'strongbox.json'), ($file | ConvertTo-Json -Depth 5))
    }
    function Start-Session([string] $Code) {
        # A PowerShell of its own, because the output goes to the process's streams and not to the pipeline.
        $path = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).ps1"
        [IO.File]::WriteAllText($path, "`$ErrorActionPreference = 'Stop'`nImport-Module '$module'`n$Code")
        $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $path) { $start.ArgumentList.Add($argument) }
        $start.WorkingDirectory = (Get-Location).ProviderPath
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        [Diagnostics.Process]::Start($start)
    }
    function Stop-Session($Process) {
        if (-not $Process.HasExited) { $Process.Kill($true); $Process.WaitForExit() }
        $Process.Dispose()
    }
    function Invoke-Session([string] $Code, [byte[]] $InputBytes = @()) {
        $process = Start-Session $Code
        try {
            $output = [IO.MemoryStream]::new()
            $errors = [IO.MemoryStream]::new()
            $reads = $process.StandardOutput.BaseStream.CopyToAsync($output), $process.StandardError.BaseStream.CopyToAsync($errors)
            $process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length)
            $process.StandardInput.Close()
            if (-not [Threading.Tasks.Task]::WaitAll($reads, 90000)) { throw 'The session did not end within 90 seconds.' }
            $process.WaitForExit()
            [pscustomobject]@{
                ExitCode = $process.ExitCode
                Bytes    = $output.ToArray()
                Out      = [Text.Encoding]::UTF8.GetString($output.ToArray())
                Err      = [Text.Encoding]::UTF8.GetString($errors.ToArray())
            }
        } finally { Stop-Session $process }
    }
    function Invoke-Run([string] $Arguments, [byte[]] $InputBytes = @()) { Invoke-Session "exit (Invoke-StrongboxRun $Arguments)" $InputBytes }
    function Get-States { @(Get-StrongboxSentList | Sort-Object Name, State | ForEach-Object { "$($_.Name)=$($_.State)" }) -join '; ' }
    function Get-ThrownError([scriptblock] $Action) {
        try { $null = & $Action } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Get-ReadCount {
        $log = Join-Path $env:STRONGBOX_HOME 'reads.log'
        (Test-Path -LiteralPath $log) ? @(Get-Content -LiteralPath $log).Count : 0
    }
    function Assert-NeverBegan {
        Test-Path -LiteralPath $env:STUB_STARTED | Should -BeFalse
        @(Get-StrongboxSentList) | Should -HaveCount 0
    }
    function New-TestStore {
        $env:STRONGBOX_HOME = New-Folder
        $env:STUB_STARTED = Join-Path $env:STRONGBOX_HOME 'started'
        $env:CLAUDECODE = $null
        $env:PATH = "$tools;$gitFolder"
        InModuleScope Strongbox { Initialize-StrongboxStore }
        $script:repo = New-Folder
        git init --quiet $repo
        git -C $repo remote add origin 'https://example.invalid/owner/repo.git'
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
    $env:PATH = $savedPath
    $env:CLAUDECODE = $savedClaude
    $env:STUB_STARTED = $null
}

Describe 'Masking' {
    BeforeAll {
        # Feeds the chunks one by one, and returns what is shown as text in the given encoding.
        function Hide([Collections.IDictionary] $Secrets, [byte[][]] $Chunks, [Text.Encoding] $Encoding = [Text.Encoding]::UTF8) {
            $shown = InModuleScope Strongbox -Parameters @{ S = $Secrets; C = $Chunks } {
                $mask = New-StrongboxMask @($S.Keys | ForEach-Object { [pscustomobject]@{ Name = $_; Value = $S[$_] } })
                $state = New-StrongboxMaskState
                $text = foreach ($chunk in $C) { Hide-StrongboxValue -Mask $mask -State $state -Text ([Text.Encoding]::Latin1.GetString($chunk)) }
                (@($text) -join '') + (Hide-StrongboxValue -Mask $mask -State $state -Text '' -Final)
            }
            $Encoding.GetString([Text.Encoding]::Latin1.GetBytes($shown))
        }
        function Split-Bytes([byte[]] $Bytes) { foreach ($byte in $Bytes) { , [byte[]]@($byte) } }
        # The text whole, one byte at a time, and cut in two at every place must show the same.
        function Assert-Hidden([Collections.IDictionary] $Secrets, [string] $Text, [string] $Expected) {
            $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
            Hide $Secrets @(, $bytes) | Should -BeExactly $Expected
            Hide $Secrets (Split-Bytes $bytes) | Should -BeExactly $Expected
            for ($at = 1; $at -lt $bytes.Length; $at++) {
                Hide $Secrets @([byte[]]$bytes[0..($at - 1)], [byte[]]$bytes[$at..($bytes.Length - 1)]) | Should -BeExactly $Expected
            }
        }
    }

    It 'hides <Case>, however the output is split' -ForEach @(
        @{ Case = 'a value between other text'; Secrets = @{ A = 'made-up-1' }; Text = 'x made-up-1 y'; Expected = 'x [strongbox:A] y' }
        @{ Case = 'a value after a false start'; Secrets = @{ A = 'mamade' }; Text = 'mamamade!'; Expected = 'ma[strongbox:A]!' }
        @{ Case = 'the same value twice in a row'; Secrets = @{ A = 'made-up-1' }; Text = 'made-up-1made-up-1'; Expected = '[strongbox:A][strongbox:A]' }
        @{ Case = 'a value inside another'; Secrets = [ordered]@{ A = 'inner'; B = 'xxinneryy' }; Text = 'xxinneryy inner xxinnery!'; Expected = '[strongbox:B] [strongbox:A] xx[strongbox:A]y!' }
        @{ Case = 'a value that starts another'; Secrets = [ordered]@{ A = 'made'; B = 'made-up' }; Text = 'made-up made-ux made.'; Expected = '[strongbox:B] [strongbox:A]-ux [strongbox:A].' }
        @{ Case = 'two values that overlap'; Secrets = [ordered]@{ A = 'xxab'; B = 'abyy' }; Text = '-xxabyy-'; Expected = '-[strongbox:A][strongbox:B]-' }
        @{ Case = 'a value that overlaps itself'; Secrets = @{ A = 'aaaa' }; Text = 'aaaaaaaaab'; Expected = '[strongbox:A]b' }
        @{ Case = 'one value under two names'; Secrets = [ordered]@{ A = 'made-up-1'; B = 'made-up-1' }; Text = 'made-up-1'; Expected = '[strongbox:A]' }
        @{ Case = 'a value that is part of a mask'; Secrets = [ordered]@{ A = 'strongbox'; B = 'made-up-1' }; Text = 'made-up-1'; Expected = '[strongbox:B]' }
        @{ Case = 'a value of several lines'; Secrets = @{ A = "line one`nab`nline two`n" }; Text = "<line one`nab`nline two`n>"; Expected = "<[strongbox:A]`n>" }
        @{ Case = 'its lines with other line ends'; Secrets = @{ A = "line one`nab`nline two" }; Text = "<line one`r`nab`r`nline two>"; Expected = '<[strongbox:A]>' }
        @{ Case = 'its lines with doubled carriage returns'; Secrets = @{ A = "line one`r`nab`r`nline two" }; Text = "<line one`r`r`nab`r`r`nline two>"; Expected = '<[strongbox:A]>' }
        @{ Case = 'its lines one at a time'; Secrets = @{ A = "line one`n  line two`nline three" }; Text = "1: line two`n2: line one`n"; Expected = "1: [strongbox:A]`n2: [strongbox:A]`n" }
        @{ Case = 'a value printed without its outer spaces'; Secrets = @{ A = " made-up-1`r`n" }; Text = '<made-up-1>'; Expected = '<[strongbox:A]>' }
        @{ Case = 'a value in other alphabets'; Secrets = @{ A = "$([char]0x4E2D)$([char]0xE9)xy" }; Text = "$([char]0x4E2D)$([char]0xE9)xy $([char]0x4E2D)$([char]0xE9)!"; Expected = "[strongbox:A] $([char]0x4E2D)$([char]0xE9)!" }
    ) {
        Assert-Hidden $Secrets $Text $Expected
    }

    It 'shows a last piece that only looks like the start of a value' {
        Assert-Hidden @{ A = 'made-up-1' } 'a mad' 'a mad'
    }

    It 'hides a value cut off after four characters or more by the end of the output' {
        Assert-Hidden @{ A = 'made-up-1' } 'a made' 'a [strongbox:A]'
        Assert-Hidden @{ A = "line one`nline two" } "line one`n" "[strongbox:A]`n"
    }

    It 'hides a value written in code page <Page>' -ForEach @(@{ Page = 1200 }, @{ Page = 1252 }, @{ Page = 437 }) {
        $encoding = [Text.Encoding]::GetEncoding($Page)
        $value = "caf$([char]0xE9)-made-up"
        $bytes = $encoding.GetBytes("x $value y")
        Hide @{ A = $value } @(, $bytes) $encoding | Should -BeExactly 'x [strongbox:A] y'
        Hide @{ A = $value } (Split-Bytes $bytes) $encoding | Should -BeExactly 'x [strongbox:A] y'
    }

    It 'hides a value whose characters the code page lacks' {
        $marks = [Text.Encoding]::GetEncoding(437, [Text.EncoderFallback]::ReplacementFallback, [Text.DecoderFallback]::ReplacementFallback)
        $value = "made$([char]0x4E2D)$([char]0x2014)up-1"
        foreach ($encoding in $marks, [Text.Encoding]::GetEncoding(437)) {
            Hide @{ A = $value } @(, $encoding.GetBytes("x $value y")) $encoding | Should -BeExactly 'x [strongbox:A] y'
        }
    }

    It 'names the values too short to hide and hides the others' {
        $short = InModuleScope Strongbox {
            (New-StrongboxMask @([pscustomobject]@{ Name = 'A'; Value = 'abc' }, [pscustomobject]@{ Name = 'B'; Value = " ab `n" }, [pscustomobject]@{ Name = 'C'; Value = 'abcd' })).Short
        }
        $short | Should -BeExactly @('A', 'B')
        Assert-Hidden ([ordered]@{ A = 'abc'; C = 'abcd' }) 'abc abcd' 'abc [strongbox:C]'
    }

    It 'names a value of several lines when no line is long enough to hide alone' {
        $short = InModuleScope Strongbox {
            (New-StrongboxMask @([pscustomobject]@{ Name = 'A'; Value = "abc`ndef`r`n ghi " }, [pscustomobject]@{ Name = 'B'; Value = "ab`nlong enough" })).Short
        }
        $short | Should -BeExactly @('A')
        Assert-Hidden @{ A = "abc`ndef" } "abc`ndef abc" '[strongbox:A] abc'
    }

    It 'shows the same as a plain search of the whole output, for generated values, output and splits' {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
public static class PlainMask {
    // Tries every piece at every place. A piece cut off by the end counts at its longest start only.
    public static string Hide(string text, string[] pieces, string[] masks, int[] starts) {
        var shown = new StringBuilder();
        var cutOff = new bool[pieces.Length];
        string mask = null;
        int end = 0;
        for (int at = 0; at < text.Length; at++) {
            int best = 0, left = text.Length - at;
            string bestMask = null;
            for (int i = 0; i < pieces.Length; i++) {
                int length = 0;
                if (left >= pieces[i].Length) {
                    if (string.CompareOrdinal(text, at, pieces[i], 0, pieces[i].Length) == 0) { length = pieces[i].Length; }
                } else if (!cutOff[i] && string.CompareOrdinal(text, at, pieces[i], 0, left) == 0) {
                    cutOff[i] = true;
                    if (left >= starts[i]) { length = left; }
                }
                if (length > best) { best = length; bestMask = masks[i]; }
            }
            if (at >= end) { mask = null; }
            if (at + best > end) {
                if (mask != bestMask) { mask = bestMask; shown.Append(mask); }
                end = at + best;
            }
            if (at >= end) { shown.Append(text[at]); }
        }
        return shown.ToString();
    }
}
'@
        $random = [Random]::new(20261225)
        $differing = foreach ($round in 1..300) {
            # Few letters and long repeats make overlaps, false starts and values that share a start.
            $letters = @('ab', "a-`n", "ab-`r`n", 'a', "-ABCDEFGH`n")[$random.Next(5)]
            $values = [Collections.Generic.List[string]]::new()
            foreach ($i in 0..$random.Next(3)) {
                $value = ''
                if ($values.Count -and $random.Next(2)) { $value = $values[0].Substring(0, $random.Next($values[0].Length)) }
                foreach ($j in 0..$random.Next(6)) { $value += [string]$letters[$random.Next($letters.Length)] * $random.Next(1, @(3, 45)[$random.Next(2)]) }
                $values.Add($value)
            }
            $text = ''
            foreach ($i in 0..$random.Next(8)) {
                $value = $values[$random.Next($values.Count)]
                $from = $random.Next(3) ? 0 : $random.Next($value.Length)
                $text += $value.Substring($from, $random.Next(2) ? $value.Length - $from : $random.Next($value.Length - $from + 1))
                if (-not $random.Next(3)) { $text += @('x', "`n", 'a', '--')[$random.Next(4)] }
            }
            # A program may write UTF-16, where a split can fall inside a character.
            if (-not $random.Next(4)) { $text = [Text.Encoding]::Latin1.GetString([Text.Encoding]::Unicode.GetBytes($text)) }
            $cuts = @(foreach ($i in 0..$random.Next(6)) { $random.Next($text.Length + 1) }) + 0 + $text.Length | Sort-Object
            $same = InModuleScope Strongbox -Parameters @{ V = $values; T = $text; C = $cuts } {
                $number = 0
                $mask = New-StrongboxMask @($V | ForEach-Object { [pscustomobject]@{ Name = "N$(($number++))"; Value = $_ } })
                $expected = [PlainMask]::Hide($T, [string[]]@($mask.Pieces.Text), [string[]]@($mask.Pieces.Mask), [int[]]@($mask.Pieces.Start))
                $state = New-StrongboxMaskState
                $split = for ($i = 1; $i -lt $C.Count; $i++) { Hide-StrongboxValue -Mask $mask -State $state -Text $T.Substring($C[$i - 1], $C[$i] - $C[$i - 1]) }
                $split = (@($split) -join '') + (Hide-StrongboxValue -Mask $mask -State $state -Text '' -Final)
                $whole = Hide-StrongboxValue -Mask $mask -State (New-StrongboxMaskState) -Text $T -Final
                $split -ceq $expected -and $whole -ceq $expected
            }
            if (-not $same) { $round }
        }
        $differing | Should -BeNullOrEmpty
    }

    It 'keeps up with <Case> while it looks for a key of many lines' -ForEach @(
        @{ Case = '1 MB of ordinary output'; Dashes = $false; Length = 1MB }
        @{ Case = '100 KB of dashes'; Dashes = $true; Length = 100KB }
    ) {
        $text = $Dashes ? '-' * $Length : (New-OrdinaryText $Length)
        $result = InModuleScope Strongbox -Parameters @{ S = New-ValueSet; T = $text } {
            $mask = New-StrongboxMask @($S.Keys | ForEach-Object { [pscustomobject]@{ Name = $_; Value = $S[$_] } })
            $state = New-StrongboxMaskState
            $watch = [Diagnostics.Stopwatch]::StartNew()
            # 4 KB is what a pipe hands over at a time. About a second is enough; the limit leaves room for a busy machine.
            $shown = for ($at = 0; $at -lt $T.Length -and $watch.Elapsed.TotalSeconds -lt 20; $at += 4096) {
                Hide-StrongboxValue -Mask $mask -State $state -Text $T.Substring($at, [Math]::Min(4096, $T.Length - $at))
            }
            $shown = (@($shown) -join '') + (Hide-StrongboxValue -Mask $mask -State $state -Text '' -Final)
            [pscustomobject]@{ Shown = $shown; Seconds = $watch.Elapsed.TotalSeconds }
        }
        $result.Seconds | Should -BeLessThan 20
        # The end of the dashes is where a key's first line could start.
        $expected = $Dashes ? $text.Substring(5) + '[strongbox:KEY]' : $text
        $result.Shown -ceq $expected | Should -BeTrue
    }

    It 'holds back less than a value''s length of an endless repeat' {
        $held = InModuleScope Strongbox {
            $mask = New-StrongboxMask @([pscustomobject]@{ Name = 'A'; Value = 'aaaa' })
            $state = New-StrongboxMaskState
            foreach ($i in 1..50) { $null = Hide-StrongboxValue -Mask $mask -State $state -Text ('a' * 100) }
            $state.Held.Length
        }
        $held | Should -BeLessThan 4
    }
}

Describe 'Running a program' {
    BeforeEach {
        New-TestStore
        Push-Location -LiteralPath $repo
        Save 'first' 'made-up-1'
        Save 'second' 'made-up-2'
        Save 'declared-only' 'made-up-3'
        $script:declared = @(@{ name = 'first'; env = 'FIRST' }, @{ name = 'second'; env = 'SECOND' }, @{ name = 'declared-only' })
        Set-ProjectFile $declared -Pod 'FIRST' -Api 'SECOND'
    }
    AfterEach { Pop-Location }

    It 'masks both streams of <Program> and passes on exit code <Code>' -ForEach @(
        foreach ($program in 'stub', 'batch', 'script') { foreach ($code in 0, 1, 37) { @{ Program = $program; Code = $code } } }
    ) {
        $result = Invoke-Run "-Command $Program, print, FIRST, $Code"
        $result.Out | Should -BeExactly "before [strongbox:first] after`n"
        $result.Err | Should -BeExactly "before [strongbox:first] after`n"
        $result.ExitCode | Should -Be $Code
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

    It 'masks a value written in code page <Page>' -ForEach @(@{ Page = 1200 }, @{ Page = 1252 }, @{ Page = 437 }) {
        Save 'first' "caf$([char]0xE9)-made-up"
        $result = Invoke-Run "-Command stub, encoded, FIRST, $Page"
        [Text.Encoding]::GetEncoding($Page).GetString($result.Bytes) | Should -BeExactly '<[strongbox:first]>'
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
        $values = New-ValueSet
        foreach ($name in $values.Keys) { Save $name $values[$name] }
        Set-ProjectFile @($values.Keys | ForEach-Object { @{ name = $_; env = $_ } })
        $path = Join-Path $TestDrive 'large.txt'
        $plain = New-OrdinaryText 512KB
        [IO.File]::WriteAllText($path, "$plain$($values.KEY)`n$plain$($values.V3)`n")
        $result = Invoke-Run "-Command stub, file, '$path'"
        $result.Out -ceq "$plain[strongbox:KEY]`n$plain[strongbox:V3]`n" | Should -BeTrue
    }

    It 'shows output while the program still runs' {
        $signal = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))"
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

    It 'passes stdin through byte for byte' {
        $bytes = [byte[]]((0..255) * 300)
        $result = Invoke-Run '-Command stub, stdin' $bytes
        [Convert]::ToBase64String($result.Bytes) | Should -BeExactly ([Convert]::ToBase64String($bytes))
    }

    It 'passes arguments to <Program> intact' -ForEach @(@{ Program = 'stub' }, @{ Program = 'batch' }, @{ Program = 'script' }) {
        $arguments = 'two words', 'say "hi there"', '"', 'a" & echo b', '%PATH%', '100%', 'a^b|c<d>e!f&g', 'back\slash\', 'quote\"d', "it's", '', '*.ps1', '--name=a b', "tab`tbed"
        $list = @($arguments | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ', '
        $result = Invoke-Run "-Command $Program, args, $list"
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

    It 'starts a program by its path from the current folder, and never by its bare name' {
        $env:PATH = $gitFolder
        [IO.File]::Copy((Join-Path $tools 'stub.exe'), (Join-Path $repo 'local.exe'))
        (Invoke-Run '-Command .\local, args, x').Out | Should -BeExactly "<x>`n"
        (Invoke-Run '-Command ./local.exe, args, x').Out | Should -BeExactly "<x>`n"
        (Get-ThrownError { Invoke-StrongboxRun -Command local, args, x }).FullyQualifiedErrorId | Should -Match '^StrongboxCommandRefused(,|$)'
    }

    It 'starts a .cmd in a folder with percent signs and an ampersand' {
        $folder = (New-Item -ItemType Directory -Path (Join-Path $repo '50%PATH% & more')).FullName
        foreach ($file in 'stub.exe', 'batch.cmd') { [IO.File]::Copy((Join-Path $tools $file), (Join-Path $folder $file)) }
        (Invoke-Run "-Command '.\50%PATH% & more\batch', args, x").Out | Should -BeExactly "<x>`n"
    }

    It 'gives the child <Case>, and the caller none' -ForEach @(
        @{ Case = 'every secret of the project file'; Target = ''; First = $true; Second = $true }
        @{ Case = 'only the secrets of a run target'; Target = '-Target pod'; First = $true; Second = $false }
        @{ Case = 'only the secrets of another kind of target'; Target = '-Target api'; First = $false; Second = $true }
    ) {
        $seen = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).txt"
        $result = Invoke-Session @"
`$before = [Environment]::GetEnvironmentVariables()
`$code = Invoke-StrongboxRun $Target -Command stub, env, '$seen'
`$after = [Environment]::GetEnvironmentVariables()
"same=`$(-not (Compare-Object @(`$before.Keys | Sort-Object) @(`$after.Keys | Sort-Object)))"
"held=`$(@(`$after.Values) -match 'made-up-\d')"
exit `$code
"@
        $result.Out | Should -Match 'same=True\s+held=\s*$'
        $child = Get-Content -LiteralPath $seen
        ($child -ccontains 'FIRST=made-up-1') | Should -Be $First
        ($child -ccontains 'SECOND=made-up-2') | Should -Be $Second
        $child -match 'made-up-3' | Should -BeNullOrEmpty
        Get-States | Should -BeExactly ($Target -eq '-Target pod' ? 'first=current' : '')
    }

    It 'lists a run target as <State> after exit code <Code>' -ForEach @(@{ Code = 0; State = 'current' }, @{ Code = 1; State = 'may hold' }) {
        (Invoke-Run "-Target POD -Command stub, print, FIRST, $Code").ExitCode | Should -Be $Code
        Get-States | Should -BeExactly "first=$State"
        (Get-StrongboxSentList).Target | Should -BeExactly 'pod'
        (Get-StrongboxSentList).Place | Should -BeExactly ''
    }

    It 'records may hold before the program starts, and holds the target until it ends' {
        $signal = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))"
        $process = Start-Session "exit (Invoke-StrongboxRun -Target pod -Command stub, wait, '$signal')"
        try {
            $process.StandardOutput.ReadLineAsync().Wait(60000) | Should -BeTrue
            Get-States | Should -BeExactly 'first=may hold'
            $failure = Get-ThrownError { Invoke-StrongboxRun -Target pod -Command stub, print, FIRST, 0 }
            $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendRunning(,|$)'
            [IO.File]::WriteAllText($signal, '')
            $process.WaitForExit(60000) | Should -BeTrue
        } finally { Stop-Session $process }
        Get-States | Should -BeExactly 'first=current'
    }

    It 'ends the program when the call is stopped' {
        $process = Start-Session @"
`$shell = [powershell]::Create()
`$null = `$shell.AddScript("Set-Location '$repo'; Import-Module '$module'; Invoke-StrongboxRun -Command stub, wait, '$TestDrive\never'")
`$null = `$shell.BeginInvoke()
while (-not (`$child = Get-Process stub -ErrorAction Ignore | Where-Object { `$_.Parent.Id -eq `$PID })) { Start-Sleep -Milliseconds 50 }
`$shell.Stop()
[Console]::Error.WriteLine("ended=`$(`$child.WaitForExit(20000))")
"@
        try {
            $said = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit(60000) | Should -BeTrue
            $said.Result | Should -Match 'ended=True'
        } finally { Stop-Session $process }
    }

    It 'leaves the record as it was when Windows refuses to start the program' {
        $failure = Get-ThrownError { Invoke-StrongboxRun -Target pod -Command broken }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxRunFailed(,|$)'
        Assert-NeverBegan
        $null = Invoke-Run '-Target pod -Command stub, print, FIRST, 0'
        Save 'first' 'made-up-5'
        $null = Get-ThrownError { Invoke-StrongboxRun -Target pod -Command broken }
        Get-States | Should -BeExactly 'first=out of date'
    }

    It 'starts nothing when a required secret is absent, and names each one' {
        Set-ProjectFile ($declared + @(@{ name = 'absent-1'; env = 'ONE' }, @{ name = 'absent-2'; env = 'TWO' })) -Pod 'FIRST', 'ONE', 'TWO'
        foreach ($target in @{}, @{ Target = 'pod' }) {
            $failure = Get-ThrownError { Invoke-StrongboxRun @target -Command stub, print, FIRST, 0 }
            $failure.FullyQualifiedErrorId | Should -Match '^GetSecretNotFound(,|$)'
            foreach ($name in 'absent-1', 'absent-2') { $failure.Exception.Message | Should -Match $name }
        }
        Assert-NeverBegan
    }

    It 'leaves out an optional secret that is absent, and says so on stderr' {
        Set-ProjectFile ($declared + @(@{ name = 'absent'; env = 'MAYBE'; optional = $true }))
        $result = Invoke-Run '-Command stub, args, x'
        $result.Out | Should -BeExactly "<x>`n"
        $result.Err | Should -Match 'optional.*MAYBE'
    }

    It 'names a value too short to mask on stderr, without showing it' {
        Save 'second' 'zq7'
        $result = Invoke-Run '-Command stub, args, x'
        $result.Out | Should -BeExactly "<x>`n"
        $result.Err | Should -Match 'not masked.*second'
        $result.Err | Should -Not -Match 'zq7'
    }

    It 'gives two variables of one secret the same value, read once' {
        Set-ProjectFile @(@{ name = 'first'; env = 'ONE' }, @{ name = 'FIRST'; env = 'TWO' }) -Pod 'ONE', 'TWO'
        $result = Invoke-Run '-Target pod -Command stub, print, TWO, 0'
        $result.Out | Should -BeExactly "before [strongbox:first] after`n"
        Get-ReadCount | Should -Be 1
        Get-States | Should -BeExactly 'first=current'
    }

    It 'gives the project''s secret where a global one has the same name' {
        Save 'first::owner/repo' 'made-up-4'
        (Invoke-Run '-Command stub, print, FIRST, 0').Out | Should -BeExactly "before [strongbox:first::owner/repo] after`n"
    }

    It 'refuses <Case>, reads nothing and starts nothing' -ForEach @(
        @{ Case = 'no command'; Run = @{}; Says = 'name a program' }
        @{ Case = 'an empty command'; Run = @{ Command = @('') }; Says = 'name a program' }
        @{ Case = 'a program that does not exist'; Run = @{ Command = 'nowhere', 'x' }; Says = "'nowhere'" }
        @{ Case = 'a file that is no program'; Run = @{ Command = @('notes.txt') }; Says = "'notes.txt'" }
        @{ Case = 'a line break in an argument to a .cmd'; Run = @{ Command = 'batch', "a`nb" }; Says = 'line break' }
        @{ Case = 'a zero byte in an argument'; Run = @{ Command = 'stub', "a`0b" }; Says = 'zero byte' }
        @{ Case = 'arguments too long for a .cmd'; Run = @{ Command = 'batch', ('a' * 9000) }; Says = 'too long' }
        @{ Case = 'arguments too long for Windows'; Run = @{ Command = 'stub', ('a' * 33000) }; Says = 'too long' }
        @{ Case = 'a target the file does not have'; Run = @{ Command = @('stub'); Target = 'other' }; Says = "no target 'other'" }
    ) {
        $call = @{ Target = 'pod' } + ($Run.Target ? @{} : $Run)
        if ($Run.Target) { $call = $Run }
        $failure = Get-ThrownError { Invoke-StrongboxRun @call }
        $failure.FullyQualifiedErrorId | Should -Match '^Strongbox(Command|Target)Refused(,|$)'
        $failure.Exception.Message | Should -Match $Says
        $failure.Exception.Message | Should -Not -Match 'not found|missing|unreadable'
        Get-ReadCount | Should -Be 0
        Assert-NeverBegan
    }

    It 'refuses a value that <Case>, without showing it' -ForEach @(
        @{ Case = 'holds a zero byte'; Value = "made-up-1`0made-up-2" }
        @{ Case = 'is longer than a variable can be'; Value = 'made-up-1' * 4000 }
    ) {
        Save 'first' $Value
        $Error.Clear()
        $failure = Get-ThrownError { Invoke-StrongboxRun -Target pod -Command stub, args }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxValueRefused(,|$)'
        $failure.Exception.Message | Should -Match "'first'"
        ($Error | Out-String) + ($Error | Format-List * -Force | Out-String) | Should -Not -Match 'made-up-\d'
        Assert-NeverBegan
    }

    It 'refuses a folder without a project file' {
        [IO.File]::Delete((Join-Path $repo 'strongbox.json'))
        Get-ThrownError { Invoke-StrongboxRun -Command stub, args } | Should -Match 'no strongbox.json'
        Assert-NeverBegan
    }

    It 'refuses a folder that a link takes into another repo' {
        $other = New-Folder
        git init --quiet $other
        git -C $other remote add origin 'https://example.invalid/owner/other.git'
        $inside = (New-Item -ItemType Directory -Path (Join-Path $other 'inside')).FullName
        $link = Join-Path $repo 'link'
        $null = New-Item -ItemType Junction -Path $link -Target $inside
        Push-Location -LiteralPath $link
        try { $failure = Get-ThrownError { Invoke-StrongboxRun -Command stub, args } } finally { Pop-Location; [IO.Directory]::Delete($link) }
        $failure.Exception.Message | Should -Match 'a link into another repo'
        Assert-NeverBegan
    }

    It 'returns the exit code when only the closing record fails, and says so' {
        $result = Invoke-Session @'
& (Get-Module Strongbox) {
    $script:save = ${function:Save-StrongboxSent}
    function script:Save-StrongboxSent { if ($args -contains 'sent') { throw 'made-up fault' }; & $script:save @args }
}
exit (Invoke-StrongboxRun -Target pod -Command stub, args, x)
'@
        $result.ExitCode | Should -Be 0
        $result.Out | Should -BeExactly "<x>`n"
        $result.Err | Should -Match 'may hold.*made-up fault'
        Get-States | Should -BeExactly 'first=may hold'
    }
}

Describe 'Masking text from stdin' {
    BeforeEach {
        New-TestStore
        Save 'same' 'global-value'
        Save 'same::owner/repo' 'project-value'
        $script:text = [Text.Encoding]::UTF8.GetBytes("global-value project-value $([char]0xE9)`r`n")
    }

    It 'masks only the record named, <Where> the repo' -ForEach @(@{ Where = 'inside' }, @{ Where = 'outside' }) {
        Push-Location -LiteralPath ($Where -eq 'inside' ? $repo : $TestDrive)
        try {
            (Invoke-Session 'Protect-StrongboxText -StoredName same' $text).Out | Should -BeExactly "[strongbox:same] project-value $([char]0xE9)`r`n"
            (Invoke-Session "Protect-StrongboxText -StoredName 'same::owner/repo'" $text).Out | Should -BeExactly "global-value [strongbox:same::owner/repo] $([char]0xE9)`r`n"
            (Invoke-Session "Protect-StrongboxText -StoredName same, 'same::owner/repo'" $text).Out | Should -BeExactly "[strongbox:same] [strongbox:same::owner/repo] $([char]0xE9)`r`n"
        } finally { Pop-Location }
        Get-ReadCount | Should -Be 0
    }

    It 'gives an error and no text for a name without a record' {
        Save 'only::owner/repo' 'made-up-1'
        Push-Location -LiteralPath $repo
        try { $result = Invoke-Session 'Protect-StrongboxText -StoredName same, only, absent' $text } finally { Pop-Location }
        $result.ExitCode | Should -Not -Be 0
        $result.Out | Should -BeExactly ''
        $result.Err | Should -Match "'only', 'absent'"
        $result.Err | Should -Not -Match 'global-value|project-value|made-up-1'
    }

    It 'refuses to run without a name' {
        (Get-ThrownError { Protect-StrongboxText }).FullyQualifiedErrorId | Should -Match '^StrongboxNameRefused(,|$)'
    }

    It 'names a value too short to mask on stderr' {
        Save 'same' 'zq7'
        $result = Invoke-Session 'Protect-StrongboxText -StoredName same' $text
        $result.Out | Should -BeExactly ([Text.Encoding]::UTF8.GetString($text))
        $result.Err | Should -Match 'not masked.*same'
    }
}
