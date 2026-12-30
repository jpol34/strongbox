#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $watchScript = (Resolve-Path (Join-Path $PSScriptRoot '..' 'deploy' 'pc' 'Watch-StrongboxServer.ps1')).Path
    $saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'PATH', 'STUB_LOG', 'STUB_HOSTS', 'STUB_UNIX', 'STUB_SHIMS') {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
    }

    # The stand-in for ssh runs the command in a shell whose home is STUB_HOSTS/<host>. It adds the host to
    # STUB_LOG/calls and all its arguments to STUB_LOG/seen. STUB_LOG/<host> changes what it does:
    #   offline  no connection
    #   changed  the host shows another key
    #   unknown  the key of the host is not known
    #   hang     its process id goes to STUB_LOG/held, and it waits
    #   noise    the login prints something first
    #   long     the answer is over 1 MB
    $stubs = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'stubs')).FullName
    if ($IsWindows) {
        $source = Join-Path $TestDrive 'stub.cs'
        Set-Content -LiteralPath $source -Value @'
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
static class Stub {
    static int Main(string[] args) {
        var log = Environment.GetEnvironmentVariable("STUB_LOG");
        File.AppendAllText(Path.Combine(log, "seen"), string.Join("\n", args) + "\n");
        var at = 0;
        while (args[at].StartsWith("-")) { at += args[at] == "-o" ? 2 : 1; }
        var host = args[at];
        File.AppendAllText(Path.Combine(log, "calls"), host + "\n");
        var file = Path.Combine(log, host);
        var mode = File.Exists(file) ? File.ReadAllText(file).Trim() : "";
        switch (mode) {
            case "offline": Console.Error.Write("ssh: connect to host " + host + " port 22: Connection timed out\n"); return 255;
            case "changed": Console.Error.Write("@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@@@\nHost key verification failed.\n"); return 255;
            case "unknown": Console.Error.Write("No ED25519 host key is known for " + host + " and you have requested strict checking.\nHost key verification failed.\n"); return 255;
            case "hang": File.WriteAllText(Path.Combine(log, "held"), "" + Process.GetCurrentProcess().Id); Thread.Sleep(120000); return 1;
            case "noise": Console.Out.Write("Welcome\nstrongbox-watch is here\n"); Console.Out.Flush(); break;
            case "long": Console.Out.Write(new string('x', 1100000) + "\n"); Console.Out.Flush(); break;
        }
        var tools = Environment.GetEnvironmentVariable("STUB_UNIX");
        var start = new ProcessStartInfo(Path.Combine(tools, "dash.exe"), "-c \"eval \\\"$STUB_COMMAND\\\"\"");
        start.UseShellExecute = false;
        start.RedirectStandardInput = true;
        start.EnvironmentVariables["STUB_COMMAND"] = string.Join(" ", args, at + 1, args.Length - at - 1);
        start.EnvironmentVariables["PATH"] = Environment.GetEnvironmentVariable("STUB_SHIMS") + ";" + tools;
        start.EnvironmentVariables["HOME"] = Path.Combine(Environment.GetEnvironmentVariable("STUB_HOSTS"), host);
        using (var shell = Process.Start(start)) { shell.StandardInput.Close(); shell.WaitForExit(); return shell.ExitCode; }
    }
}
'@
        $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $stubs 'ssh.exe')" $source
        if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
        $root = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
        while ($root -and -not (Test-Path -LiteralPath (Join-Path $root 'usr\bin\dash.exe'))) { $root = Split-Path $root }
        if (-not $root) { throw "Git's dash was not found." }
        $env:STUB_UNIX = Join-Path $root 'usr\bin'
        $env:STUB_SHIMS = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'shims')).FullName
        Copy-Item -LiteralPath (Join-Path $env:STUB_UNIX 'dash.exe') -Destination (Join-Path $env:STUB_SHIMS 'sh.exe')
    } else {
        $file = Join-Path $stubs 'ssh'
        [System.IO.File]::WriteAllText($file, @'
#!/bin/sh
PATH=/usr/bin:/bin
printf '%s\n' "$@" >>"$STUB_LOG/seen"
while [ "${1#-}" != "$1" ]; do [ "$1" = -o ] && shift; shift; done
host=$1
shift
echo "$host" >>"$STUB_LOG/calls"
mode=
[ ! -f "$STUB_LOG/$host" ] || mode=$(cat "$STUB_LOG/$host")
case $mode in
    offline) echo "ssh: connect to host $host port 22: Connection timed out" >&2; exit 255 ;;
    changed) printf '@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@@@\nHost key verification failed.\n' >&2; exit 255 ;;
    unknown) printf 'No ED25519 host key is known for %s and you have requested strict checking.\nHost key verification failed.\n' "$host" >&2; exit 255 ;;
    hang) printf %s $$ >"$STUB_LOG/held"; exec sleep 120 ;;
    noise) printf 'Welcome\nstrongbox-watch is here\n' ;;
    long) head -c 1100000 /dev/zero | tr '\0' x; echo ;;
