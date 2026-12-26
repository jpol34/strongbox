#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'PATH', 'CLAUDECODE') { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:cli = Join-Path $root 'bin' 'strongbox.ps1'
    Import-Module (Join-Path $root 'Strongbox' 'Strongbox.psd1') -Force

    # Prints a variable and its own arguments, and ends with the code it is told.
    $source = Join-Path $TestDrive 'stub.cs'
    Set-Content -LiteralPath $source -Value @'
using System;
static class Stub {
    static int Main(string[] args) {
        Console.WriteLine("KEY=" + Environment.GetEnvironmentVariable("KEY"));
        for (int i = 1; i < args.Length; i++) { Console.WriteLine("<" + args[i] + ">"); }
        Console.Error.WriteLine("child ran");
        return int.Parse(args[0]);
    }
}
'@
    $script:tools = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'the tools')).FullName
    $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $tools 'stub.exe')" $source
    if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
    $git = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $script:bash = 'bin\bash.exe', '..\bin\bash.exe', '..\..\bin\bash.exe' | ForEach-Object { [IO.Path]::GetFullPath($_, $git) } | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
    if (-not $bash) { throw 'Git Bash was not found.' }
    $script:testPath = "$tools;$(Join-Path $root 'bin');$PSHOME;$git;$([Environment]::SystemDirectory)"

    # Global, because a mock may run in the scope of the module or of the script under test.
    $global:StrongboxCliTest = @{}

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function Use-NewHome {
        $env:STRONGBOX_HOME = New-Folder
        $env:CLAUDECODE = $null
        $env:PATH = $testPath
        InModuleScope Strongbox { Initialize-StrongboxStore }
        $script:folder = New-Folder
        Push-Location -LiteralPath $folder
    }
    function Save([string] $Name, [string] $Value, [string] $Purpose) {
        InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value; P = $Purpose } { Save-StrongboxRecord -Name $N -Value $V -Purpose $P }
    }
    function Get-Record([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecord -Name $N } }
    function Get-Stored([string] $Name) {
        InModuleScope Strongbox -Parameters @{ N = $Name } { Read-StrongboxValue -Record (Get-StrongboxRecord -Name $N) -Use mask }
    }
    function Get-Count { @(InModuleScope Strongbox { Get-StrongboxRecord }).Count }
    function Get-Reads {
        $log = Join-Path $env:STRONGBOX_HOME 'reads.log'
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log | ConvertFrom-Json }
    }
    function Set-Overdue {
        $since = [datetime]::UtcNow.AddDays(-9).ToString('o', [cultureinfo]::InvariantCulture)
        @{ backupHost = 'example-host'; backupFolder = 'made-up-folder'; since = $since } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $env:STRONGBOX_HOME 'config.json')
    }
    function Use-Repo {
        git init --quiet .
        git remote add origin 'https://example.invalid/owner/repo.git'
        @{ secrets = @(@{ name = 'made.key'; env = 'KEY' }); targets = @{ pod = @{ kind = 'run'; secrets = @('KEY') } } } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $folder 'strongbox.json')
    }

    # In a process of its own, without a terminal.
    function Start-Program([string] $File, [string[]] $Arguments, [byte[]] $InputBytes = @()) {
        $start = [Diagnostics.ProcessStartInfo]::new($File)
        foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
        $start.WorkingDirectory = (Get-Location).ProviderPath
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
        $process = [Diagnostics.Process]::Start($start)
        try {
            $out = $process.StandardOutput.ReadToEndAsync()
            $errors = $process.StandardError.ReadToEndAsync()
            try {
                $process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length)
                $process.StandardInput.Close()
            } catch [IO.IOException] { }
            if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($out, $errors), 90000)) { throw 'The program did not end within 90 seconds.' }
            $process.WaitForExit()
            [pscustomobject]@{ Out = $out.Result.Replace("`r`n", "`n"); Err = $errors.Result.Replace("`r`n", "`n"); Code = $process.ExitCode }
        } finally {
            if (-not $process.HasExited) { $process.Kill($true) }
            $process.Dispose()
        }
    }
    function Invoke-Cli([string[]] $Words, [byte[]] $InputBytes = @()) {
        Start-Program (Join-Path $PSHOME 'pwsh.exe') (@('-NoProfile', '-File', $cli) + $Words) $InputBytes
    }
    function Invoke-Typed([string] $Line, [string] $Shell, [string] $Before) {
        # The line as it would be typed at the prompt of that shell. $Before is what stands before 'strongbox' in PowerShell.
        switch ($Shell) {
            'pwsh -File' { Start-Program (Join-Path $PSHOME 'pwsh.exe') (@('-NoProfile', '-File', $cli) + $Line.Split(' ')) }
            'profile function' {
                $path = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).ps1"
                Set-Content -LiteralPath $path -Value "function strongbox { if (`$MyInvocation.ExpectingInput) { `$input | & '$cli' @args } else { & '$cli' @args } }`n$($Before)strongbox $Line`nexit `$LASTEXITCODE" -Encoding utf8BOM
                Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-File', $path
            }
            '&' {
                $path = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).ps1"
                Set-Content -LiteralPath $path -Value "$($Before)& '$cli' $Line`nexit `$LASTEXITCODE" -Encoding utf8BOM
                Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-File', $path
            }
            'pwsh -Command' { Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-Command', "$($Before)& '$cli' $Line" }
            'Bash' { Start-Program $bash '-c', "strongbox $Line" }
            'cmd' { Start-Program (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') (@('/d', '/c', 'strongbox') + $Line.Split(' ')) }
        }
    }
    # In this process, where the module can be mocked.
    function Invoke-Here {
        $writer = [IO.StringWriter]::new()
        $before = [Console]::Error
        [Console]::SetError($writer)
        $thrown = $null
        $out = @()
        try { $out = @(& $cli @args) } catch { $thrown = $_ } finally { [Console]::SetError($before) }
        [pscustomobject]@{ Out = $out -join "`n"; Err = "$writer".Replace("`r`n", "`n"); Thrown = $thrown }
    }
    function Set-Person([bool] $Present) {
        if ($Present) { Mock -ModuleName Strongbox Test-StrongboxInteractive { $true } } else { Mock -ModuleName Strongbox Test-StrongboxInteractive { $false } }
    }
    function Use-MadeUpClipboard([string] $Text) {
        $global:StrongboxCliTest.Clipboard = $Text
        Mock -ModuleName Strongbox Get-StrongboxClipboard { $global:StrongboxCliTest.Clipboard }
        Mock -ModuleName Strongbox Set-StrongboxClipboard { $global:StrongboxCliTest.Clipboard = $Value }
        Mock -ModuleName Strongbox Copy-StrongboxValue { $global:StrongboxCliTest.Clipboard = $Value }
    }
}

AfterAll {
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
    Remove-Module Strongbox -Force
    Remove-Variable -Name StrongboxCliTest -Scope Global
}

