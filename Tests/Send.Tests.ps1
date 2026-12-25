#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedPath = $env:PATH
    $script:savedClaude = $env:CLAUDECODE
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1') -Force

    # The stub writes each call to STUB_LOG: <n>.args with one argument a line, <n>.stdin, <n>.env with its
    # environment, and <n>.sent with the sent record as it was during the call. When STUB_FAIL is one of its
    # arguments it repeats its stdin on both outputs and exits 1.
    # Named ssh, it then runs the remote command in Git's sh, whose home is STUB_PI, and passes on the exit code. The sh
    # is dash, as on the Pi, and STUB_SHIMS holds programs it finds first. STUB_LINK changes this:
    #   offline  nothing runs
    #   cut      half of the input arrives, and then its end, while the remote shell runs on
    #   long     one byte more than the input arrives
    #   lost     everything arrives and runs, but the connection ends before the exit code is back
    $source = Join-Path $TestDrive 'stub.cs'
    Set-Content -LiteralPath $source -Value @'
using System;
using System.Collections;
using System.IO;
using System.Text;
static class Stub {
    static int Main(string[] args) {
        var log = Environment.GetEnvironmentVariable("STUB_LOG");
        var call = Path.Combine(log, (Directory.GetFiles(log, "*.args").Length + 1).ToString());
        File.WriteAllText(call + ".args", string.Join("\n", args));
        var held = new MemoryStream();
        Console.OpenStandardInput().CopyTo(held);
        File.WriteAllBytes(call + ".stdin", held.ToArray());
        var env = new StringBuilder();
        foreach (DictionaryEntry e in Environment.GetEnvironmentVariables()) { env.Append(e.Key + "=" + e.Value + "\n"); }
        File.WriteAllText(call + ".env", env.ToString());
        var sent = Path.Combine(Environment.GetEnvironmentVariable("STRONGBOX_HOME"), "sent");
        if (Directory.Exists(sent)) foreach (var file in Directory.GetFiles(sent, "*.json")) { File.Copy(file, call + ".sent"); }
        if (Path.GetFileNameWithoutExtension(Environment.GetCommandLineArgs()[0]) == "ssh") { return Ssh(args, held.ToArray()); }
        if (Array.IndexOf(args, Environment.GetEnvironmentVariable("STUB_FAIL")) < 0) { return 0; }
        var text = Encoding.UTF8.GetString(held.ToArray());
        Console.Out.Write("out " + text);
        Console.Error.Write("Unauthorized <" + text + ">. Please login with `railway login`\n");
        return 1;
    }
    static int Ssh(string[] args, byte[] input) {
        var link = Environment.GetEnvironmentVariable("STUB_LINK");
        if (link == "offline") {
            Console.Error.Write("ssh: connect to host example-host port 22: Connection timed out\n");
            return 255;
        }
        var at = 0;
        while (args[at].StartsWith("-")) { at += args[at] == "-o" ? 2 : 1; }
        var tools = Environment.GetEnvironmentVariable("STUB_UNIX");
        var start = new System.Diagnostics.ProcessStartInfo(Path.Combine(tools, "sh.exe"), "-c \"eval \\\"$STUB_COMMAND\\\"\"");
        start.UseShellExecute = false;
        start.RedirectStandardInput = true;
        start.EnvironmentVariables["STUB_COMMAND"] = string.Join(" ", args, at + 1, args.Length - at - 1);
        start.EnvironmentVariables["PATH"] = Environment.GetEnvironmentVariable("STUB_SHIMS") + ";" + tools;
        start.EnvironmentVariables["HOME"] = Environment.GetEnvironmentVariable("STUB_PI");
        using (var shell = System.Diagnostics.Process.Start(start)) {
            try {
                shell.StandardInput.BaseStream.Write(input, 0, link == "cut" ? input.Length / 2 : input.Length);
                if (link == "long") { shell.StandardInput.BaseStream.WriteByte(10); }
                shell.StandardInput.Close();
            } catch (IOException) { }
            shell.WaitForExit();
            return link == "lost" ? 255 : shell.ExitCode;
        }
    }
}
'@
    $script:tools = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'tools')).FullName
    $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $tools 'program.exe')" $source
    if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
    Set-Content -LiteralPath (Join-Path $tools 'railway.cmd') -Value "@ECHO off`r`n`"%~dp0program.exe`" %*"
    Copy-Item -LiteralPath (Join-Path $tools 'program.exe') -Destination (Join-Path $tools 'ssh.exe')
    $script:gitFolder = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source

    $root = $gitFolder
    while ($root -and -not (Test-Path -LiteralPath (Join-Path $root 'usr\bin\sh.exe'))) { $root = Split-Path $root }
    if (-not $root) { throw "Git's sh was not found above $gitFolder." }
    $script:unix = Join-Path $root 'usr\bin'
    # Windows does not keep a Unix mode, so these note in SHIM_LOG what sets it: the program, the umask, the size of the
    # last argument when it is a file, and the arguments. Then the real program runs.
    $script:shims = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'shims')).FullName
    [IO.File]::WriteAllText((Join-Path $shims 'sh'), "#!/usr/bin/dash`nexec /usr/bin/dash `"`$@`"`n")
    foreach ($name in 'chmod', 'mkdir', 'mktemp', 'mv') {
        [IO.File]::WriteAllText((Join-Path $shims $name), (@(
                    '#!/usr/bin/dash'
                    'for last; do :; done'
                    'size=-; [ ! -f "$last" ] || size=$(wc -c < "$last")'
                    "echo `"$name `$(umask) `$size `$*`" >> `"`$SHIM_LOG`""
                    "exec /usr/bin/$name `"`$@`""
                    '') -join "`n"))
    }
    # Git's sync cannot save a single file on Windows, so this one saves everything.
    [IO.File]::WriteAllText((Join-Path $shims 'sync'), "#!/usr/bin/dash`nexec /usr/bin/sync`n")

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function Save([string] $Name, [string] $Value) {
        InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value } { Save-StrongboxRecord -Name $N -Value $V }
    }
    function Set-ProjectFile([object[]] $Secrets, [string[]] $Listed, [hashtable] $Target = @{}, [hashtable] $Pi = @{}) {
        $api = @{ kind = 'railway'; project = 'made-up-id'; environment = 'production'; service = 'the api'; secrets = @($Listed) }
        foreach ($key in $Target.Keys) { $api[$key] = $Target[$key] }
        $ssh = @{ kind = 'ssh'; host = 'example-host'; path = 'example.env'; secrets = @() }
        foreach ($key in $Pi.Keys) { $ssh[$key] = $Pi[$key] }
        $file = @{
            secrets = @($Secrets)
            targets = @{
                api = $api
                pi  = $ssh
                pod = @{ kind = 'run'; secrets = @() }
            }
        }
        [IO.File]::WriteAllText((Join-Path $script:repo 'strongbox.json'), ($file | ConvertTo-Json -Depth 5))
    }
    # A new store, repo and call log for one test, with the repo as the current folder.
    function Enter-Case {
        $env:STRONGBOX_HOME = New-Folder
        $env:STUB_LOG = New-Folder
        $env:STUB_FAIL = $null
        $env:CLAUDECODE = $null
        $env:PATH = "$tools;$gitFolder"
        InModuleScope Strongbox { Initialize-StrongboxStore }
        $script:repo = New-Folder
        git init --quiet $repo
        git -C $repo remote add origin 'https://example.invalid/owner/repo.git'
        Push-Location -LiteralPath $repo

        Save 'first' 'made-up-1'
        Save 'second' 'made-up-2'
        Save 'third' 'made-up-3'
        Save 'unlisted' 'made-up-4'
        $script:declared = @(
            @{ name = 'first'; env = 'FIRST' }, @{ name = 'second'; env = 'SECOND' }
            @{ name = 'third'; env = 'THIRD' }, @{ name = 'unlisted'; env = 'UNLISTED' }
        )
    }
    function Get-Calls {
        $count = @(Get-ChildItem -LiteralPath $env:STUB_LOG -Filter '*.args').Count
        for ($i = 1; $i -le $count; $i++) {
            $path = Join-Path $env:STUB_LOG "$i"
            [pscustomobject]@{
                Arguments = [IO.File]::ReadAllText("$path.args") -split "`n"
                Stdin     = [IO.File]::ReadAllText("$path.stdin")
                Env       = [IO.File]::ReadAllText("$path.env")
                Sent      = @(([IO.File]::ReadAllText("$path.sent") | ConvertFrom-Json).secrets | ForEach-Object { "$($_.name)=$($_.state)" }) -join '; '
            }
        }
    }
    function Get-States { @(Get-StrongboxSentList | Sort-Object Name, State | ForEach-Object { "$($_.Name)=$($_.State)" }) -join '; ' }
    function Get-ThrownError([scriptblock] $Action) {
        try { $null = & $Action } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Enter-Send {
        InModuleScope Strongbox { Enter-StrongboxSendLock -Project 'owner/repo' -Target 'api' }
    }
    function Exit-Send($Lock) { InModuleScope Strongbox -Parameters @{ L = $Lock } { Exit-StrongboxLock -Lock $L } }
    function Assert-NothingSent {
        @(Get-Calls) | Should -HaveCount 0
        @(Get-StrongboxSentList) | Should -HaveCount 0
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
    $env:PATH = $savedPath
    $env:CLAUDECODE = $savedClaude
    $env:STUB_LOG = $null
    $env:STUB_FAIL = $null
    foreach ($name in 'LINK', 'PI', 'SHIMS', 'UNIX') { [Environment]::SetEnvironmentVariable("STUB_$name", $null) }
    $env:SHIM_LOG = $null
}

Describe 'Sending to Railway' {
    BeforeEach {
        Enter-Case
        Set-ProjectFile $declared 'FIRST', 'SECOND', 'THIRD'
    }
    AfterEach { Pop-Location }

    It 'sends only the listed secrets, by stdin, to the place in the file' {
        $said = Send-StrongboxSecret -Target api
        $calls = @(Get-Calls)
        $calls | Should -HaveCount 3
        $calls.Stdin | Should -BeExactly @('made-up-1', 'made-up-2', 'made-up-3')
        $names = 'FIRST', 'SECOND', 'THIRD'
        for ($i = 0; $i -lt 3; $i++) {
            $calls[$i].Arguments | Should -BeExactly @('variable', 'set', $names[$i], '--stdin', '--skip-deploys',
                '--project', 'made-up-id', '--environment', 'production', '--service', 'the api')
            $calls[$i].Env | Should -Not -Match 'made-up-\d'
        }
        Get-States | Should -BeExactly 'first=current; second=current; third=current'
        (Get-StrongboxSentList).Place | Select-Object -Unique | Should -BeExactly 'made-up-id/production/the api'
        "$said" | Should -Match 'FIRST, SECOND, THIRD.*redeploy'
        "$said" | Should -Not -Match 'made-up-\d'
    }

    It 'passes on a value with line breaks, quotes, spaces and other alphabets unchanged' {
        $value = " two`r`nlines `"q`" 'q' %PATH% & $([char]0xE9)$([char]0x4E2D)`n"
        Save 'first' $value
        Set-ProjectFile $declared 'FIRST'
        $null = Send-StrongboxSecret -Target api
        (Get-Calls).Stdin | Should -BeExactly $value
    }

    It 'records each secret as may hold before its call, and as sent after it' {
        $null = Send-StrongboxSecret -Target api
        (Get-Calls).Sent | Should -BeExactly @('first=may-hold', 'first=sent; second=may-hold', 'first=sent; second=sent; third=may-hold')
    }

    It 'stops at a failure on the second of three and names where each stands' {
        $env:STUB_FAIL = 'SECOND'
        $Error.Clear()
        $failure = Get-ThrownError { Send-StrongboxSecret -Target api }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendFailed(,|$)'
        $failure.Exception.Message | Should -Match 'Sent: FIRST\. May have been sent: SECOND\. Not sent: THIRD\.'
        @(Get-Calls) | Should -HaveCount 2
        Get-States | Should -BeExactly 'first=current; second=may hold'
        ($Error | Out-String) + ($Error | Format-List * -Force | Out-String) | Should -Not -Match 'made-up-\d'

        $env:STUB_FAIL = $null
        $null = Send-StrongboxSecret -Target api
        Get-States | Should -BeExactly 'first=current; second=current; third=current'
    }

    It 'gives the message of a signed-out CLI with the value masked' {
        $env:STUB_FAIL = 'FIRST'
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match ([regex]::Escape('Unauthorized <[masked]>. Please login with `railway login`'))
        $message | Should -Match 'Sent: none\. May have been sent: FIRST\. Not sent: SECOND, THIRD\.'
        $message | Should -Not -Match 'made-up-\d'
    }

    It 'does not claim a variable as sent when its record cannot be saved after the call' {
        Mock -ModuleName Strongbox Save-StrongboxSent { }
        Mock -ModuleName Strongbox Save-StrongboxSent { throw 'made-up fault' } -ParameterFilter { $State -eq 'sent' }
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match 'Sent: none\. May have been sent: FIRST\. Not sent: SECOND, THIRD\..*made-up fault'
        # The record is mocked away, so there is no copy of it to read with the call.
        @(Get-ChildItem -LiteralPath $env:STUB_LOG -Filter '*.args') | Should -HaveCount 1
    }

    It 'makes no call when its record cannot be saved before it' {
        Mock -ModuleName Strongbox Save-StrongboxSent { throw 'made-up fault' } -ParameterFilter { $State -eq 'may-hold' }
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match 'Sent: none\. May have been sent: none\. Not sent: FIRST, SECOND, THIRD\.'
        @(Get-Calls) | Should -HaveCount 0
    }

    It 'sends nothing when a listed secret is absent, and names each one' {
        $more = $declared + @(@{ name = 'absent-1'; env = 'ONE' }, @{ name = 'absent-2'; env = 'TWO' })
        Set-ProjectFile $more 'FIRST', 'ONE', 'TWO'
        $failure = Get-ThrownError { Send-StrongboxSecret -Target api }
        $failure.FullyQualifiedErrorId | Should -Match '^GetSecretNotFound(,|$)'
        foreach ($name in 'absent-1', 'absent-2') { $failure.Exception.Message | Should -Match $name }
        Assert-NothingSent
    }

    It 'sends nothing when a later secret cannot be read' {
        $path = InModuleScope Strongbox { Get-StrongboxRecordPath -Name 'third' -StoreHome (Get-StrongboxHome) }
        [IO.File]::WriteAllText($path, '{')
        (Get-ThrownError { Send-StrongboxSecret -Target api }).FullyQualifiedErrorId | Should -Match '^StrongboxRecordDamaged(,|$)'
        Assert-NothingSent
    }

    It 'sends nothing when the CLI is not installed' {
        $env:PATH = $gitFolder
        Get-ThrownError { Send-StrongboxSecret -Target api } | Should -Match 'npm install -g @railway/cli'
        Assert-NothingSent
    }

    It 'leaves out an optional secret that is absent, and says so' {
        Set-ProjectFile ($declared + @(@{ name = 'absent'; env = 'MAYBE'; optional = $true })) 'MAYBE', 'FIRST'
        "$(Send-StrongboxSecret -Target api)" | Should -Match 'MAYBE'
        (Get-Calls).Stdin | Should -BeExactly 'made-up-1'
        Get-States | Should -BeExactly 'first=current'
    }

    It 'records a secret under two names as sent only once both are set' {
        # The second name spells out the project, and both lead to one record.
        Save 'shared::owner/repo' 'made-up-5'
        Set-ProjectFile ($declared + @(@{ name = 'shared'; env = 'ONE' }, @{ name = 'SHARED::owner/repo'; env = 'TWO' })) 'ONE', 'FIRST', 'TWO'
        $env:STUB_FAIL = 'TWO'
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match 'Sent: ONE, FIRST\. May have been sent: TWO\. Not sent: none\.'
        Get-States | Should -BeExactly 'first=current; shared::owner/repo=may hold'

        $env:STUB_FAIL = $null
        $null = Send-StrongboxSecret -Target api
        Get-States | Should -BeExactly 'first=current; shared::owner/repo=current'
        (Get-Calls).Sent[-1] | Should -BeExactly 'first=sent; shared::owner/repo=may-hold'
    }

    It 'sends the project''s secret where a global one has the same name' {
        Save 'first::owner/repo' 'made-up-6'
        Set-ProjectFile $declared 'FIRST'
        $null = Send-StrongboxSecret -Target api
        (Get-Calls).Stdin | Should -BeExactly 'made-up-6'
        Get-States | Should -BeExactly 'first::owner/repo=current'
    }

    It 'is refused while another send to the target runs, and changes nothing' {
        $lock = Enter-Send
        try { $failure = Get-ThrownError { Send-StrongboxSecret -Target API } } finally { Exit-Send $lock }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendRunning(,|$)'
        Assert-NothingSent
    }

    It 'holds the target for the whole send, and gives it back after <Case>' -ForEach @(
        @{ Case = 'success'; Fail = $null }
        @{ Case = 'a failure'; Fail = 'SECOND' }
    ) {
        $env:STUB_FAIL = $Fail
        $script:refused = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Strongbox Save-StrongboxSent {
            $script:refused.Add((Get-ThrownError { Enter-Send }).FullyQualifiedErrorId)
        }
        try { $null = Send-StrongboxSecret -Target api } catch { }
        $refused | Should -HaveCount ($Fail ? 3 : 6)
        $refused | Should -Match '^StrongboxSendRunning(,|$)'
        Exit-Send (Enter-Send)
    }

    It 'sends nothing for a target that lists nothing' {
        Set-ProjectFile $declared @()
        "$(Send-StrongboxSecret -Target api)" | Should -Match 'Nothing was sent'
        Assert-NothingSent
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a target the file does not have'; Target = 'other'; Says = "no target 'other'" }
        @{ Case = 'no target'; Target = ''; Says = 'name a target' }
        @{ Case = 'a run target'; Target = 'pod'; Says = 'strongbox run' }
    ) {
        $failure = Get-ThrownError { Send-StrongboxSecret -Target $Target }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxTargetRefused(,|$)'
        $failure.Exception.Message | Should -Match $Says
        Assert-NothingSent
    }

    It 'sends nothing when a later call would be refused because <Case>' -ForEach @(
        @{ Case = 'the value is in an argument'; Value = 'the api'; Service = 'the api'; Says = 'contains text from its input' }
        @{ Case = 'the service has a character a .cmd cannot take'; Value = 'made-up-3'; Service = 'R&D'; Says = 'cannot safely pass' }
    ) {
        Save 'third' $Value
        Set-ProjectFile $declared 'FIRST', 'THIRD' @{ service = $Service }
        $named = $Value -eq $Service ? 'THIRD' : 'FIRST'
        $failure = Get-ThrownError { Send-StrongboxSecret -Target api }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendRefused(,|$)'
        $failure.Exception.Message | Should -Match "^Nothing was sent to target 'api': $named .*$Says"
        $failure.Exception.Message | Should -Not -Match 'the api|made-up-\d'
        Assert-NothingSent
    }

    It 'refuses a folder that a link takes into another repo' {
        $other = New-Folder
        git init --quiet $other
        git -C $other remote add origin 'https://example.invalid/owner/other.git'
        Save 'first::owner/other' 'made-up-7'
        $inside = (New-Item -ItemType Directory -Path (Join-Path $other 'inside')).FullName
        $link = Join-Path $repo 'link'
        $null = New-Item -ItemType Junction -Path $link -Target $inside
        Push-Location -LiteralPath $link
        try { $failure = Get-ThrownError { Send-StrongboxSecret -Target api } } finally { Pop-Location; [IO.Directory]::Delete($link) }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxTargetRefused(,|$)'
        $failure.Exception.Message | Should -Match 'a link into another repo'
        Assert-NothingSent
    }

    It 'refuses a folder without a project file' {
        [IO.File]::Delete((Join-Path $repo 'strongbox.json'))
        Get-ThrownError { Send-StrongboxSecret -Target api } | Should -Match 'no strongbox.json'
        Assert-NothingSent
    }
}

Describe 'Sending to a host over ssh' {
    BeforeEach {
        Enter-Case
        $env:STUB_LINK = $null
        $env:STUB_UNIX = $unix
        $env:STUB_SHIMS = $shims
        $env:STUB_PI = New-Folder
        $env:SHIM_LOG = Join-Path $env:STUB_LOG 'shims.txt'
        $script:sentFile = Join-Path $env:STUB_PI '.config/strongbox/example.env'
        function Set-Listed([string[]] $Listed, [hashtable] $More = @{}) {
            Set-ProjectFile $declared @() -Pi (@{ path = '.config/strongbox/example.env'; secrets = @($Listed) } + $More)
        }
        # Puts a stand-in for one of the host's programs before the real one, for this test only.
        function Set-HostProgram([string] $Name, [string] $Body) {
            $env:STUB_SHIMS = New-Folder
            Copy-Item -Path (Join-Path $shims '*') -Destination $env:STUB_SHIMS
            [IO.File]::WriteAllText((Join-Path $env:STUB_SHIMS $Name), "#!/usr/bin/dash`n$Body`n")
        }
        function Get-PiFiles { @(Get-ChildItem -LiteralPath $env:STUB_PI -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($env:STUB_PI, $_.FullName).Replace('\', '/') } | Sort-Object) }
        Set-Listed 'FIRST', 'SECOND'
    }
    AfterEach { Pop-Location }

    It 'sends the listed secrets as one file, by stdin only' {
        $said = Send-StrongboxSecret -Target pi
        [IO.File]::ReadAllText($sentFile) | Should -BeExactly "FIRST='made-up-1'`nSECOND='made-up-2'`n"
        Get-PiFiles | Should -BeExactly '.config/strongbox/example.env'
        $calls = @(Get-Calls)
        $calls | Should -HaveCount 1
        $calls[0].Arguments | Should -Contain 'BatchMode=yes'
        $calls[0].Arguments | Should -Contain 'example-host'
        "$($calls[0].Arguments) $($calls[0].Env) $said" | Should -Not -Match 'made-up-\d'
        $calls[0].Sent | Should -BeExactly 'first=may-hold; second=may-hold'
        Get-States | Should -BeExactly 'first=current; second=current'
        (Get-StrongboxSentList).Place | Select-Object -Unique | Should -BeExactly 'example-host:.config/strongbox/example.env'
        "$said" | Should -Match "Sent to target 'pi': FIRST, SECOND\."
    }

    It 'gives the file mode 0600 while it is still empty, inside a new 0700 folder' {
        $null = Send-StrongboxSecret -Target pi
        $log = [IO.File]::ReadAllLines($env:SHIM_LOG)
        $log | ForEach-Object { $_.Split(' ')[1] } | Select-Object -Unique | Should -BeExactly '0077'
        # mktemp -d makes its folder 0700 by itself.
        $log -match '^mktemp ' | Should -Match ' -d '
        $temporary = ($log -match '^mv ') -replace '^mv \S+ \S+ -f (\S+) \S+$', '$1'
        $temporary | Should -Match '/\.example\.env\.strongbox\.\w{6}/new$'
        $log -match '^chmod ' | Should -BeExactly "chmod 0077 0 600 $temporary"
        [array]::IndexOf($log, ($log -match '^chmod ')[0]) | Should -BeLessThan ([array]::IndexOf($log, ($log -match '^mv ')[0]))
    }

    It 'gives back the exact values when sh reads the file' {
        $value = " `$HOME ```"x`"`` \n \\ %PATH% # = `t! $([char]0xE9)$([char]0x4E2D) \"
        Save 'first' $value
        $null = Send-StrongboxSecret -Target pi
        $env:STUB_READ = $sentFile
        try {
            & (Join-Path $unix 'sh.exe') -c '. "$STUB_READ"; printf "%s|%s" "$FIRST" "$SECOND" > "$STUB_READ.out"'
        } finally { $env:STUB_READ = $null }
        [IO.File]::ReadAllText("$sentFile.out") | Should -BeExactly "$value|made-up-2"
    }

    It 'leaves the old file whole when the input ends early while the remote shell runs' {
        $null = Send-StrongboxSecret -Target pi
        $old = [IO.File]::ReadAllText($sentFile)
        Save 'first' 'made-up-8'
        $env:STUB_LINK = 'cut'
        $failure = Get-ThrownError { Send-StrongboxSecret -Target pi }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendFailed(,|$)'
        $failure.Exception.Message | Should -Match 'May have been sent: FIRST, SECOND\..*exit code 1\..*incomplete'
        [IO.File]::ReadAllText($sentFile) | Should -BeExactly $old
        Get-PiFiles | Should -BeExactly '.config/strongbox/example.env'
        Get-States | Should -BeExactly 'first=may hold; first=out of date; second=may hold'

        $env:STUB_LINK = $null
        $null = Send-StrongboxSecret -Target pi
        Get-States | Should -BeExactly 'first=current; second=current'
    }

    It 'keeps the old file and never says sent when <Case>' -ForEach @(
        @{ Case = 'the bytes of a cut-off input cannot be counted'; Link = 'cut'; Program = 'wc'; Body = 'exit 1'; Says = 'incomplete' }
        @{ Case = 'the count of a cut-off input is empty'; Link = 'cut'; Program = 'wc'; Body = 'exit 0'; Says = 'incomplete' }
        @{ Case = 'more arrives than was announced'; Link = 'long'; Says = 'incomplete' }
        @{ Case = 'no temporary folder is named'; Program = 'mktemp'; Body = 'exit 0'; Says = 'temporary folder' }
        @{ Case = 'the new file cannot be saved to disk'; Program = 'sync'; Body = '[ ! -f "$1" ]'; Says = 'saved to disk' }
        @{ Case = 'the new file cannot be moved'; Program = 'mv'; Body = 'exit 1'; Says = 'moved into place' }
    ) {
        $null = Send-StrongboxSecret -Target pi
        $old = [IO.File]::ReadAllText($sentFile)
        Save 'first' 'made-up-8'
        $env:STUB_LINK = $Link
        if ($Program) { Set-HostProgram $Program $Body }
        $failure = Get-ThrownError { Send-StrongboxSecret -Target pi }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendFailed(,|$)'
        $failure.Exception.Message | Should -Match "(?s)exit code 1\..*$Says"
        [IO.File]::ReadAllText($sentFile) | Should -BeExactly $old
        @(Get-ChildItem -LiteralPath (Split-Path $sentFile) -Force).Name | Should -BeExactly 'example.env'
        Get-States | Should -BeExactly 'first=may hold; first=out of date; second=may hold'
    }

    It 'says may hold when the move cannot be saved to disk' {
        Set-HostProgram 'sync' '[ ! -d "$1" ]'
        (Get-ThrownError { Send-StrongboxSecret -Target pi }).Exception.Message | Should -Match 'exit code 1\..*is in place'
        Get-PiFiles | Should -BeExactly '.config/strongbox/example.env'
        Get-States | Should -BeExactly 'first=may hold; second=may hold'
    }

    It 'keeps the old file when what a killed send left cannot be removed' {
        $null = Send-StrongboxSecret -Target pi
        $old = [IO.File]::ReadAllText($sentFile)
        $left = Join-Path (Split-Path $sentFile) '.example.env.strongbox.abc123'
        $null = [IO.Directory]::CreateDirectory($left)
        [IO.File]::WriteAllText((Join-Path $left 'new'), 'half')
        Save 'first' 'made-up-8'
        Set-HostProgram 'rm' 'exit 1'
        (Get-ThrownError { Send-StrongboxSecret -Target pi }).Exception.Message | Should -Match 'exit code 1\..*earlier send'
        [IO.File]::ReadAllText($sentFile) | Should -BeExactly $old
        Get-States | Should -BeExactly 'first=may hold; first=out of date; second=may hold'
    }

    It 'leaves the old file untouched when the host cannot be reached, and gives the reason' {
        $null = Send-StrongboxSecret -Target pi
        $old = [IO.File]::ReadAllText($sentFile)
        Save 'first' 'made-up-8'
        $env:STUB_LINK = 'offline'
        $Error.Clear()
        (Get-ThrownError { Send-StrongboxSecret -Target pi }).Exception.Message | Should -Match 'exit code 255\. ssh: connect to host .* timed out'
        ($Error | Out-String) + ($Error | Format-List * -Force | Out-String) | Should -Not -Match 'made-up-\d'
        [IO.File]::ReadAllText($sentFile) | Should -BeExactly $old
    }

    It 'says may hold when the connection is lost after the file was replaced' {
        $env:STUB_LINK = 'lost'
        (Get-ThrownError { Send-StrongboxSecret -Target pi }).Exception.Message | Should -Match 'May have been sent: FIRST, SECOND\.'
        [IO.File]::Exists($sentFile) | Should -BeTrue
        Get-States | Should -BeExactly 'first=may hold; second=may hold'
    }

    It 'removes a secret dropped from the target from the file and the record' {
        $null = Send-StrongboxSecret -Target pi
        Set-Listed 'SECOND'
        $null = Send-StrongboxSecret -Target pi
        (Get-Calls)[1].Sent | Should -BeExactly 'first=may-hold; second=may-hold'
        [IO.File]::ReadAllText($sentFile) | Should -BeExactly "SECOND='made-up-2'`n"
        Get-States | Should -BeExactly 'second=current'
    }

    It 'empties the file and the record when <Case>' -ForEach @(
        @{ Case = 'the target lists nothing'; Listed = @() }
        @{ Case = 'every listed secret is optional and absent'; Listed = @('MAYBE') }
    ) {
        $null = Send-StrongboxSecret -Target pi
        $script:declared += @{ name = 'absent'; env = 'MAYBE'; optional = $true }
        Set-Listed $Listed
        "$(Send-StrongboxSecret -Target pi)" | Should -Match "Target 'pi' has no secrets to receive, so its file was replaced with an empty one\."
        [IO.File]::ReadAllBytes($sentFile) | Should -HaveCount 0
        @(Get-StrongboxSentList) | Should -HaveCount 0
    }

    It 'keeps listing the copy at the old place after the host changes' {
        $null = Send-StrongboxSecret -Target pi
        Set-Listed 'FIRST' @{ host = 'other-host' }
        $null = Send-StrongboxSecret -Target pi
        @(Get-StrongboxSentList | ForEach-Object { "$($_.Name)@$($_.Place.Split(':')[0])" } | Sort-Object) |
            Should -BeExactly @('first@example-host', 'first@other-host', 'second@example-host')
    }

    It 'refuses a value with <Case> by name, and sends nothing' -ForEach @(
        @{ Case = 'a line feed'; Value = "made-up-8`nx" }
        @{ Case = 'a carriage return'; Value = "made-up-8`r" }
        @{ Case = 'a single quote'; Value = "made-up-8'x" }
        @{ Case = 'a zero byte'; Value = "made-up-8$([char]0)x" }
    ) {
        Save 'second' $Value
        $failure = Get-ThrownError { Send-StrongboxSecret -Target pi }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendRefused(,|$)'
        $failure.Exception.Message | Should -Match "^Nothing was sent to target 'pi': .*SECOND"
        $failure.Exception.Message | Should -Not -Match 'FIRST|made-up-\d'
        Assert-NothingSent
    }

    It 'sends nothing when <Case>' -ForEach @(
        @{ Case = 'the path names a folder'; Path = 'some/folder/'; Says = 'must end in a file name' }
        @{ Case = 'the path is the home itself'; Path = '.'; Says = 'must end in a file name' }
        @{ Case = 'the value is in an argument'; Path = 'example.env'; HostName = "FIRST='made-up-1'"; Says = 'contains text from its input' }
    ) {
        Set-ProjectFile $declared @() -Pi @{ host = $HostName ?? 'example-host'; path = $Path; secrets = @('FIRST') }
        $failure = Get-ThrownError { Send-StrongboxSecret -Target pi }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendRefused(,|$)'
        $failure.Exception.Message | Should -Match "^Nothing was sent to target 'pi': .*$Says"
        Assert-NothingSent
    }

    It 'sends nothing when ssh is not installed' {
        $env:PATH = $gitFolder
        Get-ThrownError { Send-StrongboxSecret -Target pi } | Should -Match 'OpenSSH Client'
        Assert-NothingSent
    }

    It 'does not put the file inside a folder that has its name' {
        $null = [IO.Directory]::CreateDirectory($sentFile)
        (Get-ThrownError { Send-StrongboxSecret -Target pi }).Exception.Message | Should -Match 'is a folder'
        Get-PiFiles | Should -HaveCount 0
    }

    It 'takes the path literally: <Path>' -ForEach @(
        @{ Path = 'plain.env' }
        @{ Path = 'a b/$(touch oops) `touch oops`;[x]/it''s & co.env' }
    ) {
        Set-ProjectFile $declared @() -Pi @{ path = $Path; secrets = @('FIRST') }
        $null = Send-StrongboxSecret -Target pi
        Get-PiFiles | Should -BeExactly $Path
    }

    It 'clears what a killed send to the same file left, and nothing else' {
        $folder = Split-Path $sentFile
        foreach ($name in '.example.env.strongbox.abc123', '.other.env.strongbox.abc123') {
            $null = [IO.Directory]::CreateDirectory((Join-Path $folder $name))
            [IO.File]::WriteAllText((Join-Path $folder $name 'new'), 'half')
        }
        $null = Send-StrongboxSecret -Target pi
        Get-PiFiles | Should -BeExactly @('.config/strongbox/.other.env.strongbox.abc123/new', '.config/strongbox/example.env')
    }

    It 'makes no call when its record cannot be saved before it' {
        Mock -ModuleName Strongbox Save-StrongboxSent { throw 'made-up fault' }
        (Get-ThrownError { Send-StrongboxSecret -Target pi }).Exception.Message | Should -Match 'May have been sent: none\. Not sent: FIRST, SECOND\..*made-up fault'
        @(Get-Calls) | Should -HaveCount 0
    }
}
