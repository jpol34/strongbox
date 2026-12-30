#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $moduleFile = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    $saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'PATH', 'XDG_RUNTIME_DIR', 'LD_LIBRARY_PATH', 'STUB_LOG', 'STUB_HOST', 'STUB_UNIX', 'STUB_SHIMS', 'STUB_RCLONE', 'STUB_FILE', 'STUB_RIVAL', 'RCLONE_CONFIG', 'RCLONE_CONFIG_BOX_REMOTE', 'HTTPS_PROXY') {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'strongbox-home'
    Import-Module $moduleFile -Force

    # Both stubs add a line '<ssh kind or rclone command>' to STUB_LOG/calls and all they were given to
    # STUB_LOG/seen. The first line of STUB_LOG/mode changes what they do:
    #   offline  ssh connects to nothing
    #   cut      a copy arrives without its second half
    #   twist    one byte of a copy arrives changed
    #   noise    the login of ssh prints something first
    #   refused  rclone prints its settings on stderr and fails
    #   expired  rclone says that the sign-in is over
    #   refresh  rclone saves a new token, leaves its old file and fails with the new token on stderr
    #   swap     the file here, STUB_FILE, becomes plain text once the program runs
    #   race     STUB_RIVAL appears at the host after rclone wrote the .sha256 file
    #   hang     rclone makes STUB_LOG/held and waits a minute
    # Otherwise ssh runs the command in the host's shell, whose home is STUB_HOST, and rclone is the real one.
    $stubs = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'stubs')).FullName
    $env:STUB_RCLONE = (Get-Command rclone -CommandType Application -ErrorAction Ignore | Select-Object -First 1).Source
    if ($IsWindows) {
        $source = Join-Path $TestDrive 'stub.cs'
        Set-Content -LiteralPath $source -Value @'
using System;
using System.Collections;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
static class Stub {
    static string log = Environment.GetEnvironmentVariable("STUB_LOG");
    static string host = Environment.GetEnvironmentVariable("STUB_HOST");
    static string mode = File.ReadAllText(Path.Combine(log, "mode")).Trim();
    static void Seen(string text) { File.AppendAllText(Path.Combine(log, "seen"), text + "\n"); }
    static byte[] Change(byte[] bytes) {
        if (mode == "cut") { return bytes.Take(bytes.Length / 2).ToArray(); }
        if (mode == "twist") { bytes[bytes.Length / 2] ^= 1; }
        return bytes;
    }
    static int Main(string[] args) {
        Seen(string.Join("\n", args));
        if (mode == "swap") { File.WriteAllText(Environment.GetEnvironmentVariable("STUB_FILE"), "plain text"); }
        foreach (DictionaryEntry one in Environment.GetEnvironmentVariables()) {
            var name = (string)one.Key;
            if (name.StartsWith("RCLONE_") || name == "LD_LIBRARY_PATH") { Seen("variable " + name); }
        }
        var self = Path.GetFileNameWithoutExtension(Process.GetCurrentProcess().MainModule.FileName);
        return self == "ssh" ? Ssh(args) : Rclone(args);
    }
    static int Ssh(string[] args) {
        var held = new MemoryStream();
        Console.OpenStandardInput().CopyTo(held);
        var input = held.ToArray();
        var at = 0;
        while (args[at].StartsWith("-")) { at += args[at] == "-o" ? 2 : 1; }
        var command = string.Join(" ", args, at + 1, args.Length - at - 1);
        var kind = command.Contains("mktemp") ? "put" : command.Contains("sha256sum") ? "get" : command.Contains("wc -c") ? "size" : "list";
        File.AppendAllText(Path.Combine(log, "calls"), kind + "\n");
        if (mode == "offline") {
            Console.Error.Write("ssh: connect to host example-host port 22: Connection timed out\n");
            return 255;
        }
        if (kind == "put") { input = Change(input); }
        if (mode == "noise") { Console.Out.Write("Welcome\nstrongbox-file is here\n"); Console.Out.Flush(); }
        var tools = Environment.GetEnvironmentVariable("STUB_UNIX");
        var start = new ProcessStartInfo(Path.Combine(tools, "dash.exe"), "-c \"eval \\\"$STUB_COMMAND\\\"\"");
        start.UseShellExecute = false;
        start.RedirectStandardInput = true;
        start.EnvironmentVariables["STUB_COMMAND"] = command;
        start.EnvironmentVariables["PATH"] = Environment.GetEnvironmentVariable("STUB_SHIMS") + ";" + tools;
        start.EnvironmentVariables["HOME"] = host;
        using (var shell = Process.Start(start)) {
            try { shell.StandardInput.BaseStream.Write(input, 0, input.Length); shell.StandardInput.Close(); } catch (IOException) { }
            shell.WaitForExit();
            return shell.ExitCode;
        }
    }
    static int Rclone(string[] args) {
        var config = args[Array.IndexOf(args, "--config") + 1];
        var settings = File.ReadAllText(config);
        Seen("settings " + settings.Length);
        var command = args.First(a => !a.StartsWith("-") && a != config);
        File.AppendAllText(Path.Combine(log, "calls"), command + "\n");
        switch (mode) {
            case "refused":
                Console.Error.Write("rejected: " + settings);
                return 1;
            case "expired":
                Console.Error.Write("CRITICAL: Failed to create file system: couldn't fetch token: invalid_grant: maybe token expired? - try refreshing with \"rclone config reconnect box:\"\n" + settings);
                return 1;
            case "refresh":
                File.Move(config, config + ".old123");
                File.WriteAllText(config, "[box]\ntype = drive\ntoken = {\"access_token\":\"made-up-refreshed\"}\n");
                Console.Error.Write("bad request with made-up-refreshed in it");
                return 1;
            case "hang":
                File.WriteAllText(Path.Combine(log, "held"), "" + Process.GetCurrentProcess().Id);
                Thread.Sleep(60000);
                return 1;
        }
        var line = string.Join(" ", args.Select(a => "\"" + a + "\""));
        var start = new ProcessStartInfo(Environment.GetEnvironmentVariable("STUB_RCLONE"), line);
        start.UseShellExecute = false;
        int code;
        using (var real = Process.Start(start)) { real.WaitForExit(); code = real.ExitCode; }
        if (command == "rcat" && (mode == "cut" || mode == "twist")) {
            foreach (var part in Directory.GetFiles(host, "*.part", SearchOption.AllDirectories)) { File.WriteAllBytes(part, Change(File.ReadAllBytes(part))); }
        }
        if (mode == "race" && args.Last().EndsWith(".sha256")) { File.WriteAllText(Path.Combine(host, Environment.GetEnvironmentVariable("STUB_RIVAL")), "kept"); }
        return code;
    }
}
'@
        $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $stubs 'ssh.exe')" $source
        if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
        Copy-Item -LiteralPath (Join-Path $stubs 'ssh.exe') -Destination (Join-Path $stubs 'rclone.exe')

        $root = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
        while ($root -and -not (Test-Path -LiteralPath (Join-Path $root 'usr\bin\dash.exe'))) { $root = Split-Path $root }
        if (-not $root) { throw "Git's dash was not found." }
        $env:STUB_UNIX = Join-Path $root 'usr\bin'
        $env:STUB_SHIMS = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'shims')).FullName
        # Git's sync cannot save a single file on Windows, so this one does nothing.
        Copy-Item -LiteralPath (Join-Path $env:STUB_UNIX 'dash.exe') -Destination (Join-Path $env:STUB_SHIMS 'sh.exe')
        Copy-Item -LiteralPath (Join-Path $env:STUB_UNIX 'true.exe') -Destination (Join-Path $env:STUB_SHIMS 'sync.exe')
    } else {
        $start = @'
#!/bin/sh
PATH=/usr/bin:/bin
mode=$(cat "$STUB_LOG/mode")
printf '%s\n' "$@" >>"$STUB_LOG/seen"
env | sed -n 's/^\(RCLONE_[^=]*\|LD_LIBRARY_PATH\)=.*/variable \1/p' >>"$STUB_LOG/seen"
[ "$mode" != swap ] || printf 'plain text' >"$STUB_FILE"
change() {
    size=$(wc -c <"$1")
    case $mode in
        cut) truncate -s $((size / 2)) "$1" ;;
        twist) printf '\n' | dd of="$1" bs=1 seek=3 conv=notrunc 2>/dev/null ;;
    esac
}
'@
        $ssh = @'