Describe 'The command line' {
    BeforeEach { Use-NewHome }
    AfterEach { Pop-Location }

    Context 'run' {
        It 'runs a program from <Shell> with "<Line>"' -ForEach @(
            foreach ($shell in 'pwsh -File', 'profile function', 'Bash', 'cmd') {
                @{ Shell = $shell; Line = 'run stub 7 -a:b -v --json x=1' }
                @{ Shell = $shell; Line = 'run -- stub 7 -a:b -v --json x=1' }
                @{ Shell = $shell; Line = 'run --target pod -- stub 7 -a:b -v --json x=1' }
                @{ Shell = $shell; Line = 'run --target=pod stub 7 -a:b -v --json x=1' }
            }
        ) {
            Use-Repo
            Save 'made.key' 'made-up-value-1'
            $result = Invoke-Typed $Line $Shell
            $result.Out | Should -BeExactly "KEY=[strongbox:made.key]`n<-a:b>`n<-v>`n<--json>`n<x=1>`n"
            $result.Err | Should -BeExactly "child ran`n"
            $result.Code | Should -Be 7
        }

        It 'leaves the words of the program alone, a second -- and --target included' {
            Mock Invoke-StrongboxRun { $global:StrongboxCliTest.Given = $Command; $global:StrongboxCliTest.Target = $Target; 0 }
            $null = Invoke-Here run '--' prog '--' '--target' x 007 a, b ''
            $StrongboxCliTest.Given | Should -Be 'prog', '--', '--target', 'x', '007', 'a,b', ''
            $StrongboxCliTest.Target | Should -BeNullOrEmpty
        }

        It 'starts nothing for "<Words>"' -ForEach @(
            @{ Words = @('run') }, @{ Words = @('run', '--target') }, @{ Words = @('run', '--target', 'pod') }, @{ Words = @('run', '--target', 'pod', '--') }
        ) {
            Mock Invoke-StrongboxRun { }
            (Invoke-Here @Words).Thrown | Should -Match 'strongbox run \[--target X\]'
            Should -Invoke Invoke-StrongboxRun -Times 0
        }

        It 'prints the backup line before the program starts' {
            Use-Repo
            Save 'made.key' 'made-up-value-1'
            Set-Overdue
            $result = Invoke-Cli 'run', 'stub', '0'
            $result.Err | Should -Match '\AStrongbox: [^\n]*backup[^\n]*\nchild ran\n\z'
            $result.Out | Should -BeExactly "KEY=[strongbox:made.key]`n"
        }
    }

    Context 'get and reveal' {
        It 'refuses get without a terminal and points to run' {
            Save 'made.key' 'made-up-value-1'
            $result = Invoke-Cli 'get', 'made.key'
            $result.Code | Should -Be 1
            $result.Out | Should -BeExactly ''
            $result.Err | Should -Match 'strongbox run'
            $result.Err | Should -Not -Match 'made-up-value'
            Get-Reads | Should -BeNullOrEmpty
        }

        It 'prints the value alone with <Words>, and logs it as print' -ForEach @(
            @{ Words = 'get', 'made.key', '--real' }, @{ Words = 'get', '--real', 'made.key' }, @{ Words = 'reveal', 'made.key', '--stdout', '--real' }
        ) {
            Save 'made.key' 'made-up-value-1'
            $result = Invoke-Cli $Words
            $result.Out | Should -BeExactly "made-up-value-1`n"
            $result.Err | Should -BeExactly ''
            $result.Code | Should -Be 0
            $reads = @(Get-Reads)
            $reads | Should -HaveCount 1
            $reads[0].use | Should -Be 'print'
            $reads[0].name | Should -Be 'made.key'
        }

        It 'prints <Words> as UTF-8, so that set takes it back unchanged' -ForEach @(@{ Words = 'get', 'made.key', '--real' }, @{ Words = 'reveal', 'made.key', '--stdout', '--real' }) {
            $text = "made-up $([char]0xE9)$([char]0x4E2D)`nline two"
            Save 'made.key' $text
            $result = Invoke-Cli $Words
            $result.Out | Should -BeExactly "$text`n"
            $null = Invoke-Cli 'set', 'other.key', '-' ([Text.Encoding]::UTF8.GetBytes($result.Out))
            Get-Stored 'other.key' | Should -BeExactly $text
        }

        It 'prints the self-test secret without --real, from Bash and cmd too' {
            Save 'tools.StrongboxSelfTest' 'made-up-self-test'
            foreach ($shell in 'pwsh -File', 'Bash', 'cmd') { (Invoke-Typed 'get tools.StrongboxSelfTest' $shell).Out | Should -BeExactly "made-up-self-test`n" }
        }

        It 'copies with reveal, and prints nothing' {
            Save 'made.key' 'made-up-value-1'
            Use-MadeUpClipboard ''
            Set-Person $true
            $result = Invoke-Here reveal made.key
            $result.Thrown | Should -BeNullOrEmpty
            $result.Out | Should -BeExactly ''
            $StrongboxCliTest.Clipboard | Should -BeExactly 'made-up-value-1'
        }

        It 'refuses reveal without a terminal unless --real is given' {
            Save 'made.key' 'made-up-value-1'
            Use-MadeUpClipboard ''
            Set-Person $false
            (Invoke-Here reveal made.key).Thrown.FullyQualifiedErrorId | Should -BeLike 'StrongboxShowRefused*'
            $StrongboxCliTest.Clipboard | Should -BeExactly ''
            (Invoke-Here reveal made.key --real).Thrown | Should -BeNullOrEmpty
            $StrongboxCliTest.Clipboard | Should -BeExactly 'made-up-value-1'
        }

        It 'gives a caller in the same session an error with the id of the module' {
            (Invoke-Here get no.such --real).Thrown.FullyQualifiedErrorId | Should -Match '^GetSecretNotFound(,|$)'
        }
    }

    Context 'an installed copy' {
        BeforeEach {
            # The clipboard of this copy is a file.
            $script:installed = New-Folder
            Copy-Item -Path (Join-Path $root 'Strongbox' '*') -Destination $installed -Recurse
            Copy-Item -LiteralPath (Join-Path $root 'bin') -Destination $installed -Recurse
            $script:clipboardFile = Join-Path $installed 'clipboard.txt'
            Add-Content -LiteralPath (Join-Path $installed 'Private' 'Clipboard.ps1') -Value @"

`$script:StrongboxClipboardSeconds = 1
function Set-StrongboxClipboard { param([string] `$Value, [switch] `$MarksRequired) [IO.File]::WriteAllText('$clipboardFile', `$Value) }
function Get-StrongboxClipboard { [IO.File]::ReadAllText('$clipboardFile') }
"@
            $script:cliHere = Join-Path $installed 'bin' 'strongbox.ps1'
        }

        It 'loads the module above its bin folder, and not one found by name' {
            $decoy = New-Folder
            $null = New-Item -ItemType Directory -Path (Join-Path $decoy 'Strongbox')
            Set-Content -LiteralPath (Join-Path $decoy 'Strongbox' 'Strongbox.psm1') -Value 'function Get-StrongboxSecretList { throw "decoy" }'
            $before = $env:PSModulePath
            $env:PSModulePath = "$decoy;$before"
            try {
                Save 'made.key' 'made-up-value-1'
                $result = Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-Command', "Import-Module Strongbox; & '$cliHere' list; (Get-Module Strongbox).Path"
                $result.Err | Should -BeExactly ''
                $result.Out | Should -Match 'made\.key'
                $result.Out | Should -Match ([regex]::Escape((Join-Path $installed 'Strongbox.psm1')))
            } finally { $env:PSModulePath = $before }
        }

        It 'stays until reveal has cleared the clipboard' {
            Save 'made.key' 'made-up-value-1'
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $result = Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-File', $cliHere, 'reveal', 'made.key', '--real'
            $clock.Elapsed.TotalSeconds | Should -BeGreaterThan 1
            $result.Code | Should -Be 0
            $result.Out | Should -BeExactly ''
            $result.Err | Should -Match 'waiting until then'
            [IO.File]::ReadAllText($clipboardFile) | Should -BeExactly ''
            @(Get-Reads).use | Should -Be 'clipboard'
        }

        It 'says so when there is no module beside it' {
            $alone = New-Folder
            Copy-Item -LiteralPath $cli -Destination $alone
            $result = Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-File', (Join-Path $alone 'strongbox.ps1'), 'list'
            $result.Code | Should -Be 1
            $result.Err | Should -Match 'module is not beside'
        }
    }

    Context 'set' {
        It 'stores what comes in on stdin, without its last line end' {
            $text = "made-up $([char]0xE9)$([char]0x4E2D)`nline two"
            $result = Invoke-Cli 'set', 'made.key', '-', '--purpose', 'a made-up purpose', '--owner=made-up owner' ([Text.Encoding]::UTF8.GetBytes("$text`r`n"))
            $result.Err | Should -BeExactly ''
            $result.Out | Should -BeExactly "Set 'made.key'.`n"
            Get-Stored 'made.key' | Should -BeExactly $text
            (Get-Record 'made.key').Purpose | Should -Be 'a made-up purpose'
            (Get-Record 'made.key').Owner | Should -Be 'made-up owner'
        }

        It 'refuses stdin that is <Case>, and stores nothing' -ForEach @(
            @{ Case = 'empty'; Bytes = [byte[]]@(); Says = 'it is empty' }, @{ Case = 'not UTF-8'; Bytes = [byte[]](0x61, 0xFF, 0x62); Says = 'not UTF-8' }
        ) {
            $result = Invoke-Cli 'set', 'made.key', '-' $Bytes
            $result.Code | Should -Be 1
            $result.Err | Should -Match $Says
            $result.Out | Should -BeExactly ''
            Get-Count | Should -Be 0
        }

        It 'stores a value given as an argument, and points to the safe ways once' {
            $result = Invoke-Here set made.key made-up-value-1
            $result.Thrown | Should -BeNullOrEmpty
            $result.Out | Should -BeExactly "Set 'made.key'."
            $result.Err | Should -Match '\AStrongbox: [^\n]*asked for it, or pass - and pipe it in\.\n\z'
            $result.Err | Should -Not -Match 'made-up-value'
            Get-Stored 'made.key' | Should -BeExactly 'made-up-value-1'
        }

        It 'stores the word <Word> as it was typed at <Shell>' -ForEach @(
            foreach ($shell in 'pwsh -File', 'profile function', '&', 'pwsh -Command', 'Bash', 'cmd') {
                foreach ($word in '/made/up', '0070', '1.50', '0x10', '10kb', '1e3', '-5', 'a=b', 'a:b') { @{ Shell = $shell; Word = $word } }
            }
            foreach ($shell in 'pwsh -File', 'Bash', 'cmd') {
                foreach ($word in '70', '-v', '-ab:cd', '-ab:0070', '-ab.cd', '-tok:', '0070,0123') { @{ Shell = $shell; Word = $word } }
            }
        ) {
            (Invoke-Typed "set made.key $Word" $Shell).Code | Should -Be 0
            Get-Stored 'made.key' | Should -BeExactly $Word
        }

        It 'stores the text <Typed> from a PowerShell session (<Shell>)' -ForEach @(
            foreach ($shell in 'profile function', '&', 'pwsh -Command') {
                foreach ($value in 'a,b', '0070,0123', '{abc}', '70', '-tok:x,y', '-tok:', '-ab.cd', '(0070)', ' a ') { @{ Shell = $shell; Typed = "'$value'"; Value = $value } }
            }
            @{ Shell = 'profile function'; Typed = "`"one``r``ntwo`""; Value = "one`r`ntwo" }
            @{ Shell = 'profile function'; Typed = "--purpose x '-tok:'"; Value = '-tok:' }
            @{ Shell = 'profile function'; Typed = "'-tok:' --real"; Value = '-tok:' }
            @{ Shell = 'profile function'; Typed = "'-tok:' --purpose x"; Value = '-tok:' }
            @{ Shell = 'profile function'; Typed = "'-ab[cd]' --purpose '-x[y]'"; Value = '-ab[cd]' }
            @{ Shell = 'profile function'; Typed = '$text --real'; Value = '-tok:' }
            @{ Shell = 'profile function'; Typed = "(git --version -- x | ForEach-Object { 'made-up' })"; Value = 'made-up' }
            @{ Shell = 'profile function'; Typed = "'$([char]0x2013)abc'"; Value = "$([char]0x2013)abc" }
            @{ Shell = 'profile function'; Typed = '(Get-Content one.txt)'; Value = 'made-up-1' }
            @{ Shell = 'profile function'; Typed = '(Write-Output 0070)'; Value = '0070' }
            @{ Shell = 'profile function'; Typed = '(Get-Content two.txt -Raw)'; Value = "made-up-1`r`nmade-up-2" }
        ) {
            [IO.File]::WriteAllText((Join-Path $folder 'one.txt'), 'made-up-1')
            [IO.File]::WriteAllText((Join-Path $folder 'two.txt'), "made-up-1`r`nmade-up-2")
            (Invoke-Typed "set made.key $Typed" $Shell '$text = ''-tok:''; ').Code | Should -Be 0
            Get-Stored 'made.key' | Should -BeExactly $Value
        }

        It 'refuses "<Words>" from a PowerShell session (<Shell>), and stores nothing' -ForEach @(
            $kinds = @(
                # Arrays
                'a,b', 'a, b', '(Get-Content two.txt)', '$lines', "(, 'made-up-1')", '@()', '0070,0123', 'abc,007', '1.50,2', '--tok:a,07', 'a,(1,2)'
                # Numbers without the text that was typed
                '70', '(0070)', '$number', '(1.50)', '(1e20)', '([long]70)', '([bigint]70)', '([DayOfWeek]1)'
                # Words that PowerShell cuts in two
                '-tok:x', '-tok: x', '-tok:0070', '-tok:(0070)', '-tok:x,y', '-tok:$null', '-tok: --real', '-- -tok:x', '-- -tok: --real', '-- (0070)', "$([char]0x2013)tok: --real", '-tok.made-up'
                '--purpose -tok.made-up', '--purpose -tok[made-up]', '--owner -tok[made-up]', "--purpose $([char]0x2014)tok[made-up]", '--purpose -tok(''made-up'')'
                # The same after a '--', which PowerShell drops together with its mark on such a word
                '--purpose -- -tok[made-up]', '--purpose -- -tok:made-up', "--purpose $([char]0x2013)- -tok.made-up", '-- made-up', 'made-up --'
                # Words without a dash that it cuts in two
                "--purpose 'tok'made-up", '--purpose "tok"made-up', "--purpose tok('made-up')", "--purpose ('tok')made-up"
                # Words it takes for a parameter
                '-tok', "$([char]0x2015)tok", 'made-up --purpose -tok:x', 'made-up --owner -tok'
                # Notes that are not one certain text
                'made-up --purpose a,b', 'made-up --purpose=a,b', 'made-up --owner 70', 'made-up --purpose 0070,0123'
                # Other objects
                '{0070}', '-tok:{0070}', '@{a=0070}', '(ConvertTo-SecureString 0070 -AsPlainText -Force)', '$null', '$true', '([char]65)', '([guid]::Empty)', '(Get-Item two.txt)', '([datetime]::Now)', '([pscustomobject]@{ a = 70 })', '([uri]"made-up")'
            )
            foreach ($kind in $kinds) { @{ Shell = 'profile function'; Words = "made.key $kind" } }
            foreach ($shell in '&', 'pwsh -Command') { foreach ($kind in 'a,b', '(Get-Content two.txt)', '70', '(0070)', '-tok:x', '{0070}', '--purpose -tok[made-up]', '--purpose -- -tok[made-up]', "--purpose 'tok'made-up") { @{ Shell = $shell; Words = "made.key $kind" } } }
            @{ Shell = 'profile function'; Words = 'made.key, made-up-1' }
            @{ Shell = 'profile function'; Words = 'made.key --purpose x $lines' }
            @{ Shell = 'profile function'; Words = '-- -tok[made-up]' }
        ) {
            [IO.File]::WriteAllText((Join-Path $folder 'two.txt'), "made-up-1`r`nmade-up-2")
            $result = Invoke-Typed "set $Words" $Shell '$number = 0070; $lines = ''made-up-1'', ''made-up-2''; '
            $result.Code | Should -Be 1
            $result.Out | Should -BeExactly ''
            $result.Err | Should -Match 'Nothing was stored: PowerShell did not pass a word on'
            $result.Err | Should -Not -Match '0070|0123|70[ ,]|abc,|1\.5|made-up|tok'
            Get-Count | Should -Be 0
        }

        It 'refuses what a function of the caller passes on after a --, and stores nothing' {
            $result = Invoke-Typed 'x' 'profile function' 'function outer { strongbox @args }; outer set made.key --purpose -- -tok[made-up]; exit $LASTEXITCODE; '
            $result.Err | Should -Match 'Nothing was stored: PowerShell did not pass a word on'
            Get-Count | Should -Be 0
        }

        It 'refuses "<Words>" through a function that declares <Rest>, and stores nothing' -ForEach @(
            foreach ($rest in '$Rest', '[string[]] $Rest') {
                foreach ($words in '--purpose -tok:made-up', '--owner -tok:made-up', '--purpose -tok: made-up', "--purpose $([char]0x2013)tok:made-up", '--purpose -tok:made:up', '--purpose -tok[made-up]') {
                    @{ Rest = $rest; Words = $words }
                }
            }
        ) {
            $result = Invoke-Typed 'x' 'profile function' "function outer { param([Parameter(ValueFromRemainingArguments)] $Rest) strongbox @Rest }; outer set made.key $Words; exit `$LASTEXITCODE; "
            $result.Err | Should -Match 'Nothing was stored: PowerShell did not pass a word on'
            # The error view breaks the message into lines, with a bar before each.
            $result.Err -replace '([\s|]|\e\[[\d;]*m)+', ' ' | Should -Match 'in the call of any script or function that runs it'
            $result.Err | Should -Not -Match 'made-up|tok'
            Get-Count | Should -Be 0
        }

        It 'stores <Value> for "<Line>" through functions of the caller' -ForEach @(
            @{ Line = "outer set made.key '-tok:' --purpose x"; Value = '-tok:' }
            @{ Line = "outer set made.key 'made-up' --purpose '-tok:x'"; Value = 'made-up' }
            @{ Line = "Deploy -Path:'made-up'"; Value = 'made-up' }
        ) {
            $functions = 'function outer { param([Parameter(ValueFromRemainingArguments)] $Rest) strongbox @Rest }; function Deploy { param($Path) strongbox set made.key $Path }; '
            (Invoke-Typed 'x' 'profile function' "$functions$Line; exit `$LASTEXITCODE; ").Err | Should -Not -Match 'Nothing was stored'
            Get-Stored 'made.key' | Should -BeExactly $Value
        }

        It 'takes a value in a background job only from the pipeline or the clipboard: <Case>' -ForEach @(
            @{ Case = 'words that can be cut'; Lines = [ordered]@{
                    'cut.value'  = "strongbox set cut.value made-up&'word'"
                    'cut.quoted' = "strongbox set cut.quoted 'made-up'&word"
                    'cut.note'   = "'made-up' | strongbox set cut.note - --purpose made-up&word"
                    'cut.block'  = "Start-Job { strongbox set cut.block --purpose 'tok'made-up }"
                }
            }
            # Without a pipeline, a '-' would read what PowerShell sends the job.
            @{ Case = 'a - without a pipeline'; Lines = [ordered]@{ 'cut.dash' = 'strongbox set cut.dash -&word' } }
            @{ Case = 'a pipeline'; Lines = [ordered]@{
                    'good.pipe'  = "'made-up' | strongbox set good.pipe - &"
                    'good.note'  = "'made-up' | strongbox set good.note --purpose 'a b' - &"
                    'good.block' = "Start-Job { 'made-up' | strongbox set good.block - }"
                }
            }
        ) {
            # In a process of its own, because a job keeps redirected output open until it is removed.
            $script = Join-Path $folder 'jobs.ps1'
            Set-Content -LiteralPath $script -Encoding utf8BOM -Value (@'
function word { }
function Show-Job([string] $Name, [object[]] $Made) {
    $job = $Made | Where-Object { $_ -is [Management.Automation.Job] }
    try {
        $null = $job | Wait-Job -Timeout 20
        $said = $job | Receive-Job 2>&1 | ForEach-Object { "$_ $($_ | Format-List * -Force | Out-String -Width 4000)" }
        "$Name $($job.State) $($said -join ' ' -replace '\s+', ' ')"
    } finally { $job | Remove-Job -Force }
}
'@ + "`n" + (($Lines.Keys | ForEach-Object { "Show-Job '$_' `$($($Lines[$_]))" }) -join "`n"))
            $result = Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-File', $script
            $said = $result.Out.TrimEnd("`n") -split "`n"
            $said.Count | Should -Be $Lines.Count
            foreach ($line in $said -like 'cut.*') {
                $line | Should -Match 'Nothing was stored: this is a background job'
                $line | Should -Not -Match 'made-up|word&|tok'
            }
            $good = @($Lines.Keys -like 'good.*')
            Get-Count | Should -Be $good.Count
            foreach ($name in $good) { Get-Stored $name | Should -BeExactly 'made-up' }
            if ('good.note' -in $good) { (Get-Record 'good.note').Purpose | Should -BeExactly 'a b' }
        }

        It 'stores a dash word exactly or not at all, whatever character it holds' {
            # One process for all: a line per word, as the value and as a note. The made-up name of each is its number.
            # Not '&': it makes the line a job in another process, which has a test of its own.
            $signs = @(0x21..0x7E | ForEach-Object { [char]$_ } | Where-Object { -not [char]::IsAsciiLetterOrDigit($_) -and $_ -ne '&' }) + '7', 'x' + @(0x2013..0x2015 | ForEach-Object { [char]$_ })
            $typed = @(
                foreach ($sign in $signs) { "-${sign}ab"; "-a${sign}b"; "-ab$sign" }
                foreach ($dash in 0x2013..0x2015) { foreach ($sign in ':', '.', '[', '(', '=') { "$([char]$dash)a${sign}b" } }
            )
            # A ';' ends the command, and a '$' or a backtick is evaluated, before any program gets the word.
            $evaluated = @{ '-;ab' = '-'; '-$ab' = '-'; '-`ab' = "-`ab" }
            $path = Join-Path $folder 'words.json'
            ConvertTo-Json $typed | Set-Content -LiteralPath $path -Encoding utf8
            $script = Join-Path $folder 'words.ps1'
            Set-Content -LiteralPath $script -Encoding utf8BOM -Value @"
function strongbox { if (`$MyInvocation.ExpectingInput) { `$input | & '$cli' @args } else { & '$cli' @args } }
`$PSModuleAutoLoadingPreference = 'None'
Import-Module Microsoft.PowerShell.Utility, Microsoft.PowerShell.Management, Microsoft.PowerShell.Security
`$number = 0
foreach (`$word in Get-Content -LiteralPath '$path' -Raw | ConvertFrom-Json) {
    try { `$null = Invoke-Expression "strongbox set value.`$number `$word" } catch { }
    try { `$null = Invoke-Expression "strongbox set note.`$number made-up --purpose `$word" } catch { }
    try { `$null = Invoke-Expression "strongbox set only.`$number --purpose `$word" } catch { }
    `$number++
}
'done'
"@
            (Start-Program (Join-Path $PSHOME 'pwsh.exe') '-NoProfile', '-File', $script).Out | Should -Match 'done\n\z'
            $records = @(InModuleScope Strongbox { Get-StrongboxRecord })
            $wrong = foreach ($record in $records) {
                $kind, $number = $record.Name -split '\.'
                $word = $number -match '\A\d+\z' ? $typed[[int]$number] : '(no such name)'
                $text = $kind -eq 'value' ? (Get-Stored $record.Name) : $record.Purpose
                if ($kind -eq 'only' -or $text -cne ($evaluated[$word] ?? $word) -or ($kind -eq 'note' -and (Get-Stored $record.Name) -cne 'made-up')) { "$($record.Name) <$word> gave <$text>" }
            }
            $wrong | Should -BeNullOrEmpty
            # Words such as -7ab are no parameter, so that the test shows both outcomes.
            $records.Name | Should -Contain "value.$([array]::IndexOf($typed, '-7ab'))"
            $records.Name | Should -Contain "note.$([array]::IndexOf($typed, '-7ab'))"
        }

        It 'shows the help for set <Words>, and stores nothing' -ForEach @(@{ Words = '-h' }, @{ Words = 'made.key made-up -h' }, @{ Words = 'made.key --help' }) {
            $result = Invoke-Typed "set $Words" 'profile function'
            $result.Out | Should -Match 'Using secrets'
            Get-Count | Should -Be 0
        }

        It 'refuses "<Line>", which PowerShell has changed, and does nothing' -ForEach @(
            @{ Line = 'run stub 0070,0123' }
        ) {
            $result = Invoke-Typed $Line 'profile function'
            $result.Code | Should -Be 1
            $result.Out | Should -BeExactly ''
            $result.Err | Should -Match 'Nothing was done: PowerShell has changed a word'
            $result.Err | Should -Not -Match '0070|0123|70[ ,]'
            Get-Count | Should -Be 0
        }

        It 'keeps the notes of "<Command> <Notes>" as they were typed' -ForEach @(
            @{ Command = 'set made.key made-up-value-1'; Notes = "--purpose 'a,b' --owner '70'"; Purpose = 'a,b'; Owner = '70' }
            @{ Command = 'set made.key made-up-value-1'; Notes = "--purpose='a b' --owner '-x:y'"; Purpose = 'a b'; Owner = '-x:y' }
            @{ Command = 'set made.key made-up-value-1'; Notes = '--purpose=-x:y --owner=-a[b]'; Purpose = '-x:y'; Owner = '-a[b]' }
            @{ Command = 'note made.key'; Notes = '--purpose a,b --owner 70'; Purpose = 'a,b'; Owner = '70' }
            @{ Command = 'note made.key'; Notes = '--purpose=a,b --owner -x:y'; Purpose = 'a,b'; Owner = '-x:y' }
        ) {
            if ($Command -like 'note*') { Save 'made.key' 'made-up-value-1' }
            (Invoke-Typed "$Command $Notes" 'profile function').Code | Should -Be 0
            Get-Stored 'made.key' | Should -BeExactly 'made-up-value-1'
            (Get-Record 'made.key').Purpose | Should -BeExactly $Purpose
            (Get-Record 'made.key').Owner | Should -BeExactly $Owner
        }

        It 'refuses <Word> as the value at <Shell>, because it starts with two dashes' -ForEach @(
            foreach ($shell in 'pwsh -File', 'profile function', '&', 'pwsh -Command', 'Bash', 'cmd') { foreach ($word in '--from-clipbord', '--made=up') { @{ Shell = $shell; Word = $word } } }
        ) {
            Save 'made.key' 'made-up-value-1'
            $result = Invoke-Typed "set made.key $Word" $Shell
            $result.Code | Should -Be 1
            $result.Err | Should -Match 'Nothing was stored: the value starts with two dashes'
            $result.Err | Should -Not -Match 'clipbord|made=up'
            Get-Stored 'made.key' | Should -BeExactly 'made-up-value-1'
        }

        It 'passes a script block on to a program' {
            Mock Invoke-StrongboxRun { $global:StrongboxCliTest.Given = $Command; 0 }
            $null = Invoke-Here run prog -c { Get-Date }
            $StrongboxCliTest.Given | Should -Be 'prog', '-c', ' Get-Date '
        }

        It 'takes what a PowerShell pipeline gives, for <Case>' -ForEach @(
            @{ Case = 'one text'; Before = "'made-up $([char]0xE9)$([char]0x4E2D)' | "; Value = "made-up $([char]0xE9)$([char]0x4E2D)" }
            @{ Case = 'several lines'; Before = "'one', '', 'two' | "; Value = "one`n`ntwo" }
            @{ Case = 'a last line end'; Before = "`"one``r``n`" | "; Value = 'one' }
        ) {
            $result = Invoke-Typed 'set made.key -' 'profile function' $Before
            $result.Err | Should -BeExactly ''
            Get-Stored 'made.key' | Should -BeExactly $Value
        }

        It 'refuses <Case> from a PowerShell pipeline, and stores nothing' -ForEach @(
            @{ Case = 'a number'; Before = '0070 | '; Says = 'not text' }, @{ Case = 'null'; Before = '$null | '; Says = 'not text' }, @{ Case = 'nothing'; Before = '@() | '; Says = 'it is empty' }
        ) {
            $result = Invoke-Typed 'set made.key -' 'profile function' $Before
            $result.Code | Should -Be 1
            $result.Err | Should -Match $Says
            $result.Err | Should -Not -Match '\b0*70\b'
            Get-Count | Should -Be 0
        }

        It 'refuses <Word> as the value, and keeps the one that is there' -ForEach @('--force', '--json', '--stdout', '--length=30', '--', '--made-up' | ForEach-Object { @{ Word = $_ } }) {
            Save 'made.key' 'made-up-value-1'
            (Invoke-Here set made.key $Word).Thrown | Should -Match '^Nothing was stored: .*pipe it in'
            Get-Stored 'made.key' | Should -BeExactly 'made-up-value-1'
        }

        It 'asks a person who gives no value, and hides it' {
            Set-Person $true
            Mock Read-Host { ConvertTo-SecureString -String 'typed-value' -AsPlainText -Force } -ParameterFilter { $AsSecureString }
            (Invoke-Here set made.key --owner me).Err | Should -BeExactly ''
            Get-Stored 'made.key' | Should -BeExactly 'typed-value'
            Should -Invoke Read-Host -Times 1 -Exactly
        }

        It 'never asks when nobody is at a terminal' {
            $result = Invoke-Cli 'set', 'made.key'
            $result.Code | Should -Be 1
            $result.Err | Should -Match 'set <name> -'
            Get-Count | Should -Be 0
        }

        It 'takes the clipboard and clears it, for <Case>' -ForEach @(
            @{ Case = 'a person'; Present = $true; Words = 'set', 'made.key', '--from-clipboard' }
            @{ Case = 'a script with --real'; Present = $false; Words = 'set', 'made.key', '--from-clipboard', '--real' }
            @{ Case = 'the self-test secret'; Present = $false; Words = 'set', 'tools.StrongboxSelfTest', '--from-clipboard' }
        ) {
            Set-Person $Present
            Use-MadeUpClipboard 'made-up-copied'
            (Invoke-Here @Words).Thrown | Should -BeNullOrEmpty
            Get-Stored $Words[1] | Should -BeExactly 'made-up-copied'
            $StrongboxCliTest.Clipboard | Should -BeExactly ''
        }

        It 'clears the clipboard again when the first time fails' {
            Set-Person $true
            Use-MadeUpClipboard ' made-up-copied '
            $global:StrongboxCliTest.Tries = 0
            Mock -ModuleName Strongbox Start-Sleep { }
            Mock -ModuleName Strongbox Set-StrongboxClipboard { if (++$global:StrongboxCliTest.Tries -eq 3) { $global:StrongboxCliTest.Clipboard = '' } }
            $result = Invoke-Here set made.key --from-clipboard
            $StrongboxCliTest.Clipboard | Should -BeExactly ''
            $result.Err | Should -Not -Match 'could not be cleared'
        }

        It 'says so when the clipboard <Case>' -ForEach @(@{ Case = 'keeps the value'; Held = $false }, @{ Case = 'is held by another program' ; Held = $true }) {
            Set-Person $true
            Use-MadeUpClipboard 'made-up-copied'
            $global:StrongboxCliTest.Held = $false
            Mock -ModuleName Strongbox Start-Sleep { }
            Mock -ModuleName Strongbox Get-StrongboxClipboard { if ($global:StrongboxCliTest.Held) { throw 'held' }; $global:StrongboxCliTest.Clipboard }
            $keep = $Held ? { $global:StrongboxCliTest.Held = $true } : { }
            Mock -ModuleName Strongbox Set-StrongboxClipboard $keep
            $result = Invoke-Here set made.key --from-clipboard
            $result.Thrown | Should -BeNullOrEmpty
            $result.Out | Should -BeExactly "Set 'made.key'."
            $result.Err | Should -Match 'could not be cleared, so it may still hold'
            $result.Err | Should -Not -Match 'made-up-copied'
        }

        It 'leaves what was copied since on the clipboard' {
            Set-Person $true
            Use-MadeUpClipboard 'made-up-copied'
            Mock -ModuleName Strongbox Get-StrongboxClipboard { $global:StrongboxCliTest.Clipboard; $global:StrongboxCliTest.Clipboard = 'something else' }
            (Invoke-Here set made.key --from-clipboard).Thrown | Should -BeNullOrEmpty
            Get-Stored 'made.key' | Should -BeExactly 'made-up-copied'
            $StrongboxCliTest.Clipboard | Should -BeExactly 'something else'
        }

        It 'refuses the clipboard to a script without --real, and does not read it' {
            Set-Person $false
            Use-MadeUpClipboard 'made-up-copied'
            (Invoke-Here set made.key --from-clipboard).Thrown | Should -Match '--real'
            Should -Invoke -ModuleName Strongbox Get-StrongboxClipboard -Times 0
            Get-Count | Should -Be 0
        }

        It 'refuses an empty clipboard, and a value beside --from-clipboard' {
            Set-Person $true
            Use-MadeUpClipboard ''
            (Invoke-Here set made.key --from-clipboard).Thrown | Should -Match 'holds no text'
            (Invoke-Here set made.key made-up-value-1 --from-clipboard).Thrown | Should -Match 'not both'
            Get-Count | Should -Be 0
        }

        It 'leaves the clipboard as it is when the store refuses the value' {
            Set-Person $true
            Use-MadeUpClipboard 'made-up-copied'
            (Invoke-Here set '::' --from-clipboard).Thrown | Should -Match 'is refused'
            $StrongboxCliTest.Clipboard | Should -BeExactly 'made-up-copied'
        }

        It 'refuses the retired --rotation-days by name: <Words>' -ForEach @(
            @{ Words = 'set', 'made.key', '--rotation-days', '90' }
            @{ Words = 'set', 'made.key', '--rotation-days' }
            @{ Words = 'set', 'made.key', '--rotation-days=90' }
            @{ Words = 'set', 'made.key', 'made-up-value-1', '--rotation-days', '90' }
            @{ Words = 'generate', 'made.key', '--rotation-days', '90' }
            @{ Words = 'set', 'made.key', '--purpose', '--rotation-days', '90' }
            @{ Words = 'set', 'made.key', '--owner', '--rotation-days=90' }
            @{ Words = 'generate', 'made.key', '--length', '--rotation-days', '90' }
        ) {
            $result = Invoke-Here @Words
            $result.Thrown | Should -Match '--rotation-days is retired'
            $result.Out | Should -BeExactly ''
            Get-Count | Should -Be 0
        }

        It 'refuses <Case>, stores nothing and repeats no word' -ForEach @(
            @{ Case = 'a value in two words'; Words = 'set', 'made.key', 'made-up', 'secret-part' }
            @{ Case = 'an option without its value'; Words = 'set', 'made.key', 'secret-part', '--owner' }
            @{ Case = 'an option followed by another'; Words = 'set', 'made.key', 'secret-part', '--owner', '--purpose', 'x' }
            @{ Case = 'an option followed by one with a ='; Words = 'set', 'made.key', 'secret-part', '--purpose', '--scope=project' }
            @{ Case = 'an option followed by one it does not have'; Words = 'set', 'made.key', '--purpose', '--made-up', 'secret-part' }
            @{ Case = 'an option it does not have'; Words = 'set', 'made.key', '--secret-part', 'x' }
            @{ Case = 'no name'; Words = 'set', '--from-clipboard' }
        ) {
            $result = Invoke-Here @Words
            $result.Thrown | Should -Match 'Usage: strongbox set'
            "$($result.Thrown) $($result.Err)" | Should -Not -Match 'secret-part'
            Get-Count | Should -Be 0
        }

        It 'stores a secret for one project, and shows the notices of the store on stderr' {
            Use-Repo
            (Invoke-Here set made.key made-up-value-1 --scope project).Thrown | Should -BeNullOrEmpty
            Get-Stored 'made.key::owner/repo' | Should -BeExactly 'made-up-value-1'
            (Invoke-Here set made.key made-up-value-2 --scope project --project other/repo).Thrown | Should -BeNullOrEmpty
            Get-Stored 'made.key::other/repo' | Should -BeExactly 'made-up-value-2'
            $result = Invoke-Cli 'set', 'made.key', '-' ([Text.Encoding]::UTF8.GetBytes('made-up-value-3'))
            $result.Err | Should -Match "\AStrongbox: 'made\.key' was stored as the global secret, but project 'owner/repo' has its own[^\n]*\n\z"
            $result.Out | Should -BeExactly "Set 'made.key'.`n"
        }
    }

    Context 'note, generate and remove' {
        It 'changes the notes given and keeps the value' {
            Save 'made.key' 'made-up-value-1' 'first purpose'
            (Invoke-Here note made.key --owner 'made-up owner').Out | Should -BeExactly "Changed the notes of 'made.key'."
            (Get-Record 'made.key').Purpose | Should -Be 'first purpose'
            (Get-Record 'made.key').Owner | Should -Be 'made-up owner'
            (Invoke-Here note made.key --purpose '').Thrown | Should -BeNullOrEmpty
            (Get-Record 'made.key').Purpose | Should -BeNullOrEmpty
            Get-Stored 'made.key' | Should -BeExactly 'made-up-value-1'
        }

        It 'names its own options in an error of the module' {
            Save 'made.key' 'made-up-value-1'
            (Invoke-Here note made.key).Thrown | Should -Match 'pass --purpose, --owner or both'
            (Invoke-Here generate made.key).Thrown | Should -Match 'Pass --force to replace it'
        }

        It 'generates without showing the password' {
            $result = Invoke-Cli 'generate', 'made.key', '--length', '30', '--owner', 'me'
            $result.Code | Should -Be 0
            $value = Get-Stored 'made.key'
            $value.Length | Should -Be 30
            "$($result.Out)$($result.Err)".Contains($value) | Should -BeFalse
            (Get-Record 'made.key').Owner | Should -Be 'me'
        }

        It 'replaces an existing secret only with --force' {
            Save 'made.key' 'made-up-value-1'
            (Invoke-Here generate made.key).Thrown.FullyQualifiedErrorId | Should -BeLike 'StrongboxSecretExists*'
            Get-Stored 'made.key' | Should -BeExactly 'made-up-value-1'
            (Invoke-Here generate made.key --force).Thrown | Should -BeNullOrEmpty
            (Get-Stored 'made.key').Length | Should -Be 24
        }

        It 'does not generate for <Words>' -ForEach @(
            @{ Words = 'made.key', '--scope', 'project' }, @{ Words = 'made.key', '--project=a/b' }, @{ Words = 'made.key', '--length', 'many' }, @{ Words = @('--force') }
        ) {
            (Invoke-Here generate @Words).Thrown | Should -Match '^(Nothing was (stored|done): |Usage: )'
            Get-Count | Should -Be 0
        }

        It 'removes without asking when nobody is at a terminal' {
            Save 'made.key' 'made-up-value-1'
            $result = Invoke-Cli 'remove', 'made.key'
            $result.Code | Should -Be 0
            $result.Out | Should -BeExactly "Removed 'made.key'.`n"
            Get-Count | Should -Be 0
        }

        It 'asks a person to type the name' {
            Set-Person $true
            Save 'made.key' 'made-up-value-1'
            Mock Read-Host { 'other' }
            (Invoke-Here remove made.key).Out | Should -Match 'Cancelled'
            Get-Count | Should -Be 1
            Mock Read-Host { 'made.key' }
            (Invoke-Here remove made.key).Out | Should -Match 'Removed'
            Get-Count | Should -Be 0
            Should -Invoke Read-Host -Times 2 -Exactly
            Save 'made.key' 'made-up-value-1'
            (Invoke-Here remove made.key --force).Out | Should -Match 'Removed'
            Should -Invoke Read-Host -Times 2 -Exactly
        }

        It 'asks about <Stored> for made.key' -ForEach @(
            @{ Stored = 'made.key::owner/repo'; Names = 'made.key', 'made.key::owner/repo'; Asks = "Remove 'made.key::owner/repo', the secret of one project?" }
            @{ Stored = 'made.key'; Names = @('made.key'); Asks = "Remove 'made.key', the global secret?" }
            @{ Stored = 'a damaged one'; Names = 'made.key', 'made.key::owner/repo'; Asks = "Remove 'made.key::owner/repo', the secret of one project?"; Damaged = $true }
        ) {
            Use-Repo
            Set-Person $true
            foreach ($name in $Names) { Save $name 'made-up-value-1' }
            if ($Damaged) {
                $file = Get-ChildItem -LiteralPath (Join-Path $env:STRONGBOX_HOME 'store') -Filter '*.json' | Where-Object Name -NE 's_made.key.json'
                Set-Content -LiteralPath $file.FullName -Value 'x'
            }
            Mock Read-Host { $global:StrongboxCliTest.Asked = $Prompt; 'made.key' }
            (Invoke-Here remove made.key).Thrown | Should -BeNullOrEmpty
            $StrongboxCliTest.Asked | Should -BeLike "$Asks*"
            @(Get-ChildItem -LiteralPath (Join-Path $env:STRONGBOX_HOME 'store') -Filter '*.json') | Should -HaveCount ($Names.Count - 1)
        }

        It 'does not ask about a secret that is not there' {
            Set-Person $true
            Mock Read-Host { 'no.such' }
            (Invoke-Here remove no.such).Thrown | Should -Match 'was not found'
            Should -Invoke Read-Host -Times 0
        }

        It 'does not say it is done when the store refuses' {
            $result = Invoke-Cli 'remove', 'no.such'
            $result.Code | Should -Be 1
            $result.Out | Should -BeExactly ''
            $result.Err | Should -BeExactly "Strongbox: Secret 'no.such' was not found.`n"
        }
    }

    Context 'list, sent and check' {
        BeforeEach {
            Use-Repo
            Save 'made.key' 'made-up-value-1' ('a long purpose ' * 20)
            Save 'other.key::owner/repo' 'made-up-value-2'
            InModuleScope Strongbox { Save-StrongboxSent -Project 'owner/repo' -Target 'api' -Place 'p/e/s' -Records (Get-StrongboxRecord -Name 'made.key') -State sent }
            function Assert-NoValue($Result) {
                $protected = (Get-Record 'made.key').Value
                foreach ($text in $Result.Out, $Result.Err) {
                    $text | Should -Not -Match 'made-up-value'
                    $text.Contains($protected) | Should -BeFalse
                }
            }
        }

        It 'lists every secret as a table and as JSON, without a value' {
            $table = Invoke-Cli 'list'
            $table.Out | Should -Match 'made\.key'
            $table.Out | Should -Match 'other\.key::owner/repo'
            $table.Out | Should -Match 'api \(current\)'
            $table.Out | Should -Match 'a long purpose'
            $table.Out | Should -Not -Match "`e"
            Assert-NoValue $table
            $json = Invoke-Cli 'list', '--json'
            $rows = $json.Out | ConvertFrom-Json
            $rows.Name | Should -Be 'made.key', 'other.key::owner/repo'
            $rows[0].Targets[0].Place | Should -Be 'p/e/s'
            Assert-NoValue $json
        }

        It 'writes notes as UTF-8, on stdout and on stderr' {
            $text = "$([char]0xE9)$([char]0x4E2D)"
            Save 'made.key' 'made-up-value-1' $text
            (Invoke-Cli 'list').Out | Should -Match $text
            ((Invoke-Cli 'list', '--json').Out | ConvertFrom-Json)[0].Purpose | Should -BeExactly $text
            (Invoke-Cli 'send', $text).Err | Should -Match $text
        }

        It 'marks a damaged record in the table' {
            Set-Content -LiteralPath (Join-Path $env:STRONGBOX_HOME 'store' 's_made.key.json') -Value 'x'
            (Invoke-Here list).Out | Should -Match 'made\.key .*damaged'
        }

        It 'lists what was sent as a table and as JSON, without a value' {
            $table = Invoke-Cli 'sent'
            $table.Out | Should -Match 'api +made\.key +current .*p/e/s'
            Assert-NoValue $table
            $json = Invoke-Cli 'sent', '--json'
            ($json.Out | ConvertFrom-Json).Target | Should -Be 'api'
            Assert-NoValue $json
        }

        It 'shows the note of a row for unknown sends below the table, and leaves the other rows as they are' {
            $before = (Invoke-Here sent).Out
            InModuleScope Strongbox {
                $since = [datetime]::new(2026, 12, 1, 12, 0, 0, [DateTimeKind]::Utc)
                $path = Get-StrongboxSentPath -Project 'owner/repo' -Target 'pi' -StoreHome (Get-StrongboxHome)
                Write-StrongboxSentFile -Path $path -Project 'owner/repo' -Target 'pi' -Entries @() -Unknown ([pscustomobject]@{ Since = $since; Until = $since.AddDays(1); Settled = @() })
            }
            $note = (Get-StrongboxSentList | Where-Object Target -EQ 'pi').Note
            $note | Should -Not -BeNullOrEmpty
            $time = [datetime]::new(2026, 12, 1, 12, 0, 0, [DateTimeKind]::Utc).ToLocalTime().ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture)
            $result = Invoke-Cli 'sent'
            $lines = $result.Out.Trim("`n").Split("`n")
            $lines[-1] | Should -BeExactly "Target 'pi' of 'owner/repo', at $($time): $note"
            $squeeze = { param($Text) $Text -replace ' +', ' ' -replace ' $' }
            $row = @($before -split '\r?\n' | Where-Object { $_ -match 'made\.key' })[0]
            @($lines | ForEach-Object { & $squeeze $_ }) | Should -Contain (& $squeeze $row)
            $result.Out | Should -Match 'pi +\(may hold any\) +unknown '
            $before | Should -Not -Match 'unknown'
            Assert-NoValue $result
        }

        It 'gives an empty JSON list for an empty store' {
            $env:STRONGBOX_HOME = New-Folder
            InModuleScope Strongbox { Initialize-StrongboxStore }
            foreach ($command in 'list', 'sent') {
                (Invoke-Here $command --json).Out | Should -BeExactly '[]'
                (Invoke-Here $command).Out | Should -BeExactly ''
            }
        }

        It 'checks the store without showing a value, and exits 1 on a problem' {
            $good = Invoke-Cli 'check'
            $good.Code | Should -Be 0
            $good.Out | Should -BeExactly "The Strongbox check found no problems in 2 secrets.`n"
            Assert-NoValue $good
            (Invoke-Here remove made.key).Thrown | Should -BeNullOrEmpty
            $bad = Invoke-Cli 'check'
            $bad.Code | Should -Be 1
            $bad.Err | Should -Match "'made\.key' is required"
        }
    }

    Context 'the backup line' {
        BeforeEach {
            Save 'made.key' 'made-up-value-1'
            Mock Test-Strongbox { 'fine' }
        }

        It 'is one line on stderr for list, and none for get' {
            $before = Invoke-Cli 'list'
            $before.Err | Should -BeExactly ''
            Set-Overdue
            $after = Invoke-Cli 'list'
            $after.Out | Should -BeExactly $before.Out
            $after.Err | Should -Match '\AStrongbox: [^\n]*No daily backup run[^\n]*\n\z'
            $get = Invoke-Cli 'get', 'made.key', '--real'
            $get.Err | Should -BeExactly ''
            $get.Out | Should -BeExactly "made-up-value-1`n"
        }

        It 'comes once after <Words>' -ForEach @(
            @{ Words = 'set', 'a.b', '--purpose', 'x' }, @{ Words = 'note', 'made.key', '--owner', 'x' }, @{ Words = 'generate', 'a.b' }, @{ Words = 'remove', 'made.key' }
            @{ Words = 'reveal', 'made.key', '--real' }, @{ Words = 'send', 'x' }, @{ Words = @('sent') }, @{ Words = 'backup', 'status' }, @{ Words = 'list', '--wrong' }
        ) {
            Set-Overdue
            Set-Person $false
            Use-MadeUpClipboard ''
            [regex]::Matches((Invoke-Here @Words).Err, 'No daily backup run') | Should -HaveCount 1
        }

        It 'comes once from check, which names it among its problems' {
            Set-Overdue
            [regex]::Matches((Invoke-Cli 'check').Err, 'No daily backup run') | Should -HaveCount 1
        }

        It 'does not come from reveal --stdout' {
            Set-Overdue
            $result = Invoke-Here reveal made.key --stdout --real
            $result.Out | Should -BeExactly 'made-up-value-1'
            $result.Err | Should -BeExactly ''
        }

        It 'does not call a backup overdue that just went well' {
            Set-Overdue
            Mock Invoke-StrongboxBackup { Remove-Item -LiteralPath (Join-Path $env:STRONGBOX_HOME 'config.json') }
            $result = Invoke-Here backup now
            $result.Out | Should -Match 'is backed up'
            $result.Err | Should -BeExactly ''
        }
    }

    Context 'send and backup' {
        It 'passes "<Words>" on to <Function>' -ForEach @(
            @{ Words = 'send', 'api'; Function = 'Send-StrongboxSecret'; Given = @{ Target = 'api' } }
            @{ Words = 'backup', 'now'; Function = 'Invoke-StrongboxBackup'; Given = @{} }
            @{ Words = 'backup', 'daily'; Function = 'Invoke-StrongboxBackup'; Given = @{ Daily = $true } }
            @{ Words = 'backup', 'host', 'example-host'; Function = 'Set-StrongboxBackupHost'; Given = @{ HostName = 'example-host' } }
            @{ Words = 'backup', 'host', 'example-host', 'a folder'; Function = 'Set-StrongboxBackupHost'; Given = @{ HostName = 'example-host'; Folder = 'a folder' } }
            @{ Words = 'backup', 'fetch'; Function = 'Receive-StrongboxBackup'; Given = @{} }
            @{ Words = 'backup', 'restore', 'a.age'; Function = 'Import-StrongboxBackup'; Given = @{ Path = 'a.age'; Force = $false } }
            @{ Words = 'backup', 'restore', '--force', 'a.age', '--into', 'b c'; Function = 'Import-StrongboxBackup'; Given = @{ Path = 'a.age'; Into = 'b c'; Force = $true } }
            @{ Words = 'backup', 'key'; Function = 'New-StrongboxRecoveryKey'; Given = @{ Replace = $false } }
            @{ Words = 'backup', 'key', '--replace'; Function = 'New-StrongboxRecoveryKey'; Given = @{ Replace = $true } }
        ) {
            Mock $Function { $global:StrongboxCliTest.Given = @{} + $PesterBoundParameters }
            (Invoke-Here @Words).Thrown | Should -BeNullOrEmpty
            Should -Invoke $Function -Times 1 -Exactly
            $StrongboxCliTest.Given.Keys | Sort-Object | Should -Be ($Given.Keys | Sort-Object)
            foreach ($key in $Given.Keys) { $StrongboxCliTest.Given[$key] | Should -Be $Given[$key] }
        }

        It 'calls nothing for "backup <Words>"' -ForEach @(
            @{ Words = @() }, @{ Words = @('host') }, @{ Words = @('restore') }, @{ Words = 'now', 'x' }, @{ Words = 'key', '--force' }, @{ Words = 'export', 'x' }
        ) {
            foreach ($name in 'Invoke-StrongboxBackup', 'Set-StrongboxBackupHost', 'Import-StrongboxBackup', 'New-StrongboxRecoveryKey', 'Export-StrongboxBackup') { Mock $name { throw 'called' } }
            (Invoke-Here backup @Words).Thrown | Should -Match 'Usage: strongbox backup'
        }

        It 'names --replace where the module names -Replace' {
            Mock New-StrongboxRecoveryKey { throw 'Keys exist. -Replace makes new ones; run this again with -Replace.' }
            $result = Invoke-Here backup key
            $result.Thrown.Exception.Message | Should -BeExactly 'Keys exist. --replace makes new ones; run this again with --replace.'
        }

        It 'shows what a restore says on stderr, with its own option names' {
            Mock Import-StrongboxBackup { Write-Host 'Kept 1. -Force replaces them too.' }
            $result = Invoke-Here backup restore a.age
            $result.Err | Should -BeExactly "Strongbox: Kept 1. --force replaces them too.`n"
            $result.Out | Should -BeExactly ''
        }

        It 'shows the status of a home <Case>' -ForEach @(
            @{ Case = 'without backups'; Says = 'no host is set', 'Backup keys: +none', 'Last good backup: +none', 'Backup owed: +no'; Files = @{} }
            @{ Case = 'with good ones'; Says = 'example-host:made-up-folder', 'strongbox-one\.age, 2026-01-0', 'strongbox-one\.age, .*, example-host:made-up-folder', 'Last error: +Offline', 'Backup owed: +since 2026-01-0'
                Files = @{
                    'config.json'       = '{"backupHost":"example-host","backupFolder":"made-up-folder","since":"2026-01-01T12:00:00.0000000Z"}'
                    'backup-state.json' = '{"lastGoodFile":"strongbox-one.age","lastGoodAt":"2026-01-02T12:00:00.0000000Z","piFile":"strongbox-one.age","piAt":"2026-01-02T12:00:00.0000000Z","piPlace":"example-host:made-up-folder","lastError":"Offline"}'
                    'backup-due'        = '{"since":"2026-01-02T12:00:00.0000000Z","id":"x"}'
                }
            }
            @{ Case = 'with damaged files'; Says = 'config\.json.*damaged', 'backup-state\.json is damaged', 'backup-due is damaged'; Files = @{ 'config.json' = '{'; 'backup-state.json' = '{'; 'backup-due' = '{' } }
        ) {
            foreach ($name in $Files.Keys) { Set-Content -LiteralPath (Join-Path $env:STRONGBOX_HOME $name) -Value $Files[$name] }
            $result = Invoke-Here backup status
            $result.Thrown | Should -BeNullOrEmpty
            foreach ($text in $Says) { $result.Out | Should -Match $text }
        }
    }

    Context 'serve' {
        BeforeAll {
            # Nothing here may reach a page server on ports 443 and 80, or the certificate of the real page. So a page
            # server runs only on a free port, from a copy of the program with a host name that has no certificate.
            . (Join-Path $root 'ui' 'Get-StrongboxPageServer.ps1')
            function Get-HostAddress { param($Name) }
            function Get-PageScheme { param($Port) }
            function Stop-PageServer { param($Server) }
            $script:mine = [Collections.Generic.List[Diagnostics.Process]]::new()
            $script:trees = [Collections.Generic.List[string]]::new()

            function Edit-Text([string] $Path, [string] $Old, [string] $New) {
                $text = [IO.File]::ReadAllText($Path)
                [regex]::Matches($text, [regex]::Escape($Old)) | Should -HaveCount 1 -Because "the test changes '$Old'"
                [IO.File]::WriteAllText($Path, $text.Replace($Old, $New))
            }
            function New-Tree([string] $Server) {
                # Returns the path of the copy's command line. With $Server, that is the text of its server script.
                $tree = New-Folder
                $script:trees.Add($tree)
                foreach ($name in 'bin', 'ui', 'Strongbox') { Copy-Item -LiteralPath (Join-Path $root $name) -Destination $tree -Recurse }
                $path = Join-Path $tree 'ui' 'Start-StrongboxUi.ps1'
                Edit-Text $path "'strongbox.local'" "'page.invalid'"
                if ($Server) { [IO.File]::WriteAllText($path, $Server) }
                Edit-Text (Join-Path $tree 'bin' 'strongbox.ps1') "'strongbox.local'" "'page.invalid'"
                Join-Path $tree 'bin' 'strongbox.ps1'
            }
            function Get-FreePort {
                $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
                $probe.Start()
                try { $probe.LocalEndpoint.Port } finally { $probe.Stop() }
            }
            function Start-Other([string] $Code) {
                # Another pwsh, which is no page server. It writes 'ready' to a file when its code has run.
                $ready = Join-Path (New-Folder) 'ready'
                $process = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList '-NoProfile', '-Command', "$Code; [IO.File]::WriteAllText('$ready', ''); [Threading.Thread]::Sleep(-1)" -WindowStyle Hidden -PassThru
                $script:mine.Add($process)
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (-not [IO.File]::Exists($ready)) {
                    if ($process.HasExited -or $clock.Elapsed.TotalSeconds -gt 60) { throw 'The other program did not start.' }
                    Start-Sleep -Milliseconds 100
                }
                $process
            }
            function Start-Listener([int] $Port) { Start-Other "`$l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port); `$l.Start()" }
            function Get-ServeLog { Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'strongbox-serve-*.log' | Where-Object LastWriteTime -GT $script:began }
        }
        BeforeEach { $script:began = Get-Date }
        AfterAll {
            foreach ($process in $script:mine) {
                if (-not $process.HasExited) { $process.Kill(); $null = $process.WaitForExit(10000) }
                $process.Dispose()
            }
            # The servers that a copy of this file started, known by their folder.
            foreach ($row in Get-CimInstance -ClassName Win32_Process -Filter "Name = 'pwsh.exe'") {
                if ($script:trees | Where-Object { "$($row.CommandLine)".Contains($_) }) { Stop-Process -Id $row.ProcessId -Force -ErrorAction SilentlyContinue }
            }
        }

        It 'starts one server, gives its address, and stops it and no other' {
            $script:cli = New-Tree
            try {
                $port, $second = (Get-FreePort), (Get-FreePort)
                $none = Invoke-Cli 'serve', 'status', '--port', $port
                $none.Out | Should -BeExactly "The web page is not running on port $port.`n"
                $none.Err | Should -BeExactly ''
                $none.Code | Should -Be 0

                $first = Invoke-Cli 'serve', 'start', '--port', $port
                $first.Code | Should -Be 0 -Because $first.Err
                $first.Out | Should -Match "\AThe web page is running on http://127\.0\.0\.1:$port \(PID (\d+)\)\.\n\z"
                $id = [int][regex]::Match($first.Out, 'PID (\d+)').Groups[1].Value
                $first.Err | Should -Match "\AStrongbox: [^\n]*no token yet[^\n]*strongbox serve token[^\n]*\n\z"
                Get-ServeLog | Should -BeNullOrEmpty

                # With a token in place, no output holds it or its hash.
                $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('made-up-token')))
                [IO.File]::WriteAllText((Join-Path $env:STRONGBOX_HOME 'page-token.json'), (@{ hash = $hash; made = '2026-01-01T00:00:00Z' } | ConvertTo-Json))
                $again = Invoke-Cli 'serve', 'start', "--port=$port"
                $again.Out | Should -BeExactly "The web page is already running on http://127.0.0.1:$port (PID $id).`n"
                $again.Code | Should -Be 0
                $other = Invoke-Cli 'serve', 'start', '--port', $second
                $other.Code | Should -Be 0 -Because $other.Err
                $status = Invoke-Cli 'serve', 'status', '--port', $port
                $status.Out | Should -BeExactly "The web page is running on http://127.0.0.1:$port (PID $id).`n"
                @(Get-StrongboxPageServer -Port $port).Process.Id | Should -Be $id
                @(Get-NetTCPConnection -State Listen -OwningProcess $id).LocalAddress | Should -Be '127.0.0.1'

                $stop = Invoke-Cli 'serve', 'stop', '--port', $port
                $stop.Out | Should -BeExactly "The web page on port $port was stopped (PID $id).`n"
                $stop.Code | Should -Be 0
                Get-Process -Id $id -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
                (Invoke-Cli 'serve', 'status', '--port', $second).Out | Should -Match "is running on http://127\.0\.0\.1:$second "
                $last = Invoke-Cli 'serve', 'stop', '--port', $second
                $last.Out | Should -Match 'was stopped'
                foreach ($result in $again, $other, $status, $stop, $last) {
                    $result.Err | Should -BeExactly ''
                    $result.Out | Should -Not -Match "made-up-token|$hash"
                }
            } finally { $script:cli = Join-Path $root 'bin' 'strongbox.ps1' }
        }

        It 'names another program that holds the port, and leaves it alone' {
            $script:cli = New-Tree
            try {
                $port = Get-FreePort
                $other = Start-Listener $port
                $start = Invoke-Cli 'serve', 'start', '--port', $port
                $start.Code | Should -Be 1
                $start.Out | Should -BeExactly ''
                $start.Err | Should -Match "port $port is held by pwsh \(PID $($other.Id)\)"
                foreach ($action in 'stop', 'status') {
                    $result = Invoke-Cli 'serve', $action, '--port', $port
                    $result.Code | Should -Be 0
                    $result.Out | Should -BeExactly "The web page is not running on port $port.`n"
                    $result.Err | Should -BeExactly "Strongbox: port $port is held by pwsh (PID $($other.Id)), which is not the web page. It was left alone.`n"
                }
                $other.HasExited | Should -BeFalse
            } finally { $script:cli = Join-Path $root 'bin' 'strongbox.ps1' }
        }

        It 'shows the error text of a server that ends at once, long before the time is up' {
            $script:cli = New-Tree 'param([int] $Port) Write-Host "made-up line"; [Console]::Error.WriteLine("made-up trouble on $Port"); throw "made-up end in $PWD"'
            try {
                $port = Get-FreePort
                $clock = [Diagnostics.Stopwatch]::StartNew()
                $result = Invoke-Cli 'serve', 'start', '--port', $port
                $clock.Elapsed.TotalSeconds | Should -BeLessThan 20
                $result.Code | Should -Be 1
                $result.Out | Should -BeExactly ''
                $result.Err | Should -Match 'was not started: its server ended'
                $result.Err | Should -Match "made-up line\nmade-up trouble on $port\nmade-up end in $([regex]::Escape($env:STRONGBOX_HOME))"
                Get-ServeLog | Should -BeNullOrEmpty
            } finally { $script:cli = Join-Path $root 'bin' 'strongbox.ps1' }
        }

        It 'ends a server that does not answer in time, and shows its error text' {
            # This one listens, and never answers.
            $script:cli = New-Tree 'param([int] $Port) [IO.File]::WriteAllText("$PWD\id", $PID); $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port); $l.Start(); Write-Host "made-up line"; [Threading.Thread]::Sleep(-1)'
            Edit-Text $cli '$pageStartSeconds = 30' '$pageStartSeconds = 6'
            try {
                $result = Invoke-Cli 'serve', 'start', '--port', (Get-FreePort)
                $result.Code | Should -Be 1
                $result.Out | Should -BeExactly ''
                $result.Err | Should -Match 'did not answer within 6 seconds'
                $result.Err | Should -Match 'made-up line'
                $id = [int][IO.File]::ReadAllText((Join-Path $env:STRONGBOX_HOME 'id'))
                Get-Process -Id $id -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
                Get-ServeLog | Should -BeNullOrEmpty
            } finally { $script:cli = Join-Path $root 'bin' 'strongbox.ps1' }
        }

        It 'refuses to make a token without a terminal: <Words>' -ForEach @(@{ Words = 'serve', 'token' }, @{ Words = 'serve', 'token', '--real' }) {
            $before = @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME -Recurse).FullName
            $result = Invoke-Cli $Words
            $result.Code | Should -Be 1
            $result.Out | Should -BeExactly ''
            $result.Err | Should -Match 'No token was made|an option this command does not have'
            $result.Err | Should -Not -Match '[0-9a-fA-F]{32}'
            @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME -Recurse).FullName | Should -Be $before
        }

        It 'has the module make the token' {
            Mock New-StrongboxPageToken { }
            (Invoke-Here serve token).Thrown | Should -BeNullOrEmpty
            Should -Invoke New-StrongboxPageToken -Times 1 -Exactly
        }

        It 'does nothing for "serve <Words>"' -ForEach @(
            @{ Words = @() }, @{ Words = @('restart') }, @{ Words = 'start', 'x' }, @{ Words = 'stop', '--port' }, @{ Words = 'start', '--port', 'x' }
            @{ Words = 'stop', '--port', '0' }, @{ Words = 'stop', '--port', '65536' }, @{ Words = 'token', '--port', '1' }
        ) {
            Mock Get-StrongboxPageServer { throw 'called' }
            Mock New-StrongboxPageToken { throw 'called' }
            Mock Start-Process { throw 'called' }
            (Invoke-Here serve @Words).Thrown | Should -Match 'Usage: strongbox serve|a whole number, from 1 to 65535'
        }

        It 'looks at ports 443 and 80 without --port, for <Action>' -ForEach @(@{ Action = 'start' }, @{ Action = 'stop' }, @{ Action = 'status' }) {
            Mock Get-StrongboxPageServer { $global:StrongboxCliTest.Ports += , @($Port) }
            Mock Get-NetTCPConnection { }
            Mock Start-Process { $global:StrongboxCliTest.Started = "$ArgumentList"; [pscustomobject]@{ HasExited = $true } }
            $StrongboxCliTest.Ports = @()
            $StrongboxCliTest.Started = $null
            $result = Invoke-Here serve $Action
            foreach ($ports in $StrongboxCliTest.Ports) { $ports | Should -Be 443, 80 }
            $StrongboxCliTest.Ports.Count | Should -BeGreaterThan 0
            if ($Action -eq 'start') {
                # The server script chooses between the two itself.
                $StrongboxCliTest.Started | Should -Match 'Start-StrongboxUi\.ps1'
                $StrongboxCliTest.Started | Should -Not -Match '-Port'
                $result.Thrown | Should -Match 'was not started'
            } else {
                $StrongboxCliTest.Started | Should -BeNullOrEmpty
                $result.Out | Should -BeExactly 'The web page is not running on port 443 or 80.'
            }
        }

        It 'gives the server of another start that was faster' {
            $StrongboxCliTest.Calls = 0
            Mock Get-StrongboxPageServer { if ($global:StrongboxCliTest.Calls++) { [pscustomobject]@{ Process = [pscustomobject]@{ Id = 7 }; Port = 4711 } } }
            Mock Get-NetTCPConnection { }
            Mock Get-HostAddress { }
            Mock Get-PageScheme { 'http' }
            Mock Start-Process { [pscustomobject]@{ HasExited = $true } }
            $result = Invoke-Here serve start --port 4711
            $result.Thrown | Should -BeNullOrEmpty
            $result.Out | Should -BeExactly 'The web page is running on http://127.0.0.1:4711 (PID 7).'
        }

        It 'prints <Shown> when the name <Case>' -ForEach @(
            @{ Case = 'leads to this PC'; Found = , '127.0.0.1'; Scheme = 'https'; Port = 443; Shown = 'https://strongbox.local' }
            @{ Case = 'leads to this PC in both ways'; Found = '::1', '127.0.0.1'; Scheme = 'http'; Port = 80; Shown = 'http://strongbox.local' }
            @{ Case = 'leads to this PC, on another port'; Found = , '127.0.0.1'; Scheme = 'https'; Port = 4711; Shown = 'https://strongbox.local:4711' }
            @{ Case = 'leads to another PC'; Found = , '192.0.2.1'; Scheme = 'https'; Port = 443; Shown = 'https://127.0.0.1' }
            @{ Case = 'leads to another PC too'; Found = '127.0.0.1', '192.0.2.1'; Scheme = 'https'; Port = 443; Shown = 'https://127.0.0.1' }
            @{ Case = 'leads to ::1 only, where the page does not listen'; Found = , '::1'; Scheme = 'http'; Port = 80; Shown = 'http://127.0.0.1' }
            @{ Case = 'is not known'; Found = $null; Scheme = 'https'; Port = 443; Shown = 'https://127.0.0.1' }
        ) {
            $StrongboxCliTest.Case = $_
            Mock Get-StrongboxPageServer { [pscustomobject]@{ Process = [pscustomobject]@{ Id = 7 }; Port = $global:StrongboxCliTest.Case.Port } }
            Mock Get-NetTCPConnection { }
            Mock Get-PageScheme { $global:StrongboxCliTest.Case.Scheme }
            Mock Get-HostAddress {
                if ($Name -ne 'strongbox.local' -or -not $global:StrongboxCliTest.Case.Found) { throw 'No such host is known.' }
                $global:StrongboxCliTest.Case.Found | ForEach-Object { [Net.IPAddress]::Parse($_) }
            }
            foreach ($action in 'status', 'start') {
                $result = Invoke-Here serve $action
                $result.Thrown | Should -BeNullOrEmpty
                $result.Out | Should -Match " running on $([regex]::Escape($Shown)) \(PID 7\)\.\z"
            }
        }

        It 'sees a server that answers over HTTPS only, whatever name its certificate has' {
            # The certificate is made in memory and never enters a certificate store.
            $port = Get-FreePort
            $other = Start-Other @"
`$key = [Security.Cryptography.RSA]::Create(2048)
`$request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=page.invalid', `$key, 'SHA256', [Security.Cryptography.RSASignaturePadding]::Pkcs1)
`$made = `$request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
`$cert = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadPkcs12(`$made.Export('Pfx'), '')
`$l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $port); `$l.Start()
`$work = [powershell]::Create().AddScript({ param(`$l, `$cert)
    while (`$true) {
        `$client = `$l.AcceptTcpClient()
        try {
            `$tls = [Net.Security.SslStream]::new(`$client.GetStream())
            `$tls.AuthenticateAsServer(`$cert)
            `$null = `$tls.Read([byte[]]::new(4096), 0, 4096)
            `$tls.Write([Text.Encoding]::ASCII.GetBytes(('HTTP/1.1 200 OK', 'Content-Length: 0', 'Connection: close', '', '' -join [char]13 + [char]10)))
        } catch { } finally { `$client.Dispose() }
    } }).AddArgument(`$l).AddArgument(`$cert)
