#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    # Only this file, without the module, because masking needs nothing else of it.
    $maskFile = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'Mask.ps1')).Path
    . $maskFile

    # The texts below show how values repeat, overlap and break off. Each run swaps their letters and digits
    # for others, one for one, so the values are new and that shape stays.
    $swap = [Collections.Generic.Dictionary[char, char]]::new()
    foreach ($group in 'abcdefghijklmnopqrstuvwxyz', '0123456789') {
        $from = $group.ToCharArray()
        $to = $from | Get-Random -Shuffle
        for ($i = 0; $i -lt $from.Length; $i++) { $swap[$from[$i]] = $to[$i] }
    }
    function ConvertTo-Fresh([string] $Text) {
        # Masks, and a value that is part of one, stay as they are.
        $parts = $Text -csplit '(\[strongbox:\w+\]|strongbox)'
        $fresh = for ($i = 0; $i -lt $parts.Count; $i++) {
            if ($i % 2) { $parts[$i]; continue }
            -join @($parts[$i].ToCharArray() | ForEach-Object { $swap.ContainsKey($_) ? $swap[$_] : $_ })
        }
        -join $fresh
    }
    function New-Letters([int] $Length) { -join @(foreach ($i in 1..$Length) { [char](Get-Random -Minimum 97 -Maximum 123) }) }

    function New-Mask([Collections.IDictionary] $Secrets) {
        New-StrongboxMask @($Secrets.Keys | ForEach-Object { [pscustomobject]@{ Name = $_; Value = $Secrets[$_] } })
    }
    # Feeds the chunks one by one, and returns what is shown as text in the given encoding.
    function Hide([Collections.IDictionary] $Secrets, [byte[][]] $Chunks, [Text.Encoding] $Encoding = [Text.Encoding]::UTF8) {
        $mask = New-Mask $Secrets
        $state = New-StrongboxMaskState
        $text = foreach ($chunk in $Chunks) { Hide-StrongboxValue -Mask $mask -State $state -Text ([Text.Encoding]::Latin1.GetString($chunk)) }
        $shown = (@($text) -join '') + (Hide-StrongboxValue -Mask $mask -State $state -Text '' -Final)
        $Encoding.GetString([Text.Encoding]::Latin1.GetBytes($shown))
    }
    function Split-Bytes([byte[]] $Bytes) { foreach ($byte in $Bytes) { , [byte[]]@($byte) } }
    # The text whole, one byte at a time, and cut in two at every place must show the same.
    function Assert-Hidden([Collections.IDictionary] $Secrets, [string] $Text, [string] $Expected) {
        $fresh = [ordered]@{}
        foreach ($name in $Secrets.Keys) { $fresh[$name] = ConvertTo-Fresh $Secrets[$name] }
        $Expected = ConvertTo-Fresh $Expected
        $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Fresh $Text))
        Hide $fresh @(, $bytes) | Should -BeExactly $Expected
        Hide $fresh (Split-Bytes $bytes) | Should -BeExactly $Expected
        for ($at = 1; $at -lt $bytes.Length; $at++) {
            Hide $fresh @([byte[]]$bytes[0..($at - 1)], [byte[]]$bytes[$at..($bytes.Length - 1)]) | Should -BeExactly $Expected
        }
    }
}