while [ "${1#-}" != "$1" ]; do [ "$1" = -o ] && shift; shift; done
shift
case "$*" in *mktemp*) kind=put ;; *sha256sum*) kind=get ;; *"wc -c"*) kind=size ;; *) kind=list ;; esac
echo $kind >>"$STUB_LOG/calls"
cat >"$STUB_LOG/input"
if [ "$mode" = offline ]; then echo 'ssh: connect to host example-host port 22: Connection timed out' >&2; exit 255; fi
[ $kind != put ] || change "$STUB_LOG/input"
[ "$mode" != noise ] || printf 'Welcome\nstrongbox-file is here\n'
PATH=${STUB_SHIMS:+$STUB_SHIMS:}$PATH HOME=$STUB_HOST exec sh -c "$*" <"$STUB_LOG/input"
'@
        $rclone = @'
config=$2
command=$4
echo "settings $(wc -c <"$config")" >>"$STUB_LOG/seen"
echo "$command" >>"$STUB_LOG/calls"
case $mode in
    refused) { printf 'rejected: '; cat "$config"; } >&2; exit 1 ;;
    expired) { echo "couldn't fetch token: invalid_grant: maybe token expired? - try refreshing with \"rclone config reconnect box:\""; cat "$config"; } >&2; exit 1 ;;
    refresh)
        mv "$config" "$config.old123"
        printf '[box]\ntype = drive\ntoken = {"access_token":"made-up-refreshed"}\n' >"$config"
        echo 'bad request with made-up-refreshed in it' >&2; exit 1 ;;
    hang) printf %s $$ >"$STUB_LOG/held"; exec sleep 60 ;;
esac
"$STUB_RCLONE" "$@"
code=$?
if [ "$command" = rcat ]; then
    find "$STUB_HOST" -name '*.part' | while read -r part; do change "$part"; done