`$null = `$work.BeginInvoke()
"@.Replace('"', '\"')
            $StrongboxCliTest.Server = [pscustomobject]@{ Process = $other; Port = $port }
            Mock Get-StrongboxPageServer { $global:StrongboxCliTest.Server }
            Mock Get-HostAddress { }
            $result = Invoke-Here serve status --port $port
            $result.Thrown | Should -BeNullOrEmpty
            $result.Out | Should -BeExactly "The web page is running on https://127.0.0.1:$port (PID $($other.Id))."
        }

        It 'opens every server it will stop before it stops the first' {
            $StrongboxCliTest.Order = [Collections.Generic.List[string]]::new()
            Mock Get-StrongboxPageServer {
                foreach ($id in 7, 8) {
                    $process = [pscustomobject]@{ Id = $id }
                    $process | Add-Member -MemberType ScriptProperty -Name Handle -Value { $global:StrongboxCliTest.Order.Add("open $($this.Id)"); 1 }
                    [pscustomobject]@{ Process = $process; Port = 4700 + $id }
                }
            }
            Mock Get-NetTCPConnection { }
            Mock Stop-PageServer { $global:StrongboxCliTest.Order.Add("stop $($Server.Process.Id)") }
            (Invoke-Here serve stop).Thrown | Should -BeNullOrEmpty
            $StrongboxCliTest.Order | Should -Be 'open 7', 'open 8', 'stop 7', 'stop 8'
        }

        It 'stops the others when one has ended by itself' {
            $gone, $other = (Start-Other '$null = 1'), (Start-Other '$null = 1')
            # Made from the id, as the list of servers has them, so neither has an open handle yet.
            $StrongboxCliTest.Servers = foreach ($process in $gone, $other) { [pscustomobject]@{ Process = [Diagnostics.Process]::GetProcessById($process.Id); Port = 4711 } }
            $gone.Kill()
            $gone.WaitForExit(10000) | Should -BeTrue
            Mock Get-StrongboxPageServer { $global:StrongboxCliTest.Servers }
            Mock Get-NetTCPConnection { }
            Mock Stop-PageServer { if (-not $Server.Process.HasExited) { $Server.Process.Kill() } }
            (Invoke-Here serve stop --port 4711).Thrown | Should -BeNullOrEmpty
            $other.WaitForExit(10000) | Should -BeTrue
        }

        It 'deletes the output files of killed starts, once they are a day old' {
            $temp = New-Folder
            $before = @{}
            foreach ($name in 'TMP', 'TEMP') { $before[$name] = [Environment]::GetEnvironmentVariable($name) }
            foreach ($file in @{ Name = 'strongbox-serve-old.log'; Hours = 25 }, @{ Name = 'strongbox-serve-new.log'; Hours = 23 }, @{ Name = 'other-old.log'; Hours = 25 }) {
                $path = Join-Path $temp $file.Name
                [IO.File]::WriteAllText($path, 'made-up')
                [IO.File]::SetLastWriteTimeUtc($path, [datetime]::UtcNow.AddHours(-$file.Hours))
            }
            Mock Get-StrongboxPageServer { [pscustomobject]@{ Process = [pscustomobject]@{ Id = 7 }; Port = 4711 } }
            Mock Get-NetTCPConnection { }
            Mock Get-HostAddress { }
            Mock Get-PageScheme { 'http' }
            $env:TMP = $env:TEMP = $temp
            try {
                (Invoke-Here serve status --port 4711).Thrown | Should -BeNullOrEmpty
                @(Get-ChildItem -LiteralPath $temp) | Should -HaveCount 3
                (Invoke-Here serve start --port 4711).Thrown | Should -BeNullOrEmpty
            } finally { foreach ($name in $before.Keys) { [Environment]::SetEnvironmentVariable($name, $before[$name]) } }
            @(Get-ChildItem -LiteralPath $temp).Name | Sort-Object | Should -Be 'other-old.log', 'strongbox-serve-new.log'
        }

        It 'says so when a page server does not answer' {
            $StrongboxCliTest.Server = [pscustomobject]@{ Process = [pscustomobject]@{ Id = 7 }; Port = 4711 }
            Mock Get-StrongboxPageServer { $global:StrongboxCliTest.Server }
            Mock Get-PageScheme { }
            Mock Start-Process { throw 'called' }
            foreach ($action in 'status', 'start') { (Invoke-Here serve $action --port 4711).Thrown | Should -Match 'PID 7\).*does not answer.*serve stop' }
        }

        It 'ends a page server that <Case>' -ForEach @(
            @{ Case = 'has no event to stop it, as in version 1'; Code = '$null = 1'; Says = '\A\z' }
            @{ Case = 'does not stop when asked'; Code = '$e = [Threading.EventWaitHandle]::new($false, ''ManualReset'', ''Local\StrongboxPage-'' + $PID)'; Says = 'did not stop when asked.*clipboard' }
        ) {
            $script:cli = New-Tree
            Edit-Text $cli '$pageStopSeconds = 30' '$pageStopSeconds = 1'
            try {
                $server = Start-Other $Code
                $StrongboxCliTest.Server = [pscustomobject]@{ Process = $server; Port = 4711 }
                Mock Get-StrongboxPageServer { $global:StrongboxCliTest.Server }
                Mock Get-NetTCPConnection { }
                $result = Invoke-Here serve stop --port 4711
                $result.Thrown | Should -BeNullOrEmpty
                $result.Out | Should -BeExactly "The web page on port 4711 was stopped (PID $($server.Id))."
                $result.Err | Should -Match $Says
                $server.HasExited | Should -BeTrue
            } finally {
                $script:cli = Join-Path $root 'bin' 'strongbox.ps1'
                # The copy ran in this process, and Pester refuses to work with two modules of one name.
                Get-Module Strongbox -All | Where-Object ModuleBase -NE (Join-Path $root 'Strongbox') | Remove-Module -Force
            }
        }
    }

    Context 'usage' {
        It 'shows every command for "<Words>"' -ForEach @(@{ Words = @() }, @{ Words = @('help') }, @{ Words = @('--help') }) {
            $result = Invoke-Cli $Words
            $result.Code | Should -Be 0
            foreach ($command in 'list', 'check', 'get', 'set', 'note', 'generate', 'remove', 'reveal', 'run', 'send', 'sent') { $result.Out | Should -Match "(?m)^  $command " }
            foreach ($command in 'now', 'daily', 'status', 'host', 'fetch', 'restore', 'key') { $result.Out | Should -Match "(?m)^  backup $command " }
            foreach ($command in 'start', 'stop', 'status', 'token') { $result.Out | Should -Match "(?m)^  serve $command " }
        }

        It 'shows the usage for "<Words>", and changes nothing' -ForEach @(
            foreach ($help in '--help', '-h') {
                foreach ($command in 'list', 'check', 'send', 'sent', 'backup', 'serve') { @{ Words = $command, $help } }
                foreach ($command in 'start', 'stop', 'token') { @{ Words = 'serve', $command, $help } }
                foreach ($command in 'get', 'set', 'note', 'generate', 'remove', 'reveal') { @{ Words = $command, 'made.key', $help } }
                @{ Words = 'set', 'made.key', 'made-up-value-2', $help }
                @{ Words = 'set', 'made.key', '--purpose', $help }
                @{ Words = 'backup', 'now', $help }
            }
        ) {
            Save 'made.key' 'made-up-value-1' 'a purpose'
            Mock Invoke-StrongboxBackup { throw 'called' }
            Mock New-StrongboxPageToken { throw 'called' }
            Mock Start-Process { throw 'called' }
            $result = Invoke-Here @Words
            $result.Thrown | Should -BeNullOrEmpty
            $result.Out | Should -Match '\Astrongbox <command>'
            $result.Err | Should -BeExactly ''
            Get-Stored 'made.key' | Should -BeExactly 'made-up-value-1'
            (Get-Record 'made.key').Purpose | Should -Be 'a purpose'
        }

        It 'leaves --help and -h to the program of run' {
            Mock Invoke-StrongboxRun { $global:StrongboxCliTest.Given = $Command; 0 }
            $null = Invoke-Here run prog --help -h
            $StrongboxCliTest.Given | Should -Be 'prog', '--help', '-h'
        }

        It 'shows the usage and exits 1 for a command it does not have' {
            $result = Invoke-Cli 'made-up-command'
            $result.Code | Should -Be 1
            $result.Out | Should -BeExactly ''
            $result.Err | Should -Match 'Unknown command: made-up-command\n\nstrongbox <command>'
        }

        It 'refuses words that <Command> does not take' -ForEach @('list', 'check', 'get', 'note', 'remove', 'reveal', 'send', 'sent' | ForEach-Object { @{ Command = $_ } }) {
            (Invoke-Here $Command a b c).Thrown | Should -Match "Usage: strongbox $Command"
            (Invoke-Here $Command --made-up).Thrown | Should -Match "Usage: strongbox $Command"
        }
    }
}