esac
HOME=$STUB_HOSTS/$host exec sh -c "$*" </dev/null
'@.Replace("`r", ''))
        & chmod 755 $file
    }
    # Only the stand-in is on the PATH, so that no test can reach a real ssh.
    $env:PATH = $stubs

    # Before the script is read, so that it never finds the real local folder.
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'none'
    . $watchScript

    $ownKey = 'age1' + 'q' * 58
    $clock = @{ Now = [datetime]::new(2030, 1, 10, 12, 0, 0, [DateTimeKind]::Utc) }
    $shown = [System.Collections.Generic.List[string]]::new()
    $world = @{}
    function Show-StrongboxNotification {
        param([string] $Text)
        if ($world.NoticeFails) { throw 'The notification could not be shown.' }
        $shown.Add($Text)
    }
    function Get-WatchTime { $clock.Now }
    function Wait-WatchPause { $world.Pauses++; if ($world.AtPause) { & $world.AtPause } }
    function Test-WatchOnline { $world.Online }
    function Get-WatchFreeSpace { param($Folder) $world.Free }

    # A run over ssh takes seconds, so most tests read the files of the hosts directly. $world.Ssh takes the real way.
    $overSsh = ${function:Invoke-WatchLimited}
    function Invoke-WatchLimited {
        param([scriptblock] $Do, [hashtable] $With, [int] $Seconds)
        if ($world.Ssh) { return & $overSsh -Do $Do -With $With -Seconds $Seconds }
        $target = $With.Server ?? $With.Place.target
        $file = Join-Path $env:STUB_LOG $target
        $mode = [System.IO.File]::Exists($file) ? [System.IO.File]::ReadAllText($file) : ''
        $hostHome = Join-Path $env:STUB_HOSTS $target
        if ($With.Server) {
            if ($mode -eq 'offline') { return [pscustomobject]@{ ExitCode = 255; Output = [byte[]]@(); ErrorText = "ssh: connect to host $target port 22: Connection timed out" } }
            $lines = foreach ($file in '.local/state/strongbox-lapis/health.json', '.strongbox/vaultwarden-backup-state.json') {
                $text = [System.IO.File]::Exists("$hostHome/$file") ? [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes("$hostHome/$file")) : ''
                "strongbox-watch $([System.IO.Path]::GetFileName($file)) $text`n"
            }
            return [pscustomobject]@{ ExitCode = 0; Output = [System.Text.Encoding]::ASCII.GetBytes(-join $lines); ErrorText = '' }
        }
        if ($mode -eq 'offline') { throw (New-StrongboxError -Id 'StrongboxPlaceFailed' -Message "the ssh place '${target}:x' did not do what was asked") }
        $names = @(@([System.IO.Directory]::GetFiles($atPlace).ForEach({ [System.IO.Path]::GetFileName($_) }) | Sort-Object) -cmatch $With.Form)
        if (-not $names) { return }
        [pscustomobject]@{ Name = $names[-1]; Side = [System.IO.File]::ReadAllText("$atPlace/$($names[-1]).sha256"); Bytes = [System.IO.File]::ReadAllBytes("$atPlace/$($names[-1])") }
    }

    function Set-Text([string] $Path, [string] $Text) {
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllText($Path, $Text)
    }
    function Set-Mode([string] $HostName, [string] $Mode) { Set-Text (Join-Path $env:STUB_LOG $HostName) $Mode }
    function Set-Health {
        # Writes what write-health would: one good check, one note, and those given.
        param([object[]] $Checks = @(), [datetime] $At = $clock.Now)
        $time = $At.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $all = @(@{ name = 'disk'; level = 'ok'; since = $time; text = '20.0 GB of disk space is free' }
            @{ name = 'vaultwarden/sign-ins'; level = 'note'; since = $time; text = 'made-up note' }) + $Checks
        Set-Text "$server/.local/state/strongbox-lapis/health.json" (ConvertTo-Json @{ at = $time; checks = $all } -Depth 5)
    }
    function New-Bad([string] $Name, [string] $Text = 'made-up trouble') { @{ name = $Name; level = 'bad'; since = '2030-01-01T00:00:00Z'; text = $Text } }
    function Add-Backup {
        # Makes a file at the place with its hash beside it and lets the Lapis name it. Returns its name.
        param([datetime] $At = $clock.Now, [switch] $Unnamed)
        $name = "vaultwarden-$($At.ToString('yyyyMMddTHHmmssfffffff'))Z.tar.age"
        $bytes = [byte[]]::new(3000)
        [System.Random]::Shared.NextBytes($bytes)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes("age-encryption.org/v1`n") + $bytes
        $null = [System.IO.Directory]::CreateDirectory($atPlace)
        [System.IO.File]::WriteAllBytes("$atPlace/$name", $bytes)
        Set-Text "$atPlace/$name.sha256" "$(Get-WatchHash $bytes)  $name`n"
        if (-not $Unnamed) { Set-Named $name (Get-WatchHash $bytes) }
        $name
    }
    function Set-Named([string] $Name, [string] $Sha256, [string] $Print = (Get-StrongboxKeyFingerprint $ownKey)) {
        Set-Text "$server/.strongbox/vaultwarden-backup-state.json" (ConvertTo-Json @{ format = 1; file = $Name; sha256 = $Sha256; recipientFingerprint = $Print; error = $null; places = @{} })
    }
    function Invoke-Run {
        # One run, so many hours after the last. Returns the texts it showed.
        param([double] $Hours = 24, [object[]] $Checks = @(), [switch] $OldHealth)
        $clock.Now = $clock.Now.AddHours($Hours)
        if (-not $OldHealth) { Set-Health -Checks $Checks }
        $shown.Clear()
        $world.Code = Invoke-Watch 6>$null
        @($shown)
    }
    function Get-State { ConvertFrom-StrongboxJson -Text ([System.IO.File]::ReadAllText("$env:STRONGBOX_HOME/watch-state.json")) }
    function Get-AlarmKey { @((Get-State).alarms.key) }
    function Get-Here([string] $Filter = '*') { @(Get-ChildItem -LiteralPath "$env:STRONGBOX_HOME/backups" -Filter $Filter -ErrorAction Ignore | Sort-Object Name).Name }
    function Get-Tree([string] $Path) {
        @(Get-ChildItem -LiteralPath $Path -Recurse -Force | Sort-Object FullName | ForEach-Object { $_.PSIsContainer ? $_.FullName : "$($_.FullName) $($_.LastWriteTimeUtc.Ticks) $((Get-FileHash -LiteralPath $_.FullName).Hash)" }) -join "`n"
    }
    function Get-Calls { @(Get-Content -LiteralPath "$env:STUB_LOG/calls" -ErrorAction Ignore) }
}