Describe 'Masking' {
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

    It 'leaves bytes around a value that are no valid text as they are' {
        $value = New-Letters 12
        $around = [byte[]](0xFF, 0x00, 0xC3, 0x28, 0x80)
        $bytes = [byte[]]($around + [Text.Encoding]::UTF8.GetBytes($value) + $around)
        $latin = [Text.Encoding]::Latin1
        $expected = $latin.GetString([byte[]]($around + [Text.Encoding]::UTF8.GetBytes('[strongbox:A]') + $around))
        Hide @{ A = $value } @(, $bytes) $latin | Should -BeExactly $expected
        Hide @{ A = $value } (Split-Bytes $bytes) $latin | Should -BeExactly $expected
    }

    It 'hides a value written in UTF-16' {
        $encoding = [Text.Encoding]::Unicode
        $value = "$(New-Letters 3)$([char]0xE9)-$(New-Letters 6)"
        $bytes = $encoding.GetBytes("x $value y")
        Hide @{ A = $value } @(, $bytes) $encoding | Should -BeExactly 'x [strongbox:A] y'
        Hide @{ A = $value } (Split-Bytes $bytes) $encoding | Should -BeExactly 'x [strongbox:A] y'
    }

    It 'looks for UTF-8 and UTF-16 only where there are no code pages' {
        if ($IsWindows) {
            Set-ItResult -Skipped -Because 'Windows has code pages'
        }
        @(Get-StrongboxOutputEncoding).CodePage | Should -Be @(65001, 1200)
    }

    It 'names the values too short to hide and hides the others' {
        $value = New-Letters 4
        (New-Mask ([ordered]@{ A = $value.Substring(1); B = " $($value.Substring(2)) `n"; C = $value })).Short | Should -BeExactly @('A', 'B')
        Assert-Hidden ([ordered]@{ A = 'abc'; C = 'abcd' }) 'abc abcd' 'abc [strongbox:C]'
    }

    It 'names a value of several lines when no line is long enough to hide alone' {
        $value = New-Letters 9
        $lines = "$($value.Substring(0, 3))`n$($value.Substring(3, 3))`r`n $($value.Substring(6)) "
        (New-Mask ([ordered]@{ A = $lines; B = "$($value.Substring(0, 2))`n$value" })).Short | Should -BeExactly @('A')
        Assert-Hidden @{ A = "abc`ndef" } "abc`ndef abc" '[strongbox:A] abc'
    }

    It 'writes <Case> to stderr and nothing to stdout' -ForEach @(
        @{ Case = 'the names of values too short to hide'; Lengths = 3, 8, 2; Expected = 'Strongbox: these are not masked, because the value or each of its lines is under four characters: V0, V2.' }
        @{ Case = 'nothing when every value is hidden'; Lengths = 4, 8; Expected = '' }
    ) {
        $code = '. $env:MASK_FILE; $i = 0; $secrets = foreach ($value in $env:MASK_VALUES.Split(",")) { [pscustomobject]@{ Name = "V$(($i++))"; Value = $value } }; Write-StrongboxShortWarning (New-StrongboxMask @($secrets)).Short'
        $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', $code) { $start.ArgumentList.Add($argument) }
        $start.Environment['MASK_FILE'] = $maskFile
        $start.Environment['MASK_VALUES'] = @($Lengths | ForEach-Object { New-Letters $_ }) -join ','
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        $errors = $process.StandardError.ReadToEndAsync()
        $output = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        $exitCode = $process.ExitCode
        $process.Dispose()
        $errors.GetAwaiter().GetResult().Trim() | Should -BeExactly $Expected
        $output | Should -BeExactly ''
        $exitCode | Should -Be 0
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
        $seed = Get-Random
        $random = [Random]::new($seed)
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

            $number = 0
            $mask = New-StrongboxMask @($values | ForEach-Object { [pscustomobject]@{ Name = "N$(($number++))"; Value = $_ } })
            $expected = [PlainMask]::Hide($text, [string[]]@($mask.Pieces.Text), [string[]]@($mask.Pieces.Mask), [int[]]@($mask.Pieces.Start))
            $state = New-StrongboxMaskState
            $split = for ($i = 1; $i -lt $cuts.Count; $i++) { Hide-StrongboxValue -Mask $mask -State $state -Text $text.Substring($cuts[$i - 1], $cuts[$i] - $cuts[$i - 1]) }
            $split = (@($split) -join '') + (Hide-StrongboxValue -Mask $mask -State $state -Text '' -Final)
            $whole = Hide-StrongboxValue -Mask $mask -State (New-StrongboxMaskState) -Text $text -Final
            if ($split -cne $expected -or $whole -cne $expected) { $round }
        }
        $differing | Should -BeNullOrEmpty -Because "no round may differ, and the seed was $seed"
    }

    It 'keeps up with <Case> while it looks for a key of many lines' -ForEach @(
        @{ Case = '1 MB of ordinary output'; Dashes = $false; Length = 1MB }
        @{ Case = '100 KB of dashes'; Dashes = $true; Length = 100KB }
    ) {
        # A made-up key of 52 lines and nine one-line values.
        $characters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
        $body = foreach ($line in 1..50) { -join @(foreach ($i in 1..64) { $characters[(Get-Random -Maximum 64)] }) }
        $values = [ordered]@{ KEY = (@('-----BEGIN MADE-UP KEY-----') + $body + '-----END MADE-UP KEY-----') -join "`n" }
        foreach ($i in 1..9) { $values["V$i"] = "$(New-Letters 14)-$i-$(New-Letters $i)" }
        # Ordinary output with ruled lines, as test runners print.
        $block = (@(foreach ($i in 1..12) { "[+] step $i of the build ended in $($i * 37) ms - no errors" }) + ('-' * 70) -join "`n") + "`n"
        $text = $Dashes ? '-' * $Length : ($block * [Math]::Ceiling($Length / $block.Length)).Substring(0, $Length)

        $mask = New-Mask $values
        $state = New-StrongboxMaskState
        $watch = [Diagnostics.Stopwatch]::StartNew()
        # 4 KB is what a pipe hands over at a time. About a second is enough; the limit leaves room for a busy machine.
        $shown = for ($at = 0; $at -lt $text.Length -and $watch.Elapsed.TotalSeconds -lt 20; $at += 4096) {
            Hide-StrongboxValue -Mask $mask -State $state -Text $text.Substring($at, [Math]::Min(4096, $text.Length - $at))
        }
        $shown = (@($shown) -join '') + (Hide-StrongboxValue -Mask $mask -State $state -Text '' -Final)
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
        # The end of the dashes is where a key's first line could start.
        $expected = $Dashes ? $text.Substring(5) + '[strongbox:KEY]' : $text
        $shown -ceq $expected | Should -BeTrue
    }

    It 'holds back less than a value''s length of an endless repeat' {
        $letter = New-Letters 1
        $mask = New-Mask @{ A = $letter * 4 }
        $state = New-StrongboxMaskState
        foreach ($i in 1..50) { $null = Hide-StrongboxValue -Mask $mask -State $state -Text ($letter * 100) }
        $state.Held.Length | Should -BeLessThan 4
    }
}