fi
case "$mode $*" in race*.sha256) printf kept >"$STUB_HOST/$STUB_RIVAL" ;; esac
exit $code
'@
        foreach ($tool in @{ ssh = $ssh; rclone = $rclone }.GetEnumerator()) {
            $file = Join-Path $stubs $tool.Key
            [System.IO.File]::WriteAllText($file, "$start`n$($tool.Value)`n".Replace("`r", ''))
            & chmod 755 $file
        }
    }
    # Only the stubs are on the PATH, so that no test can reach a real ssh.
    $env:PATH = $stubs

    function Invoke-Private {
        param([string] $Command, [hashtable] $With = @{})
        InModuleScope Strongbox -Parameters @{ Command = $Command; With = $With } { param($Command, $With) & $Command @With }
    }
    function Copy-ToPlace { param($Place, $Path) Invoke-Private Copy-StrongboxToPlace @{ Place = $Place; Path = $Path } }
    function Read-FromPlace { param($Place, $Name) , (Invoke-Private Read-StrongboxFromPlace @{ Place = $Place; Name = $Name }) }
    function Get-List { param($Place) @(Invoke-Private Get-StrongboxPlaceList @{ Place = $Place }) }
    function New-Place {
        param([string] $Kind, [string] $Direction = 'send', [string] $Folder = "my backups/it's", [string] $Id = "$Kind-1")
        [pscustomobject]@{ id = $Id; kind = $Kind; target = $Kind -eq 'ssh' ? 'example-host' : 'box'; folder = $Folder; direction = $Direction }
    }
    function Save-Place {
        param([object[]] $Places)
        InModuleScope Strongbox -Parameters @{ Places = $Places } {
            param($Places)
            Update-StrongboxBackupConfig -Edit { param($config) $config.places = @($Places); $config }
        }
    }
    function New-Backup {
        param([string] $Name)
        $bytes = [byte[]]::new(5000)
        [System.Random]::Shared.NextBytes($bytes)
        $file = Join-Path $files $Name
        [System.IO.File]::WriteAllBytes($file, [System.Text.Encoding]::ASCII.GetBytes("age-encryption.org/v1`n") + $bytes)
        $file
    }
    function Get-Sum { param([string] $Path) (Get-FileHash -LiteralPath $Path).Hash.ToLowerInvariant() }
    function Get-SumOf { param([byte[]] $Bytes) [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant() }
    function Set-Mode { param([string] $Mode) Set-Content -LiteralPath (Join-Path $env:STUB_LOG 'mode') -Value $Mode }
    function Get-Log {
        param([string] $Name)
        $file = Join-Path $env:STUB_LOG $Name
        if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file }
    }
    function Get-AtHost {
        param([string] $Folder = "my backups/it's")
        $path = Join-Path $env:STUB_HOST $Folder
        if (Test-Path -LiteralPath $path) { @(Get-ChildItem -LiteralPath $path -Force | Sort-Object Name).Name }
    }
    function Get-Failure {
        param([scriptblock] $Do)
        $failure = $Do | Should -Throw -PassThru
        [pscustomobject]@{ Id = $failure.FullyQualifiedErrorId -replace ',.*'; Text = $failure.Exception.Message -replace '\s+', ' '; Record = $failure }
    }
    function Get-RunFolder {
        Get-ChildItem -LiteralPath $env:STRONGBOX_HOME, $env:XDG_RUNTIME_DIR -Directory -Force | Where-Object Name -Like 'strongbox-rclone-*'
    }
    function Test-RealRclone {
        if ($env:STUB_RCLONE) { return $true }
        Set-ItResult -Skipped -Because 'rclone is not installed here'
        $false
    }
    function Save-Settings {
        param([string] $Text)
        Invoke-Private Save-StrongboxLocalSecret @{ Name = 'rclone-config'; Bytes = [System.Text.Encoding]::UTF8.GetBytes($Text) }
    }

    # Each group runs this before each test, in the scope of the test.
    $newCase = {
        $caseFolder = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
        $files, $env:STUB_LOG, $env:STUB_HOST, $env:XDG_RUNTIME_DIR = 'files', 'log', 'host', 'run' | ForEach-Object {
            (New-Item -ItemType Directory -Path (Join-Path $caseFolder $_)).FullName
        }
        $env:STRONGBOX_HOME = Join-Path $caseFolder 'home'
        Set-Mode 'normal'
        $token = "made-up-$([guid]::NewGuid().ToString('N'))"
        $settings = @(
            '[box]', 'type = alias', "remote = $($env:STUB_HOST.Replace('\', '/'))", ''
            '[other]', 'type = drive', 'client_id = made-up-client', "client_secret = $token-secret"
            "token = {`"access_token`":`"$token-access`",`"token_type`":`"Bearer`",`"refresh_token`":`"$token-refresh`",`"expiry`":`"2026-01-02T03:04:05Z`"}", ''
        ) -join "`n"
        Save-Settings $settings
    }
}

AfterAll {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
}