AfterAll {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
}

Describe 'Watch-StrongboxServer.ps1' {
    BeforeEach {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:STUB_LOG = (New-Item -ItemType Directory -Path "$folder/log").FullName
        $env:STUB_HOSTS = (New-Item -ItemType Directory -Path "$folder/hosts").FullName
        $env:STRONGBOX_HOME = Join-Path $folder 'home'
        $server = Join-Path $env:STUB_HOSTS 'example-host'
        $atPlace = Join-Path $env:STUB_HOSTS 'example-place/backups of the server'
        $clock.Now = [datetime]::new(2030, 1, 10, 12, 0, 0, [DateTimeKind]::Utc)
        $world.Clear()
        $world.Online = $true
        $world.Free = 1TB
        $world.Pauses = 0
        $shown.Clear()
        Write-WatchJson -Item 'backup-config.json' -Value @{
            format = 1; recoveryPublicKey = $ownKey; checkPublicKey = $null
            places = @(@{ id = 'ssh-0000000a'; kind = 'ssh'; target = 'example-place'; folder = 'backups of the server'; direction = 'fetch' })
        }
        Write-WatchJson -Item 'watch.json' -Value @{ format = 1; server = 'example-host'; place = 'ssh-0000000a' }
        $name = Add-Backup
        Invoke-Run -Hours 0 | Should -BeNullOrEmpty
    }

    Context 'A run over ssh' {
        BeforeEach { $world.Ssh = $true }

        It 'has the newest file in backups with its hash, and no alarm' {
            $name = Add-Backup -At $clock.Now.AddHours(20)
            Invoke-Run | Should -BeNullOrEmpty
            Get-Calls | Should -Be 'example-host', 'example-place', 'example-place', 'example-place'
            $world.Code | Should -Be 0
            $world.Pauses | Should -Be 0
            Get-Here "$name*" | Should -Be $name, "$name.sha256"
            (Get-FileHash "$env:STRONGBOX_HOME/backups/$name").Hash | Should -Be (Get-FileHash "$atPlace/$name").Hash
            $state = Get-State
            $state.fetch.file | Should -BeExactly $name
            $state.fetch.lastVerifiedAt | Should -BeExactly $clock.Now.ToString('o')
            $state.server.lastAnswerAt | Should -BeExactly $clock.Now.ToString('o')
            $state.alarms | Should -HaveCount 0
        }

        It 'changes nothing on the Lapis or at the place' {
            $clock.Now = $clock.Now.AddHours(24)
            Set-Health
            $before = Get-Tree $env:STUB_HOSTS
            $null = Invoke-Run -Hours 0 -OldHealth
            Get-Tree $env:STUB_HOSTS | Should -BeExactly $before
            Get-Content "$env:STUB_LOG/seen" -Raw | Should -Not -Match 'mktemp'
        }

        It 'asks ssh without a question and with known keys only' {
            $null = Invoke-Run
            $seen = Get-Content "$env:STUB_LOG/seen" -Raw
            $seen | Should -Match 'BatchMode=yes'
            $seen | Should -Match 'StrictHostKeyChecking=yes'
            $seen | Should -Match 'UpdateHostKeys=no'
        }

        It 'is not confused by what a login prints first' {
            Set-Mode 'example-host' 'noise'
            Invoke-Run | Should -BeNullOrEmpty
            (Get-State).server.error | Should -BeNullOrEmpty
        }

        It 'stops an ssh that hangs' {
            $watchServerSeconds = 8
            $watchTries = 1
            Set-Mode 'example-host' 'hang'
            @(Invoke-Run)[0] | Should -Match 'ssh did not end in time'
            $id = [int](Get-Content -LiteralPath "$env:STUB_LOG/held")
            Get-Process -Id $id -ErrorAction Ignore | Should -BeNullOrEmpty
        }

        It 'refuses an answer that is too long' {
            Set-Mode 'example-host' 'long'
            $watchTries = 1
            @(Invoke-Run)[0] | Should -Match 'its answer is too long'
        }

        It 'says what failed when a host is away' {
            $watchTries = 1
            Set-Mode 'example-host' 'offline'
            Set-Mode 'example-place' 'offline'
            $null = Invoke-Run
            $state = Get-State
            $state.server.error | Should -BeExactly 'ssh ended with exit code 255'
            $state.server.detail | Should -Match 'timed out'
            $state.fetch.error | Should -Match 'did not answer'
        }
    }

    Context 'A good run' {
        It 'stays good for ten days without a new file' {
            foreach ($day in 1..10) { Invoke-Run | Should -BeNullOrEmpty }
            (Get-State).fetch.lastVerifiedAt | Should -BeExactly $clock.Now.ToString('o')
            Get-Here | Should -Be $name, "$name.sha256"
        }

        It 'fetches a new file and keeps the older one' {
            $newer = Add-Backup -At $clock.Now.AddHours(20)
            Invoke-Run | Should -BeNullOrEmpty
            Get-Here '*.age' | Should -Be $name, $newer
        }

        It 'leaves every other file of the local folder alone' {
            foreach ($file in 'vault.lock', 'manifest.json', 'safety/copy', 'changes/one.json') { Set-Text "$env:STRONGBOX_HOME/$file" 'made-up' }
            $hold = [System.IO.File]::Open("$env:STRONGBOX_HOME/vault.lock", 'Open', 'ReadWrite', 'None')
            try { Invoke-Run | Should -BeNullOrEmpty } finally { $hold.Dispose() }
            $names = @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME -Recurse -File).Name | Sort-Object
            $names | Should -Be (@('backup-config.json', 'copy', 'manifest.json', 'one.json', 'vault.lock', $name, "$name.sha256", 'watch.json', 'watch-state.json', 'watch-state.json.lock') | Sort-Object)
        }

        It 'does nothing while another run is under way' {
            $hold = [System.IO.File]::Open("$env:STRONGBOX_HOME/watch-state.json.lock", 'Open', 'ReadWrite', 'None')
            $before = (Get-State).lastRunAt
            try { Invoke-Run | Should -BeNullOrEmpty } finally { $hold.Dispose() }
            $world.Code | Should -Be 0
            (Get-State).lastRunAt | Should -BeExactly $before
        }
    }

    Context 'No answer' {
        It 'alarms after a day and clears again' {
            Set-Mode 'example-host' 'offline'
            Invoke-Run -Hours 12 | Should -BeNullOrEmpty
            (Get-State).server.error | Should -BeExactly 'ssh ended with exit code 255'
            # The place answers, so only one alarm comes.
            $texts = @(Invoke-Run -Hours 11.9)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match 'no good answer since .*ssh ended with exit code 255'
            $texts[0] | Should -Not -Match 'example-host'
            Set-Mode 'example-host' ''
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
        }

        It 'tries three times in a run' {
            Set-Mode 'example-host' 'offline'
            $world.AtPause = { if ($world.Pauses -eq 2) { Set-Mode 'example-host' '' } }
            Invoke-Run | Should -BeNullOrEmpty
            (Get-State).server.error | Should -BeNullOrEmpty
            $world.Pauses | Should -Be 2
        }

        It 'counts <Case> as none' -ForEach @(
            @{ Case = 'an old health.json, whatever it says'; Do = { Set-Health -At $clock.Now.AddHours(20) } }
            @{ Case = 'a health.json of a later time'; Do = { Set-Health -At $clock.Now.AddHours(25) } }
            @{ Case = 'a missing health.json'; Do = { Remove-Item -LiteralPath "$server/.local/state/strongbox-lapis/health.json" } }
            @{ Case = 'a damaged health.json'; Do = { Set-Text "$server/.local/state/strongbox-lapis/health.json" '{ "at": ' } }
            @{ Case = 'a health.json without checks'; Do = { Set-Text "$server/.local/state/strongbox-lapis/health.json" "{ `"at`": `"$($clock.Now.AddHours(24).ToString('yyyy-MM-ddTHH:mm:ssZ'))`", `"checks`": [] }" } }
            @{ Case = 'an unknown level'; Do = { Set-Health -At $clock.Now.AddHours(24) -Checks @{ name = 'x'; level = 'worse'; since = ''; text = '' } } }
        ) {
            & $Do
            $texts = @(Invoke-Run -OldHealth)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match 'no good answer'
            $world.Pauses | Should -Be 2
        }
    }

    Context 'A PC that was off or without internet' {
        It 'raises nothing right after a week off, and does a day later' {
            Set-Mode 'example-host' 'offline'
            Set-Mode 'example-place' 'offline'
            Invoke-Run -Hours (24 * 7) | Should -BeNullOrEmpty
            $texts = @(Invoke-Run)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match 'no good answer'
            (Invoke-Run) -join ' ' | Should -Match 'No backup of the logins'
        }

        It 'raises nothing after a week off when all is well' {
            Invoke-Run -Hours (24 * 7) | Should -BeNullOrEmpty
        }

        It 'does not count the time without internet, and says so after a week of it' {
            Set-Mode 'example-host' 'offline'
            Set-Mode 'example-place' 'offline'
            $world.Online = $false
            foreach ($day in 1..7) { Invoke-Run | Should -BeNullOrEmpty }
            (Get-State).server.error | Should -Match 'no internet'
            $texts = @(Invoke-Run)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match 'is not watched'
            # The Lapis is still away once the internet is back: its day starts now.
            $world.Online = $true
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
            @(Invoke-Run)[0] | Should -Match 'no good answer'
        }

        It 'takes an answer from the place as proof of a network' {
            Set-Mode 'example-host' 'offline'
            $world.Online = $false
            @(Invoke-Run)[0] | Should -Match 'no good answer'
        }

        It 'keeps an open alarm silently while it has no internet' {
            $null = Invoke-Run -Checks (New-Bad 'disk/a')
            Set-Mode 'example-host' 'offline'
            Set-Mode 'example-place' 'offline'
            $world.Online = $false
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -Be 'check:disk/a'
        }
    }

    Context 'A bad check' {
        It 'is told, and clears when it is good again' {
            $texts = @(Invoke-Run -Checks (New-Bad 'vaultwarden/service'))
            $texts | Should -Be 'The Lapis says vaultwarden/service is bad: made-up trouble'
            $world.Code | Should -Be 0
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
            Invoke-Run -Checks (New-Bad 'vaultwarden/service') | Should -HaveCount 1
        }

        It 'is told again after 1, 2 and 4 days and then once a week' {
            $told = foreach ($day in 0..28) { if (Invoke-Run -Checks (New-Bad 'disk/a')) { $day } }
            $told | Should -Be 0, 1, 3, 7, 14, 21, 28
        }

        It 'does not hide another one that comes later' {
            $null = Invoke-Run -Checks (New-Bad 'a')
            $null = Invoke-Run -Checks (New-Bad 'a')
            Invoke-Run -Checks (New-Bad 'a'), (New-Bad 'A'), (New-Bad 'b') | Should -Be 'The Lapis says A is bad: made-up trouble', 'The Lapis says b is bad: made-up trouble'
            Invoke-Run -Hours 1 -Checks (New-Bad 'b') | Should -BeNullOrEmpty
            Get-AlarmKey | Should -Be 'check:b'
        }

        It 'names every one of many in five notifications' {
            $texts = @(Invoke-Run -Checks @(foreach ($i in 1..9) { New-Bad "check$i" }))
            $texts | Should -HaveCount 5
            foreach ($i in 1..9) { $texts -join ' ' | Should -Match "check$i\b" }
            Invoke-Run -Hours 1 -Checks @(foreach ($i in 1..9) { New-Bad "check$i" }) | Should -BeNullOrEmpty
        }

        It 'is shown as one short line of plain characters' {
            $texts = @(Invoke-Run -Checks (New-Bad 'a' "one`r`ntwo$([char]27)[31m $([char]0x202E)`$(calc) $('z' * 900)"))
            $texts[0] | Should -Match '^The Lapis says a is bad: one two \[31m \$\(calc\) z+\.\.\.$'
            $texts[0].Length | Should -BeLessThan 250
        }

        It 'stays an alarm while the Lapis is silent' {
            $null = Invoke-Run -Checks (New-Bad 'a')
            Set-Mode 'example-host' 'offline'
            (Invoke-Run) -join ' ' | Should -Match 'no good answer'
            Get-AlarmKey | Sort-Object | Should -Be 'answer', 'check:a'
        }

        It 'is told in the next run when the notification failed' {
            $world.NoticeFails = $true
            $null = Invoke-Run -Checks (New-Bad 'a')
            $world.Code | Should -Be 1
            (Get-State).noticeError | Should -Match 'could not be shown'
            $world.NoticeFails = $false
            Invoke-Run -Hours 1 -Checks (New-Bad 'a') | Should -HaveCount 1
            $world.Code | Should -Be 0
        }
    }

    Context 'The recovery key' {
        It 'alarms when the Lapis uses another one, and clears again' {
            $hash = (Get-State).fetch.sha256
            Set-Named $name $hash 'abcdef0123456789'
            $texts = @(Invoke-Run)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match 'recovery key abcdef0123456789'
            Set-Named $name $hash
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
        }

        It 'raises nothing while this PC has none' {
            Write-WatchJson -Item 'backup-config.json' -Value @{ format = 1; recoveryPublicKey = $null; checkPublicKey = $null; places = @((Get-StrongboxBackupConfig).places) }
            Invoke-Run | Should -BeNullOrEmpty
        }
    }

    Context 'A host key' {
        It 'that is <Mode> at <Where> alarms at once and clears again' -ForEach @(
            @{ Mode = 'changed'; Where = 'example-host'; Who = 'The Lapis' }
            @{ Mode = 'unknown'; Where = 'example-host'; Who = 'The Lapis' }
            @{ Mode = 'changed'; Where = 'example-place'; Who = 'The backup place' }
        ) {
            $world.Ssh = $true
            Set-Mode $Where $Mode
            $texts = @(Invoke-Run -Hours 1)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match "^$Who did not show the host key"
            $world.Pauses | Should -Be 0
            Set-Mode $Where ''
            Invoke-Run -Hours 1 | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
        }
    }

    Context 'The backup at the place' {
        It 'alarms after 48 hours without a fetch, and clears again' {
            Set-Mode 'example-place' 'offline'
            Invoke-Run | Should -BeNullOrEmpty
            (Get-State).fetch.failingSince | Should -BeExactly '2030-01-10T12:00:00.0000000Z'
            $texts = @(Invoke-Run)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match 'No backup of the logins was fetched and confirmed since .*did not answer'
            $texts[0] | Should -Not -Match 'example-place'
            Set-Mode 'example-place' ''
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
        }

        It 'is not confirmed while the place lacks the file that the Lapis names' {
            Set-Named 'vaultwarden-20300111T1100000000000Z.tar.age' ('a' * 64)
            Invoke-Run | Should -BeNullOrEmpty
            (Invoke-Run) -join ' ' | Should -Match 'not the last one that the Lapis made'
        }

        It 'is confirmed when a file is made between the two looks' {
            $next = Add-Backup -At $clock.Now.AddHours(24) -Unnamed
            $world.AtPause = { Set-Named $next (Get-FileHash "$atPlace/$next").Hash.ToLowerInvariant() }
            Invoke-Run | Should -BeNullOrEmpty
            $world.Pauses | Should -Be 1
            (Get-State).fetch.file | Should -BeExactly $next
        }

        It 'stays confirmed by the last known hash while the Lapis is silent' {
            Set-Mode 'example-host' 'offline'
            $null = Invoke-Run
            (Get-State).fetch.lastVerifiedAt | Should -BeExactly $clock.Now.ToString('o')
        }

        It 'keeps a changed file under another name and alarms at once' {
            $next = Add-Backup -At $clock.Now.AddHours(1)
            [System.IO.File]::AppendAllText("$atPlace/$next", 'x')
            $texts = @(Invoke-Run -Hours 2)
            $texts | Should -HaveCount 1
            $texts[0] | Should -Match 'not the one that the Lapis made'
            Get-Here "$next*" | Should -HaveCount 1
            Get-Here "$next*.differs" | Should -HaveCount 1
            [System.IO.File]::WriteAllBytes("$atPlace/$next", [byte[]][System.IO.File]::ReadAllBytes("$atPlace/$next")[0..3021])
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
            Get-Here "$next" | Should -HaveCount 1
        }

        It 'alarms when both the file and its hash were replaced, and keeps the good one' {
            $good = (Get-FileHash "$env:STRONGBOX_HOME/backups/$name").Hash
            Set-Text "$atPlace/$name" 'another file'
            Set-Text "$atPlace/$name.sha256" "$((Get-FileHash "$atPlace/$name").Hash.ToLowerInvariant())  $name`n"
            Invoke-Run -Hours 1 | Should -HaveCount 1
            (Get-FileHash "$env:STRONGBOX_HOME/backups/$name").Hash | Should -Be $good
            Get-Here '*.differs' | Should -HaveCount 1
        }

        It 'alarms when only the hash beside it is wrong, and keeps the file' {
            Set-Text "$atPlace/$name.sha256" "$('0' * 64)  $name`n"
            @(Invoke-Run -Hours 1)[0] | Should -Match 'does not fit the hash beside it'
            Get-Here | Should -Be $name, "$name.sha256"
        }

        It 'replaces a file that was damaged on this PC and says so once' {
            $good = (Get-FileHash "$atPlace/$name").Hash
            Set-Text "$env:STRONGBOX_HOME/backups/$name" 'damaged'
            @(Invoke-Run -Hours 1)[0] | Should -Match 'on this PC is not the one'
            (Get-FileHash "$env:STRONGBOX_HOME/backups/$name").Hash | Should -Be $good
            Get-Here '*.differs' | Should -HaveCount 1
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
        }

        It 'leaves nothing half made on a full disk' {
            $next = Add-Backup -At $clock.Now.AddHours(1)
            $world.Free = 10MB
            Invoke-Run | Should -BeNullOrEmpty
            (Get-State).fetch.error | Should -Match 'too little free disk space'
            Get-Here | Should -Be $name, "$name.sha256"
            $world.Free = 1TB
            Set-Text "$env:STRONGBOX_HOME/backups/$next.fetched" 'left by a run that broke off'
            Invoke-Run | Should -BeNullOrEmpty
            Get-Here | Should -Be $name, "$name.sha256", $next, "$next.sha256"
        }

        It 'skips names that no backup has' {
            Set-Text "$atPlace/vaultwarden-zzz.tar.age" 'made-up'
            Invoke-Run | Should -BeNullOrEmpty
            (Get-State).fetch.file | Should -BeExactly $name
        }
    }

    Context 'Files of the watch' {
        It 'starts anew after a damaged state, says so and clears again' {
            Set-Text "$env:STRONGBOX_HOME/watch-state.json" '{ "format": 1'
            @(Invoke-Run)[0] | Should -Match 'last state could not be read'
            $world.Code | Should -Be 1
            Invoke-Run | Should -BeNullOrEmpty
            Get-AlarmKey | Should -BeNullOrEmpty
        }

        It 'alarms when watch.json is gone' {
            [System.IO.File]::Delete("$env:STRONGBOX_HOME/watch.json")
            @(Invoke-Run)[0] | Should -Match 'watch.json is missing'
            $world.Code | Should -Be 1
        }

        It 'says so in every run that cannot save its state' {
            function Save-WatchState { throw [System.IO.IOException]::new('There is not enough space on the disk.') }
            foreach ($try in 1..2) {
                $shown.Clear()
                Set-Health
                Start-Watch 6>$null | Should -Be 1
                $shown | Should -Be 'The watch of the Lapis did not finish on this PC (IOException).'
            }
        }

        It 'takes times ahead of the clock for now' {
            $clock.Now = $clock.Now.AddDays(-30)
            Set-Mode 'example-host' 'offline'
            Invoke-Run -Hours 0 | Should -BeNullOrEmpty
            @(Invoke-Run)[0] | Should -Match 'no good answer'
        }
    }

    Context 'What the script loads' {
        BeforeAll {
            # Modules under the names of the vault's. Loading one leaves its name in STUB_LOG/loaded.
            $traps = Join-Path $TestDrive 'traps'
            foreach ($module in 'Strongbox', 'Microsoft.PowerShell.SecretManagement', 'Microsoft.PowerShell.SecretStore') {
                Set-Text "$traps/$module/$module.psm1" "[System.IO.File]::AppendAllText(`"`$env:STUB_LOG/loaded`", '$module ')`nfunction Get-Secret { }; function Get-SecretInfo { }; function Get-StrongboxSecret { }; function Unlock-SecretStore { }"
            }
            function Invoke-Child([string] $Extra) {
                $file = Join-Path $env:STUB_LOG 'child.ps1'
                Set-Text $file @"
`$env:PSModulePath = '$traps' + [System.IO.Path]::PathSeparator + (Join-Path `$PSHOME 'Modules')
. '$watchScript'
function Show-StrongboxNotification { param([string] `$Text) [System.IO.File]::AppendAllText("`$env:STUB_LOG/shown", "`$Text``n") }
function Get-WatchTime { [datetime]::new($($clock.Now.Ticks), 'Utc') }
function Wait-WatchPause { }
$Extra
`$code = Invoke-Watch 6>`$null
[System.IO.File]::WriteAllText("`$env:STUB_LOG/modules", (Get-Module).Name -join ' ')
exit `$code
"@
                & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $file | Out-Null
                $LASTEXITCODE
            }
        }

        It 'loads no module and opens no vault in a whole run' {
            $null = Add-Backup -At $clock.Now.AddMinutes(1)
            Set-Health -Checks (New-Bad 'a')
            Invoke-Child | Should -Be 0
            Get-Content "$env:STUB_LOG/shown" | Should -Be 'The Lapis says a is bad: made-up trouble'
            "$env:STUB_LOG/loaded" | Should -Not -Exist
            (Get-Content "$env:STUB_LOG/modules" -Raw).Split(' ') | Where-Object { $_ -notin 'Microsoft.PowerShell.Management', 'Microsoft.PowerShell.Utility' } | Should -BeNullOrEmpty
        }

        It 'would notice <Case>' -ForEach @(
            @{ Case = 'a module'; Extra = 'Import-Module Strongbox' }
            @{ Case = 'a vault call'; Extra = '$null = Get-SecretInfo' }
            @{ Case = 'a vault call in the runspace of a limited call'; Extra = '$null = Invoke-WatchLimited -Seconds 60 -With @{} -Do { Get-SecretInfo }' }
        ) {
            $null = Invoke-Child $Extra
            "$env:STUB_LOG/loaded" | Should -Exist
        }

        It 'runs as a program, takes the folder it is given and ends well when another run holds the lock' {
            $other = Join-Path $folder 'another home'
            Set-Text "$other/watch-state.json.lock" ''
            $hold = [System.IO.File]::Open("$other/watch-state.json.lock", 'Open', 'ReadWrite', 'None')
            try {
                $output = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $watchScript -StrongboxHome $other
                $LASTEXITCODE | Should -Be 0
                $output | Should -Be 'watch: another run is under way'
            } finally { $hold.Dispose() }
        }
    }

    Context 'Installing the watch' {
        BeforeEach {
            # Stand-ins for the functions of Windows, so no real task is made or removed.
            $tasks = @{}
            function Get-ScheduledTask { param($TaskName, $ErrorAction) $tasks[$TaskName] }
            function New-ScheduledTaskAction { param($Execute, $Argument) @{ Execute = $Execute; Argument = $Argument } }
            function New-ScheduledTaskTrigger { param([switch] $Daily, $At) @{ Daily = [bool]$Daily; At = $At } }
            function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) @{ LogonType = $LogonType; RunLevel = $RunLevel } }
            function New-ScheduledTaskSettingsSet { param([switch] $StartWhenAvailable, [switch] $AllowStartIfOnBatteries, [switch] $DontStopIfGoingOnBatteries, $MultipleInstances, $ExecutionTimeLimit) @{ StartWhenAvailable = [bool]$StartWhenAvailable } }
            function Register-ScheduledTask { param($TaskName, $Action, $Trigger, $Principal, $Settings, [switch] $Force) $tasks[$TaskName] = @{ Action = $Action; Trigger = $Trigger; Principal = $Principal; Settings = $Settings } }
            function Unregister-ScheduledTask { param($TaskName, [switch] $Confirm) $tasks.Remove($TaskName) }
            [System.IO.File]::Delete("$env:STRONGBOX_HOME/watch.json")
        }

        It 'writes watch.json and makes one daily task without a window, also when run twice' {
            Install-Watch -Server 'example-host' 6>$null
            Install-Watch 6>$null
            $settings = Read-WatchSettings
            $settings.server | Should -BeExactly 'example-host'
            $settings.place | Should -BeExactly 'ssh-0000000a'
            @($tasks.Keys) | Should -Be 'Strongbox watch'
            $task = $tasks['Strongbox watch']
            $task.Action.Execute | Should -Match 'conhost\.exe$'
            $task.Action.Argument | Should -Match '^--headless "[^"]+" -NoProfile -NonInteractive -File "[^"]+Watch-StrongboxServer\.ps1" -StrongboxHome "[^"]+"$'
            $task.Action.Argument | Should -Not -Match 'example-host'
            $task.Trigger.Daily | Should -BeTrue
            $task.Principal.LogonType | Should -Be 'Interactive'
            $task.Settings.StartWhenAvailable | Should -BeTrue
        }

        It 'makes way for the daily job, and a later run keeps the settings' {
            Install-Watch -Server 'example-host' 6>$null
            $tasks['Strongbox daily'] = 'made-up'
            Install-Watch 6>$null
            @($tasks.Keys) | Should -Be 'Strongbox daily'
            (Read-WatchSettings).server | Should -BeExactly 'example-host'
        }

        It 'removes its task only, and keeps watch.json' {
            Install-Watch -Server 'example-host' 6>$null
            Uninstall-Watch 6>$null
            Uninstall-Watch 6>$null
            $tasks.Count | Should -Be 0
            Read-WatchSettings | Should -Not -BeNullOrEmpty
        }

        It 'refuses <Case> and changes nothing' -ForEach @(
            @{ Case = 'no server'; With = @{}; Message = '*with -Server*' }
            @{ Case = 'a server like an option'; With = @{ Server = '-oProxyCommand=x' }; Message = '*dash*' }
            @{ Case = 'an unknown place'; With = @{ Server = 'example-host'; PlaceId = 'ssh-ffffffff' }; Message = '*ssh-0000000a*' }
        ) {
            { Install-Watch @With } | Should -Throw $Message
            $tasks.Count | Should -Be 0
            "$env:STRONGBOX_HOME/watch.json" | Should -Not -Exist
        }
    }
}