Describe 'Masking in the code pages of Windows' {
    BeforeEach {
        if (-not $IsWindows) {
            Set-ItResult -Skipped -Because 'only Windows has code pages'
        }
    }

    It 'hides a value written in code page <Page>' -ForEach @(@{ Page = 1252 }, @{ Page = 437 }) {
        $encoding = [Text.Encoding]::GetEncoding($Page)
        $value = "$(New-Letters 3)$([char]0xE9)-$(New-Letters 6)"
        $bytes = $encoding.GetBytes("x $value y")
        Hide @{ A = $value } @(, $bytes) $encoding | Should -BeExactly 'x [strongbox:A] y'
        Hide @{ A = $value } (Split-Bytes $bytes) $encoding | Should -BeExactly 'x [strongbox:A] y'
    }

    It 'hides a value whose characters the code page lacks' {
        $marks = [Text.Encoding]::GetEncoding(437, [Text.EncoderFallback]::ReplacementFallback, [Text.DecoderFallback]::ReplacementFallback)
        $value = "$(New-Letters 4)$([char]0x4E2D)$([char]0x2014)$(New-Letters 4)"
        foreach ($encoding in $marks, [Text.Encoding]::GetEncoding(437)) {
            Hide @{ A = $value } @(, $encoding.GetBytes("x $value y")) $encoding | Should -BeExactly 'x [strongbox:A] y'
        }
    }
}