Describe 'A backup place of kind <Kind>' -ForEach @{ Kind = 'ssh' }, @{ Kind = 'rclone' } {
    BeforeEach {
        . $newCase
        if ($Kind -eq 'rclone' -and -not (Test-RealRclone)) { return }
        $place = New-Place $Kind
    }

    It 'takes, lists and gives back backups of all three name forms' {
        $names = 'strongbox-20260102T0304050000000Z.age', 'syncdb-20260102T0304050000000Z.tar.age', 'vaultwarden-20260102T0304050000000Z.tar.age'
        Get-List $place | Should -BeNullOrEmpty
        foreach ($name in $names[2, 0, 1]) { Copy-ToPlace $place (New-Backup $name) }
        foreach ($other in 'notes.txt', 'strongbox-1.age.tmp', 'vaultwarden-1.age', 'other-1.age') {
            Set-Content -LiteralPath (Join-Path $env:STUB_HOST $place.folder $other) -Value 'x'
        }

        Get-List $place | Should -BeExactly $names
        foreach ($name in $names) {
            $sum = Get-Sum (Join-Path $files $name)
            Get-SumOf (Read-FromPlace $place $name) | Should -BeExactly $sum
            [System.Text.Encoding]::UTF8.GetString((Read-FromPlace $place "$name.sha256")) | Should -BeExactly "$sum  $name`n"
        }
        (Get-AtHost).Count | Should -Be 10
    }

    It 'keeps no copy that arrived <Case>, and takes the next one' -ForEach @{ Case = 'cut off'; Mode = 'cut' }, @{ Case = 'changed'; Mode = 'twist' } {
        $file = New-Backup 'strongbox-1.age'
        Copy-ToPlace $place (New-Backup 'strongbox-0.age')
        Set-Mode $Mode
        $failure = Get-Failure { Copy-ToPlace $place $file }
        $failure.Id | Should -BeExactly 'StrongboxPlaceFailed'
        $failure.Text | Should -Match 'arrived .*incomplete or changed'
        Get-List $place | Should -BeExactly 'strongbox-0.age'
        Get-AtHost | Should -BeExactly 'strongbox-0.age', 'strongbox-0.age.sha256'

        Set-Mode 'normal'
        Copy-ToPlace $place $file
        Get-List $place | Should -BeExactly 'strongbox-0.age', 'strongbox-1.age'
    }

    It 'compares a copy that is there again and puts its .sha256 file back' {
        $file = New-Backup 'strongbox-1.age'
        Copy-ToPlace $place $file
        Remove-Item -LiteralPath (Join-Path $env:STUB_HOST $place.folder 'strongbox-1.age.sha256')
        Copy-ToPlace $place $file
        Get-AtHost | Should -BeExactly 'strongbox-1.age', 'strongbox-1.age.sha256'
    }

    It 'never replaces another file of the same name' {
        $file = New-Backup 'strongbox-1.age'
        Copy-ToPlace $place $file
        $there = Join-Path $env:STUB_HOST $place.folder 'strongbox-1.age'
        Set-Content -LiteralPath $there -Value 'kept'
        (Get-Failure { Copy-ToPlace $place $file }).Text | Should -Match 'was not replaced'
        Get-Content -LiteralPath $there | Should -BeExactly 'kept'
    }

    It 'never replaces another file that appears just before the move' {
        $env:STUB_RIVAL = "$($place.folder)/strongbox-1.age"
        $shims = $env:STUB_SHIMS
        if ($Kind -eq 'ssh') {
            # The second file that the host saves to disk is the .sha256 file, right before the moves.
            $race = (New-Item -ItemType Directory -Path (Join-Path $caseFolder 'race')).FullName
            $file = Join-Path $race 'sync'
            [System.IO.File]::WriteAllText($file, "#!/bin/sh`necho x >>`"`$STUB_LOG/syncs`"`n[ `$(wc -l <`"`$STUB_LOG/syncs`") -ne 2 ] || printf kept >`"`$HOME/`$STUB_RIVAL`"`n")
            if (-not $IsWindows) { & /bin/chmod 755 $file }
            $env:STUB_SHIMS = @($race, $shims).Where({ $_ }) -join [System.IO.Path]::PathSeparator
        }
        Set-Mode 'race'
        try { $failure = Get-Failure { Copy-ToPlace $place (New-Backup 'strongbox-1.age') } } finally { $env:STUB_SHIMS = $shims }
        $failure.Id | Should -BeExactly 'StrongboxPlaceFailed'
        Get-Content -LiteralPath (Join-Path $env:STUB_HOST $env:STUB_RIVAL) | Should -BeExactly 'kept'
        Get-AtHost | Should -BeExactly 'strongbox-1.age', 'strongbox-1.age.sha256'
    }

    It 'gets the bytes that were checked when the file here is swapped meanwhile' {
        $env:STUB_FILE = New-Backup 'strongbox-1.age'
        $sum = Get-Sum $env:STUB_FILE
        Set-Mode 'swap'
        Copy-ToPlace $place $env:STUB_FILE
        Get-Content -LiteralPath $env:STUB_FILE | Should -BeExactly 'plain text'
        Get-Sum (Join-Path $env:STUB_HOST $place.folder 'strongbox-1.age') | Should -BeExactly $sum
        Get-AtHost | Should -BeExactly 'strongbox-1.age', 'strongbox-1.age.sha256'
    }

    It 'removes what a killed copy of the same file left' {
        $file = New-Backup 'strongbox-1.age'
        $folder = (New-Item -ItemType Directory -Path (Join-Path $env:STUB_HOST $place.folder)).FullName
        $left = $Kind -eq 'ssh' ? '.strongbox-1.age.aB3xYz' : ".strongbox-1.age.$('0a' * 16).part"
        foreach ($name in $left, '.strongbox-2.age.other') { Set-Content -LiteralPath (Join-Path $folder $name) -Value 'half' }
        Get-List $place | Should -BeNullOrEmpty
        Copy-ToPlace $place $file
        Get-AtHost | Should -BeExactly '.strongbox-2.age.other', 'strongbox-1.age', 'strongbox-1.age.sha256'
    }

    It 'tells the size of a backup' {
        $file = New-Backup 'strongbox-1.age'
        Copy-ToPlace $place $file
        if ($Kind -eq 'ssh') { Set-Mode 'noise' }
        $size = Invoke-Private Get-StrongboxPlaceFileSize @{ Place = $place; Name = 'strongbox-1.age' }
        $size | Should -BeOfType [long]
        $size | Should -Be ([System.IO.FileInfo]::new($file).Length)
        { Invoke-Private Get-StrongboxPlaceFileSize @{ Place = $place; Name = 'strongbox-2.age' } } | Should -Throw
        (Get-Failure { Invoke-Private Get-StrongboxPlaceFileSize @{ Place = $place; Name = 'notes.txt' } }).Id | Should -BeExactly 'StrongboxFileRefused'
    }

    It 'says that a backup is not there' {
        Copy-ToPlace $place (New-Backup 'strongbox-1.age')
        (Get-Failure { Read-FromPlace $place 'strongbox-2.age' }).Id | Should -BeExactly 'StrongboxPlaceFailed'
    }

    It 'is read and never written when it is for fetching only' {
        Copy-ToPlace $place (New-Backup 'strongbox-1.age')
        $fetch = New-Place $Kind -Direction fetch
        Remove-Item -LiteralPath (Join-Path $env:STUB_LOG 'calls')
        (Get-Failure { Copy-ToPlace $fetch (New-Backup 'strongbox-2.age') }).Id | Should -BeExactly 'StrongboxPlaceReadOnly'
        Get-Log 'calls' | Should -BeNullOrEmpty
        Get-List $fetch | Should -BeExactly 'strongbox-1.age'
        (Read-FromPlace $fetch 'strongbox-1.age').Length | Should -BeGreaterThan 5000
    }
}

Describe 'A place' {
    BeforeEach { . $newCase }

    It 'is used without the library path of this process' {
        $env:LD_LIBRARY_PATH = $files
        try {
            $null = Get-List (New-Place ssh)
            Set-Mode 'refused'
            { Get-List (New-Place rclone) } | Should -Throw
        } finally { $env:LD_LIBRARY_PATH = $saved.LD_LIBRARY_PATH }
        Get-Log 'calls' | Should -BeExactly 'list', 'lsf'
        Get-Log 'seen' | Should -Not -Contain 'variable LD_LIBRARY_PATH'
    }

    It 'over ssh takes a file that holds a text of the command' {
        $file = New-Backup 'strongbox-1.age'
        [System.IO.File]::AppendAllText($file, "`nsh -c`numask 077`n")
        Copy-ToPlace (New-Place ssh) $file
        Get-List (New-Place ssh) | Should -BeExactly 'strongbox-1.age'
    }

    It 'over ssh may greet at login' {
        $file = New-Backup 'strongbox-1.age'
        Set-Mode 'noise'
        Copy-ToPlace (New-Place ssh) $file
        Get-List (New-Place ssh) | Should -BeExactly 'strongbox-1.age'
        Get-SumOf (Read-FromPlace (New-Place ssh) 'strongbox-1.age') | Should -BeExactly (Get-Sum $file)
    }

    It 'over ssh takes a known host key only, in every call' {
        Copy-ToPlace (New-Place ssh) (New-Backup 'strongbox-1.age')
        $null = Get-List (New-Place ssh)
        $null = Read-FromPlace (New-Place ssh) 'strongbox-1.age'
        $null = Invoke-Private Get-StrongboxPlaceFileSize @{ Place = New-Place ssh; Name = 'strongbox-1.age' }
        $calls = @(Get-Log 'calls')
        $calls | Should -BeExactly 'put', 'list', 'get', 'size'
        $seen = @(Get-Log 'seen')
        foreach ($option in 'BatchMode=yes', 'StrictHostKeyChecking=yes', 'UpdateHostKeys=no', 'ClearAllForwardings=yes', 'ForwardAgent=no') {
            @($seen -ceq $option) | Should -HaveCount $calls.Count -Because $option
        }
        @($seen -like 'StrictHostKeyChecking=*') | Should -HaveCount $calls.Count
    }

    It 'gives only files with the name of a backup, not <_>' -ForEach '../strongbox-1.age', 'strongbox-1.age/../x', 'notes.txt', "strongbox-1.age`n", 'strongbox-$(x).age' {
        $name = $_
        (Get-Failure { Read-FromPlace (New-Place ssh) $name }).Id | Should -BeExactly 'StrongboxFileRefused'
        Get-Log 'calls' | Should -BeNullOrEmpty
    }
}

Describe 'Send-StrongboxBackupFile' {
    BeforeEach { . $newCase }

    It 'refuses <Case> and starts nothing' -ForEach @(
        @{ Case = 'a plain file'; Name = 'strongbox-1.age'; Text = 'plain text' }
        @{ Case = 'an empty file'; Name = 'syncdb-1.tar.age'; Text = '' }
        @{ Case = 'a file with another name'; Name = 'export.age'; Text = "age-encryption.org/v1`nx" }
        @{ Case = 'an unfinished backup'; Name = 'strongbox-1.age.0a.tmp'; Text = "age-encryption.org/v1`nx" }
        @{ Case = 'a missing file'; Name = 'strongbox-1.age'; Text = $null }
    ) {
        Save-Place (New-Place ssh), (New-Place rclone)
        $file = Join-Path $files $Name
        if ($null -ne $Text) { [System.IO.File]::WriteAllText($file, $Text) }
        (Get-Failure { Send-StrongboxBackupFile -Path $file }).Id | Should -BeExactly 'StrongboxFileRefused'
        foreach ($place in (New-Place ssh), (New-Place rclone)) {
            (Get-Failure { Copy-ToPlace $place $file }).Id | Should -BeExactly 'StrongboxFileRefused'
        }
        Get-Log 'calls' | Should -BeNullOrEmpty
    }

    It 'copies to every place but one for fetching only' {
        if (-not (Test-RealRclone)) { return }
        Save-Place (New-Place ssh -Folder 'a'), (New-Place ssh -Folder 'b' -Direction fetch), (New-Place rclone -Folder 'c')
        Push-Location $files
        try {
            $null = New-Backup 'vaultwarden-1.tar.age'
            Send-StrongboxBackupFile -Path 'vaultwarden-1.tar.age' | Should -BeNullOrEmpty
        } finally { Pop-Location }
        Get-AtHost 'a' | Should -BeExactly 'vaultwarden-1.tar.age', 'vaultwarden-1.tar.age.sha256'
        Get-AtHost 'b' | Should -BeNullOrEmpty
        Get-AtHost 'c' | Should -BeExactly 'vaultwarden-1.tar.age', 'vaultwarden-1.tar.age.sha256'
    }

    It 'gives the file to the others when a place fails, and names that place' {
        if (-not (Test-RealRclone)) { return }
        Save-Place (New-Place ssh -Folder 'a'), (New-Place rclone -Folder 'c')
        $file = New-Backup 'strongbox-1.age'
        Set-Mode 'offline'
        $failure = Get-Failure { Send-StrongboxBackupFile -Path $file }
        $failure.Id | Should -BeExactly 'StrongboxPlaceFailed'
        $failure.Text | Should -Match "ssh place 'example-host:a'.*timed out"
        Get-AtHost 'c' | Should -Contain 'strongbox-1.age'

        Set-Mode 'normal'
        Send-StrongboxBackupFile -Path $file
        Get-AtHost 'a' | Should -Contain 'strongbox-1.age'
    }

    It 'names every place that fails' {
        Save-Place (New-Place ssh -Folder 'a'), (New-Place ssh -Folder 'b')
        $file = New-Backup 'strongbox-1.age'
        Set-Mode 'offline'
        (Get-Failure { Send-StrongboxBackupFile -Path $file }).Text | Should -Match "'example-host:a'.*'example-host:b'"
    }

    It 'fails when there is <Case>' -ForEach @{ Case = 'no place'; Fetch = $false }, @{ Case = 'only a place for fetching'; Fetch = $true } {
        if ($Fetch) { Save-Place (New-Place ssh -Direction fetch) }
        $file = New-Backup 'strongbox-1.age'
        (Get-Failure { Send-StrongboxBackupFile -Path $file }).Id | Should -BeExactly 'StrongboxPlaceAbsent'
        Get-Log 'calls' | Should -BeNullOrEmpty
    }
}

Describe 'The settings of rclone' {
    BeforeEach { . $newCase }

    It 'reach rclone in its file only, which is gone after the call' {
        if (-not (Test-RealRclone)) { return }
        Save-Place (New-Place rclone)
        Send-StrongboxBackupFile -Path (New-Backup 'strongbox-1.age')
        Get-Log 'seen' | Should -Contain "settings $($settings.Length)"
        Get-Log 'seen' | Select-String -SimpleMatch $token, 'made-up-client' | Should -BeNullOrEmpty
        foreach ($file in Get-ChildItem -LiteralPath $env:STRONGBOX_HOME, $env:STUB_HOST -Recurse -File -Force) {
            if ($file.Extension -eq '.plain') { continue }
            [System.IO.File]::ReadAllText($file.FullName) | Should -Not -Match $token -Because $file.Name
        }
        Get-RunFolder | Should -BeNullOrEmpty
    }

    It 'are not in the error when rclone repeats them, and their file is gone' {
        Set-Mode 'refused'
        $failure = Get-Failure { Get-List (New-Place rclone) }
        $failure.Id | Should -BeExactly 'StrongboxPlaceFailed'
        $failure.Text | Should -Match 'exit code 1.*rejected: .*type = alias.*\[masked\]'
        $failure.Record | Out-String | Should -Not -Match "$token|made-up-client"
        Get-RunFolder | Should -BeNullOrEmpty
    }

    It 'stay as they were given when rclone saves a new token, which is in no error' {
        Set-Mode 'refresh'
        (Get-Failure { Get-List (New-Place rclone) }).Text | Should -Match 'bad request with \[masked\] in it'
        [System.Text.Encoding]::UTF8.GetString((Invoke-Private Read-StrongboxLocalSecret @{ Name = 'rclone-config' })) | Should -BeExactly $settings
        Get-RunFolder | Should -BeNullOrEmpty
    }

    It 'are gone from the disk when the call is stopped' {
        Set-Mode 'hang'
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript({
                param($Module, $Place)
                Import-Module $Module
                & (Get-Module Strongbox) { param($Place) Get-StrongboxPlaceList -Place $Place } $Place
            }).AddArgument($moduleFile).AddArgument((New-Place rclone))
            $running = $shell.BeginInvoke()
            $held = Join-Path $env:STUB_LOG 'held'
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not (Get-Content -LiteralPath $held -ErrorAction Ignore) -and $clock.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 50 }
            $stubId = [int](Get-Content -LiteralPath $held)
            Get-RunFolder | Should -HaveCount 1
            $shell.Stop()
            $running.IsCompleted | Should -BeTrue
        } finally { $shell.Dispose() }
        Get-RunFolder | Should -BeNullOrEmpty
        Get-Process -Id $stubId -ErrorAction Ignore | Should -BeNullOrEmpty
    }

    It 'that a killed process left are removed by the next call, and those of a running one stay' {
        $base = $IsWindows ? $env:STRONGBOX_HOME : $env:XDG_RUNTIME_DIR
        # No process has this number: Windows gives multiples of four, Linux none above 4194304.
        foreach ($id in 999999999, $PID) {
            $left = New-Item -ItemType Directory -Path (Join-Path $base "strongbox-rclone-$id-left")
            Set-Content -LiteralPath (Join-Path $left.FullName 'rclone.conf') -Value $settings
        }
        Set-Mode 'refused'
        { Get-List (New-Place rclone) } | Should -Throw
        (Get-RunFolder).Name | Should -BeExactly "strongbox-rclone-$PID-left"
    }

    It 'are the only ones that rclone sees' {
        if (-not (Test-RealRclone)) { return }
        $elsewhere = (New-Item -ItemType Directory -Path (Join-Path $caseFolder 'elsewhere')).FullName
        $env:RCLONE_CONFIG = Join-Path $elsewhere 'rclone.conf'
        $env:RCLONE_CONFIG_BOX_REMOTE = $elsewhere
        try { Copy-ToPlace (New-Place rclone) (New-Backup 'strongbox-1.age') }
        finally { $env:RCLONE_CONFIG = $env:RCLONE_CONFIG_BOX_REMOTE = $null }
        Get-ChildItem -LiteralPath $elsewhere | Should -BeNullOrEmpty
        Get-AtHost | Should -Contain 'strongbox-1.age'
        Get-Log 'seen' | Select-String 'variable RCLONE_' | Should -BeNullOrEmpty
    }

    It 'must name the remote of a place before rclone starts' {
        $place = New-Place rclone
        $place.target = 'bxo'
        $file = New-Backup 'strongbox-1.age'
        foreach ($do in { Get-List $place }, { Copy-ToPlace $place $file }, { Read-FromPlace $place 'strongbox-1.age' }) {
            $failure = Get-Failure $do
            $failure.Id | Should -BeExactly 'StrongboxPlaceRefused'
            $failure.Text | Should -Match "no remote named 'bxo'"
        }
        Get-Log 'calls' | Should -BeNullOrEmpty
    }

    It 'are asked for when there are none' {
        Remove-Item -LiteralPath (Join-Path $env:STRONGBOX_HOME 'local') -Recurse
        (Get-Failure { Get-List (New-Place rclone) }).Text | Should -Match 'no settings for rclone'
        Get-Log 'calls' | Should -BeNullOrEmpty
    }

    It 'with a sign-in that is over give a message of its own' {
        Set-Mode 'expired'
        Save-Place (New-Place rclone)
        $file = New-Backup 'strongbox-1.age'
        $failure = Get-Failure { Send-StrongboxBackupFile -Path $file }
        $failure.Id | Should -BeExactly 'StrongboxSignInExpired'
        $failure.Text | Should -Match 'sign in to Google Drive again'
        $failure.Text | Should -Not -Match $token
        Get-Log 'calls' | Should -BeExactly 'lsf'
    }

    It 'with a sign-in that is over are recognised from what the real rclone says' {
        if (-not (Test-RealRclone)) { return }
        # Stands in for Google's sign-in service. The proxy leads nowhere, so that nothing else is reached.
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $service = Start-ThreadJob -ArgumentList $listener {
            param($listener)
            while ($true) {
                $client = $listener.AcceptTcpClient()
                $stream = $client.GetStream()
                $null = $stream.Read([byte[]]::new(8192), 0, 8192)
                $body = '{"error":"invalid_grant","error_description":"Token has been expired or revoked."}'
                $stream.Write([System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 400 Bad Request`r`nContent-Type: application/json`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n$body"))
                $client.Dispose()
            }
        }
        $env:HTTPS_PROXY = 'http://127.0.0.1:9'
        try {
            Save-Settings ($settings.Replace('[box]', '[unused]').Replace('[other]', "[box]`ntoken_url = http://127.0.0.1:$($listener.LocalEndpoint.Port)/token"))
            (Get-Failure { Get-List (New-Place rclone) }).Id | Should -BeExactly 'StrongboxSignInExpired'
        } finally {
            $env:HTTPS_PROXY = $saved.HTTPS_PROXY
            $listener.Stop()
            $service | Remove-Job -Force
        }
    }
}

Describe 'Set-StrongboxBackupPlace' {
    BeforeEach {
        . $newCase
        Mock -ModuleName Strongbox Read-StrongboxRcloneSettings { throw 'stdin was read.' }
    }

    It 'saves places in the shape of the backup settings' {
        Set-StrongboxBackupPlace -Kind ssh -Target 'someone@example-host' -Folder 'backups/a' | Should -BeNullOrEmpty
        Set-StrongboxBackupPlace -Kind ssh -Target 'someone@example-host' -Folder 'backups/b' -FetchOnly
        $places = @(Invoke-Private Get-StrongboxBackupPlace)
        $places.Count | Should -Be 2
        $places[0].PSObject.Properties.Name | Should -BeExactly 'id', 'kind', 'target', 'folder', 'direction'
        $places.direction | Should -BeExactly 'send', 'fetch'
        $places[1].folder | Should -BeExactly 'backups/b'
        $places[0].id | Should -Not -Be $places[1].id
        Should -Invoke -ModuleName Strongbox Read-StrongboxRcloneSettings -Times 0
    }

    It 'changes a place that is there and keeps its id' {
        Set-StrongboxBackupPlace -Kind ssh -Target 'example-host' -Folder 'a'
        $before = Invoke-Private Get-StrongboxBackupPlace
        Set-StrongboxBackupPlace -Kind ssh -Target 'example-host' -Folder 'a' -FetchOnly
        $after = @(Invoke-Private Get-StrongboxBackupPlace)
        $after.Count | Should -Be 1
        $after[0].id | Should -BeExactly $before.id
        $after[0].direction | Should -BeExactly 'fetch'
    }

    It 'refuses the <Kind> target "<Target>" with the folder "<Folder>"' -ForEach @(
        @{ Kind = 'ssh'; Target = '-oProxyCommand=x'; Folder = 'a' }
        @{ Kind = 'ssh'; Target = 'a b'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = 'box:'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = 'box,remote=x'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = '--config'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = 'c'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = 'C'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = ':local'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = ':local,x=y'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = 'a/b'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = './box'; Folder = 'a' }
        @{ Kind = 'rclone'; Target = 'a\b'; Folder = 'a' }
        @{ Kind = 'ssh'; Target = 'example-host'; Folder = 'a/../b' }
        @{ Kind = 'ssh'; Target = 'example-host'; Folder = '~/a' }
        @{ Kind = 'ssh'; Target = 'example-host'; Folder = '/' }
        @{ Kind = 'ssh'; Target = 'example-host'; Folder = "a`nb" }
        @{ Kind = 'ssh'; Target = 'example-host'; Folder = ' ' }
    ) {
        (Get-Failure { Set-StrongboxBackupPlace -Kind $Kind -Target $Target -Folder $Folder }).Id | Should -BeExactly 'StrongboxPlaceRefused'
        Invoke-Private Get-StrongboxBackupPlace | Should -BeNullOrEmpty
    }

    It 'keeps the older settings when the new ones lack <Case>' -ForEach @(
        @{ Case = 'the remote'; Target = 'new'; Given = "[box]`ntype = local" }
        @{ Case = 'the remote of another place'; Target = 'new'; Given = "[new]`ntype = local" }
        @{ Case = 'everything'; Target = 'box'; Given = '' }
    ) {
        Save-Place (New-Place rclone)
        $made = $token
        Mock -ModuleName Strongbox Read-StrongboxRcloneSettings { "$Given`n# $made" }.GetNewClosure()
        $failure = Get-Failure { Set-StrongboxBackupPlace -Kind rclone -Target $Target -Folder 'a' }
        $failure.Id | Should -BeExactly 'StrongboxPlaceRefused'
        $failure.Text | Should -Not -Match $token
        @(Invoke-Private Get-StrongboxBackupPlace).Count | Should -Be 1
        [System.Text.Encoding]::UTF8.GetString((Invoke-Private Read-StrongboxLocalSecret @{ Name = 'rclone-config' })) | Should -BeExactly $settings
    }

    It 'reads the settings of rclone from stdin and keeps them as a device secret' {
        Remove-Item -LiteralPath (Join-Path $env:STRONGBOX_HOME 'local') -Recurse
        $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
        foreach ($argument in '-NoProfile', '-Command', "Import-Module '$moduleFile' -DisableNameChecking; Set-StrongboxBackupPlace -Kind rclone -Target box -Folder backups") { $start.ArgumentList.Add($argument) }
        $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($start)
        $bytes = [byte[]](0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::UTF8.GetBytes($settings)
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.Close()
        $errors = $process.StandardError.ReadToEndAsync()
        $output = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        "$output$($errors.Result)" | Should -BeNullOrEmpty
        $process.ExitCode | Should -Be 0

        [System.Text.Encoding]::UTF8.GetString((Invoke-Private Read-StrongboxLocalSecret @{ Name = 'rclone-config' })) | Should -BeExactly $settings
        (Invoke-Private Get-StrongboxBackupPlace).target | Should -BeExactly 'box'
        Get-Content -Raw -LiteralPath (Join-Path $env:STRONGBOX_HOME 'backup-config.json') | Should -Not -Match $token
    }
}
