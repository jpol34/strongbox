#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force
    $script:saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'CLAUDECODE', 'PATH', 'TEMP', 'TMP', 'STUB_LOG', 'STUB_PI', 'STUB_UNIX', 'STUB_SHIMS') { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }

    # Stands in for ssh. It runs the remote command in Git's dash, whose home is STUB_PI, and passes on the exit code.
    # It adds '<put|list|get>' to STUB_LOG\calls, and makes STUB_LOG\overlap when another call is still running.
    # The first line of STUB_LOG\mode changes it:
    #   offline  nothing runs
    #   hold     a put first makes STUB_LOG\held and waits for STUB_LOG\go
    #   half     a put passes on half of its input, then does the same, and then ends the input
    #   twist    one byte of a put arrives changed
    #   noise    the login prints something first
    $source = Join-Path $TestDrive 'stub.cs'
    Set-Content -LiteralPath $source -Value @'
using System;
using System.IO;
using System.Threading;
static class Stub {
    static string log = Environment.GetEnvironmentVariable("STUB_LOG");
    static void Hold() {
        File.WriteAllText(Path.Combine(log, "held"), "");
        for (var i = 0; i < 6000 && !File.Exists(Path.Combine(log, "go")); i++) { Thread.Sleep(10); }
    }
    static int Main(string[] args) {
        FileStream busy;
        try { busy = new FileStream(Path.Combine(log, "busy"), FileMode.OpenOrCreate, FileAccess.Write, FileShare.None); }
        catch (IOException) { File.WriteAllText(Path.Combine(log, "overlap"), ""); return 254; }
        using (busy) { return Run(args); }
    }
    static int Run(string[] args) {
        var held = new MemoryStream();
        Console.OpenStandardInput().CopyTo(held);
        var input = held.ToArray();
        var at = 0;
        while (args[at].StartsWith("-")) { at += args[at] == "-o" ? 2 : 1; }
        var command = string.Join(" ", args, at + 1, args.Length - at - 1);
        var kind = command.Contains("mktemp") ? "put" : command.Contains("sha256sum") ? "get" : "list";
        File.AppendAllText(Path.Combine(log, "calls"), kind + " " + args[at] + "\n");
        var mode = File.ReadAllText(Path.Combine(log, "mode")).Trim();
        if (mode == "offline") {
            Console.Error.Write("ssh: connect to host example-host port 22: Connection timed out\n");
            return 255;
        }
        var isPut = kind == "put";
        if (mode == "hold" && isPut) { Hold(); }
        if (mode == "twist" && isPut) { input[input.Length / 2] ^= 1; }
        if (mode == "noise") { Console.Out.Write("Welcome\nstrongbox-20990101T0000000000000Z\n"); Console.Out.Flush(); }
        var tools = Environment.GetEnvironmentVariable("STUB_UNIX");
        var start = new System.Diagnostics.ProcessStartInfo(Path.Combine(tools, "dash.exe"), "-c \"eval \\\"$STUB_COMMAND\\\"\"");
        start.UseShellExecute = false;
        start.RedirectStandardInput = true;
        start.EnvironmentVariables["STUB_COMMAND"] = command;
        start.EnvironmentVariables["PATH"] = Environment.GetEnvironmentVariable("STUB_SHIMS") + ";" + tools;
        start.EnvironmentVariables["HOME"] = Environment.GetEnvironmentVariable("STUB_PI");
        using (var shell = System.Diagnostics.Process.Start(start)) {
            try {
                var half = mode == "half" && isPut;
                shell.StandardInput.BaseStream.Write(input, 0, half ? input.Length / 2 : input.Length);
                shell.StandardInput.BaseStream.Flush();
                if (half) { Hold(); }
                shell.StandardInput.Close();
            } catch (IOException) { }
            shell.WaitForExit();
            return shell.ExitCode;
        }
    }
}
'@
    $script:tools = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'tools')).FullName
    $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $tools 'ssh.exe')" $source
    if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }

    $root = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
    while ($root -and -not (Test-Path -LiteralPath (Join-Path $root 'usr\bin\dash.exe'))) { $root = Split-Path $root }
    if (-not $root) { throw "Git's dash was not found." }
    $env:STUB_UNIX = Join-Path $root 'usr\bin'
    $env:STUB_SHIMS = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'shims')).FullName
    # The host's sh is dash, as on the Pi. Git's sync cannot save a single file on Windows, so this one does nothing.
    Copy-Item -LiteralPath (Join-Path $env:STUB_UNIX 'dash.exe') -Destination (Join-Path $env:STUB_SHIMS 'sh.exe')
    Copy-Item -LiteralPath (Join-Path $env:STUB_UNIX 'true.exe') -Destination (Join-Path $env:STUB_SHIMS 'sync.exe')
    # Windows does not keep a Unix mode, so this notes the umask a folder is made with. For one test, because it is slow.
    $script:noting = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'noting')).FullName
    [IO.File]::WriteAllText((Join-Path $noting 'mkdir'), "#!/usr/bin/dash`necho `"mkdir `$(umask)`" >> `"`$STUB_LOG/calls`"`nexec /usr/bin/mkdir `"`$@`"`n")

    # Only the stub and age are on the PATH, so that no test can reach a real ssh.
    $age = "$env:PATH;$([Environment]::GetEnvironmentVariable('PATH', 'User'))".Split(';').Trim().Trim('"') | Where-Object { $_ -and [IO.File]::Exists([IO.Path]::Combine($_, 'age.exe')) } | Select-Object -First 1
    if (-not $age) { throw 'age was not found.' }
    $env:PATH = "$tools;$age"
    InModuleScope Strongbox { Find-StrongboxTool 'ssh' } | Should -Be (Join-Path $tools 'ssh.exe')
    $env:TEMP = $env:TMP = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'temp')).FullName

    $script:keys = InModuleScope Strongbox {
        $check, $recovery = (New-StrongboxAgeKey), (New-StrongboxAgeKey)
        $recipient = Get-StrongboxRecipient -Key $recovery
        @{ Check = $check; Recovery = $recovery; Bytes = ConvertTo-StrongboxBackupKeyBytes -CheckKey $check -RecoveryRecipient $recipient }
    }

    # Hooks into the module. Start 'none' counts a run without starting it. The two scriptblocks run once each.
    $script:fake = [hashtable]::Synchronized(@{ Start = 'none'; Starts = 0; Notices = 0; Processes = [Collections.Generic.List[object]]::new(); OnOpen = $null; OnRelease = $null; Lock = $null })
    function global:Add-Run([int] $Id, $List) {
        # The handle is opened at once: without it, a later question about the process goes to whichever has its id then.
        $process = [Diagnostics.Process]::GetProcessById($Id)
        $null = $process.Handle
        $List.Add($process)
    }
    & (Get-Module Strongbox) {
        param($Fake)
        $script:Fake = $Fake
        $script:RealStart = ${function:Start-StrongboxBackupRun}
        $script:RealEnter = ${function:Enter-StrongboxLock}
        $script:RealExit = ${function:Exit-StrongboxLock}
        $script:RealOpen = ${function:Read-StrongboxBackup}
        function script:Show-StrongboxNotification { param([string] $Text) $script:Fake.Notices++ }
        function script:Start-StrongboxBackupRun {
            param([string] $StoreHome)
            $script:Fake.Starts++
            if ($script:Fake.Start -eq 'broken') { throw 'No process today.' }
            if ($script:Fake.Start -eq 'none') { return $PID }
            $id = & $script:RealStart -StoreHome $StoreHome
            Add-Run $id $script:Fake.Processes
            $id
        }
        function script:Enter-StrongboxLock {
            param([string] $StoreHome, [string] $Suffix, [int] $Milliseconds = -1)
            $lock = & $script:RealEnter @PSBoundParameters
            if ($Suffix -eq 'backup' -and $Milliseconds -lt 0) { $script:Fake.Lock = $lock }
            $lock
        }
        function script:Exit-StrongboxLock {
            param($Lock)
            if ($script:Fake.OnRelease -and [object]::ReferenceEquals($Lock, $script:Fake.Lock)) {
                $hook = $script:Fake.OnRelease
                $script:Fake.OnRelease = $null
                & $hook
            }
            & $script:RealExit -Lock $Lock
        }
        function script:Read-StrongboxBackup {
            param([string] $Path, [string] $Key)
            $opened = & $script:RealOpen -Path $Path -Key $Key
            if ($script:Fake.OnOpen) { & $script:Fake.OnOpen $opened $Path }
            $opened
        }
    } $script:fake

    Add-Type -TypeDefinition @'
using System.Threading;
public sealed class AutoBackupHolder {
    // Holds a mutex on a thread of its own, because the thread that owns one can always take it again.
    readonly ManualResetEventSlim taken = new ManualResetEventSlim(), done = new ManualResetEventSlim();
    readonly Thread thread;
    public AutoBackupHolder(string name) {
        thread = new Thread(() => {
            using (var mutex = new Mutex(false, name)) { mutex.WaitOne(); taken.Set(); done.Wait(); mutex.ReleaseMutex(); }
        });
        thread.IsBackground = true;
        thread.Start();
        taken.Wait();
    }
    public void Release() { done.Set(); thread.Join(); }
    public static bool IsFree(string name) {
        return System.Threading.Tasks.Task.Run(() => {
            using (var mutex = new Mutex(false, name)) { if (!mutex.WaitOne(0)) { return false; } mutex.ReleaseMutex(); return true; }
        }).Result;
    }
}
'@

    function Use-NewHome([switch] $NoKeys, [switch] $NoHost) {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:STUB_LOG = (New-Item -ItemType Directory -Path "$env:STRONGBOX_HOME-log").FullName
        $env:STUB_PI = (New-Item -ItemType Directory -Path "$env:STRONGBOX_HOME-pi").FullName
        $env:CLAUDECODE = $null
        $script:home1 = $env:STRONGBOX_HOME
        $script:pi = Join-Path $env:STUB_PI 'strongbox-backups'
        $script:due = Join-Path $script:home1 'backup-due'
        $script:fake.Start = 'none'
        $script:fake.Starts = $script:fake.Notices = 0
        $script:fake.OnOpen = $script:fake.OnRelease = $null
        Set-Link 'online'
        InModuleScope Strongbox { Initialize-StrongboxStore }
        if (-not $NoHost) { Set-StrongboxBackupHost -HostName 'example-host' }
        if (-not $NoKeys) { [IO.File]::WriteAllBytes((Join-Path $script:home1 'backup-keys.json'), $script:keys.Bytes) }
    }
    function Set-Link([string] $Mode) { [IO.File]::WriteAllText((Join-Path $env:STUB_LOG 'mode'), $Mode) }
    function Save([string] $Name, [string] $Value = "made-up-$Name") { InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value } { Save-StrongboxRecord -Name $N -Value $V } }
    function Send([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Save-StrongboxSent -Project 'owner/repo' -Target 'api' -Place 'p' -Records @(Get-StrongboxRecord -Name $N) -State sent } }
    function Get-Json([string] $Name) { $path = Join-Path $script:home1 $Name; if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) | ConvertFrom-Json } }
    function Get-State { Get-Json 'backup-state.json' }
    function Get-Local { @(Get-ChildItem -LiteralPath (Join-Path $script:home1 'backups') -File -Force -ErrorAction Ignore | Sort-Object Name | ForEach-Object Name) }
    function Get-Remote { @(Get-ChildItem -LiteralPath $script:pi -File -Force -ErrorAction Ignore | Sort-Object Name | ForEach-Object Name) }
    function Get-Calls([string] $Kind) { $path = Join-Path $env:STUB_LOG 'calls'; @(if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllLines($path) -like "$Kind *" }) }
    function Open-Remote([string] $Name = @(Get-Remote)[-1], [string] $Key = $script:keys.Recovery) {
        # The names and values in a copy on the host, as the recovery key opens it.
        InModuleScope Strongbox -Parameters @{ P = (Join-Path $script:pi $Name); K = $Key } { @((Read-StrongboxBackup -Path $P -Key $K).Records | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) }
    }
    function Get-ThrownError([scriptblock] $Action) {
        try { & $Action | Out-Null } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Get-LockName([string] $Suffix) { "$(InModuleScope Strongbox { Get-StrongboxLockName -StoreHome (Get-StrongboxHome) })$Suffix" }
    function Wait-File([string] $Name) {
        $path = Join-Path $env:STUB_LOG $Name
        $limit = [datetime]::UtcNow.AddSeconds(60)
        while (-not [IO.File]::Exists($path)) {
            if ([datetime]::UtcNow -gt $limit) { throw "The stub made no file '$Name' within a minute. lastError: $((Get-State).lastError)" }
            Start-Sleep -Milliseconds 20
        }
    }
    function Set-Go { [IO.File]::WriteAllText((Join-Path $env:STUB_LOG 'go'), '') }
    function Wait-Runs { foreach ($process in $script:fake.Processes) { $process.WaitForExit(60000) | Should -BeTrue } }
    function Assert-Good([string[]] $Holds) {
        # The end of every run that went well.
        $state = Get-State
        $state.lastError | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:due | Should -BeFalse
        $state.lastGoodFile | Should -Be @(Get-Local)[-1]
        $state.piFile | Should -Be $state.lastGoodFile
        @(Get-Remote)[-1] | Should -Be $state.piFile
        Get-Local | Where-Object { $_ -notmatch '^strongbox-\d{8}T\d{13}Z\.age$' } | Should -BeNullOrEmpty
        Get-Remote | Where-Object { $_ -notmatch '^strongbox-\d{8}T\d{13}Z\.age$' } | Should -BeNullOrEmpty
        Open-Remote | Should -Be $Holds
    }
}

AfterAll {
    foreach ($process in $script:fake.Processes) { if (-not $process.HasExited) { $process.Kill($true); $process.WaitForExit() } }
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
    Remove-Item -LiteralPath Function:\Add-Run
    Remove-Module Strongbox -Force
}

Describe 'Asking for a backup' {
    BeforeEach { Use-NewHome }
    AfterEach { Set-Go; Wait-Runs }

    It 'starts nothing in a home without backup keys' {
        Use-NewHome -NoKeys
        Save 'a'
        $script:fake.Starts | Should -Be 0
        Test-Path -LiteralPath $script:due | Should -BeFalse
    }

    It 'gives every write a new id and keeps the time it was first owed' {
        Save 'a'
        $first = Get-Json 'backup-due'
        InModuleScope Strongbox { Save-StrongboxRecord -Name 'a' -Purpose 'other' }
        $second = Get-Json 'backup-due'
        InModuleScope Strongbox { Remove-StrongboxRecord -Name 'a' }
        $third = Get-Json 'backup-due'
        @($first.id, $second.id, $third.id | Select-Object -Unique) | Should -HaveCount 3
        $third.since | Should -Be $first.since
        $script:fake.Starts | Should -Be 1
    }

    It 'asks for nothing after a write that failed' {
        { InModuleScope Strongbox { Save-StrongboxRecord -Name 'absent' -Purpose 'p' } } | Should -Throw
        { InModuleScope Strongbox { Remove-StrongboxRecord -Name 'absent' } } | Should -Throw
        Test-Path -LiteralPath $script:due | Should -BeFalse
    }

    It 'lets twenty quick writes go on beside one run, which backs up the last state' {
        $script:fake.Start = 'real'
        Set-Link 'hold'
        foreach ($n in 1..10) { Save 'a' "made-up-$n" }
        Wait-File 'held'
        # The run stands still in its copy until the test lets it go on, so these writes cannot have waited for it.
        foreach ($n in 11..20) { Save 'a' "made-up-$n" }
        $script:fake.Processes[-1].HasExited | Should -BeFalse
        $script:fake.Starts | Should -Be 1
        Set-Go
        Wait-Runs
        $script:fake.Starts | Should -Be 1
        Test-Path -LiteralPath (Join-Path $env:STUB_LOG 'overlap') | Should -BeFalse
        Assert-Good 'a=made-up-20'
    }

    It 'does not keep a program waiting that reads the output of the command' {
        Set-Link 'hold'
        $script = Join-Path $env:STUB_LOG 'write.ps1'
        [IO.File]::WriteAllText($script, @'
param([string] $Module)
Import-Module $Module
& (Get-Module Strongbox) {
    $script:RealStart = ${function:Start-StrongboxBackupRun}
    function script:Start-StrongboxBackupRun { param($StoreHome) $id = & $script:RealStart -StoreHome $StoreHome; [Console]::Out.Write($id); $id }
    Save-StrongboxRecord -Name 'a' -Value 'made-up-a'
}
'@)
        $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $script, '-Module', $script:modulePath) { $start.ArgumentList.Add($argument) }
        $start.RedirectStandardOutput = $true
        $start.CreateNoWindow = $true
        $process = [Diagnostics.Process]::Start($start)
        $read = $process.StandardOutput.ReadToEndAsync()
        try {
            $read.Wait(60000) | Should -BeTrue
            Add-Run ([int]$read.Result) $script:fake.Processes
            Wait-File 'held'
            $script:fake.Processes[-1].HasExited | Should -BeFalse
        } finally {
            Set-Go
            $process.WaitForExit(60000) | Should -BeTrue
            $process.Dispose()
        }
        Wait-Runs
        Assert-Good 'a=made-up-a'
    }

    It 'starts one run for an import of twenty secrets' {
        foreach ($n in 1..20) { Save "s$n" }
        $file = Export-StrongboxBackup
        Remove-Item -LiteralPath (Join-Path $script:home1 'store'), $script:due -Recurse
        $script:fake.Starts = 0
        $script:fake.Start = 'real'
        InModuleScope Strongbox -Parameters @{ K = $script:keys.Recovery } { $script:typed = $K; function script:Read-StrongboxRecoveryKey { $script:typed } }
        Import-StrongboxBackup -Path $file 6>$null
        Wait-Runs
        $script:fake.Starts | Should -Be 1
        Get-Calls 'put' | Should -HaveCount 1
        Assert-Good @(1..20 | ForEach-Object { "s$_=made-up-s$_" } | Sort-Object)
    }

    It 'starts none while a run is at work' {
        $holder = [AutoBackupHolder]::new((Get-LockName '-backup'))
        try { Save 'a' } finally { $holder.Release() }
        $script:fake.Starts | Should -Be 0
        (Get-Json 'backup-due').id | Should -Not -BeNullOrEmpty
        Save 'a'
        $script:fake.Starts | Should -Be 1
    }

    It 'starts one again when the process on its way <Case>' -ForEach @(
        @{ Case = 'has died'; Id = { $p = Start-Process (Join-Path $env:SystemRoot 'System32\whoami.exe') -WindowStyle Hidden -PassThru -Wait; $p.Id }; Age = 0 }
        @{ Case = 'hangs'; Id = { $PID }; Age = 61 }
    ) {
        $starting = "$(& $Id) $([datetime]::UtcNow.AddSeconds(-$Age).ToString('o'))"
        [IO.File]::WriteAllText($script:due, (@{ since = 'x'; id = 'y'; starting = $starting } | ConvertTo-Json))
        Save 'a'
        $script:fake.Starts | Should -Be 1
    }

    It 'saves the value when no process can be started, and leaves the trace' {
        $script:fake.Start = 'broken'
        Save 'a'
        (Get-State).lastError | Should -Match 'could not be started.*No process today'
        $first = Get-Json 'backup-due'
        $first.id | Should -Not -BeNullOrEmpty
        $script:fake.Start = 'none'
        Save 'a'
        $script:fake.Starts | Should -Be 2
        (Get-Json 'backup-due').since | Should -Be $first.since
    }

    It 'returns also when no process can be started and the lock on the mark is stuck' {
        # On another thread, so that a write that waits fails the test instead of stopping it.
        $holder = [AutoBackupHolder]::new((Get-LockName '-due'))
        $job = Start-ThreadJob -ArgumentList $script:modulePath {
            param($Module)
            Import-Module $Module
            & (Get-Module Strongbox) {
                function script:Start-StrongboxBackupRun { throw 'No process today.' }
                Save-StrongboxRecord -Name 'a' -Value 'made-up-a'
            }
            'returned'
        }
        try { $null = $job | Wait-Job -Timeout 20; $job.State | Should -Be 'Completed' } finally { $holder.Release() }
        $job | Receive-Job -Wait -AutoRemoveJob | Should -Be 'returned'
    }

    It 'saves the value and starts a run when <Case>' -ForEach @(
        @{ Case = 'the mark cannot be written'; Block = { [IO.File]::WriteAllText($script:due, '{'); [IO.File]::Open($script:due, 'Open', 'Read', 'None') }; Free = { $args[0].Dispose() } }
        @{ Case = 'the lock on the mark is stuck'; Block = { [AutoBackupHolder]::new((Get-LockName '-due')) }; Free = { $args[0].Release() } }
    ) {
        $held = & $Block
        try { Save 'a' } finally { & $Free $held }
        InModuleScope Strongbox { Read-StrongboxValue -Record (Get-StrongboxRecord -Name 'a') -Use mask } | Should -Be 'made-up-a'
        $script:fake.Starts | Should -Be 1
    }
}

Describe 'A backup run' {
    BeforeEach { Use-NewHome; Save 'a' }
    AfterEach { Set-Go; Wait-Runs }

    It 'keeps a copy here and on the host that both keys open' {
        Send 'a'
        $shims = $env:STUB_SHIMS
        $env:STUB_SHIMS = "$script:noting;$shims"
        try { Invoke-StrongboxBackup | Should -BeNullOrEmpty } finally { $env:STUB_SHIMS = $shims }
        Assert-Good 'a=made-up-a'
        Open-Remote -Key $script:keys.Check | Should -Be 'a=made-up-a'
        $name = (Get-State).lastGoodFile
        (Get-FileHash (Join-Path $script:pi $name)).Hash | Should -Be (Get-FileHash (Join-Path $script:home1 'backups' $name)).Hash
        (Get-State).lastDailyAt | Should -BeNullOrEmpty
        Get-Calls 'mkdir' | Should -Be 'mkdir 0077'
    }

    It 'makes no new file for an unchanged store, and one for a changed note, a removal and a send' {
        Invoke-StrongboxBackup
        Invoke-StrongboxBackup
        Invoke-StrongboxBackup -Daily
        Get-Local | Should -HaveCount 1
        InModuleScope Strongbox { Save-StrongboxRecord -Name 'a' -Purpose 'p' }
        Invoke-StrongboxBackup
        Get-Local | Should -HaveCount 2
        Send 'a'
        Invoke-StrongboxBackup -Daily
        Get-Local | Should -HaveCount 3
        InModuleScope Strongbox { Remove-StrongboxRecord -Name 'a' }
        Invoke-StrongboxBackup
        Get-Local | Should -HaveCount 4
        Assert-Good @()
    }

    It 'makes a new file when the last one is <Case>' -ForEach @(
        @{ Case = 'damaged'; Change = { param($Path) $b = [IO.File]::ReadAllBytes($Path); $b[-1] = $b[-1] -bxor 1; [IO.File]::WriteAllBytes($Path, $b) } }
        @{ Case = 'gone'; Change = { param($Path) [IO.File]::Delete($Path) } }
        @{ Case = 'not known, because the state file is damaged'; Change = { [IO.File]::WriteAllText((Join-Path $script:home1 'backup-state.json'), '{"las') } }
    ) {
        Invoke-StrongboxBackup
        $old = (Get-State).lastGoodFile
        & $Change (Join-Path $script:home1 'backups' $old)
        Invoke-StrongboxBackup
        (Get-State).lastGoodFile | Should -BeGreaterThan $old
        Assert-Good 'a=made-up-a'
    }

    It 'names a file later than the newest one, also when the clock was set back' {
        $null = New-Item -ItemType Directory -Path (Join-Path $script:home1 'backups')
        [IO.File]::WriteAllText((Join-Path $script:home1 'backups' 'strongbox-20990101T0000000000000Z.age'), 'x')
        Invoke-StrongboxBackup
        (Get-State).lastGoodFile | Should -Be 'strongbox-20990101T0000000000001Z.age'
    }

    It 'makes the store as it is now the newest backup, also after an export of another state' {
        Invoke-StrongboxBackup
        Save 'passing'
        $null = Export-StrongboxBackup
        InModuleScope Strongbox { Remove-StrongboxRecord -Name 'passing' }
        Invoke-StrongboxBackup -Daily
        Get-Remote | Should -HaveCount 3
        Assert-Good 'a=made-up-a'
    }

    It 'keeps no writer waiting while it reads the store' {
        $script:lockName = Get-LockName ''
        $script:free = $null
        Mock -ModuleName Strongbox Get-StrongboxSentRecord { $script:free = [AutoBackupHolder]::IsFree($script:lockName) }
        Invoke-StrongboxBackup
        $script:free | Should -BeTrue
    }

    It 'goes round again for a write during the comparison (daily: <Daily>, comparison <Nth>)' -ForEach @(
        @{ Daily = $false; Nth = 1 }, @{ Daily = $true; Nth = 1 }, @{ Daily = $true; Nth = 2 }
    ) {
        $script:opened = 0
        $script:errors = [Collections.Generic.List[string]]::new()
        $script:fake.OnOpen = {
            $script:opened++
            $script:errors.Add("$((Get-State).lastError)")
            if ($script:opened -eq $Nth) { Save 'b' }
        }
        Invoke-StrongboxBackup -Daily:$Daily
        $script:fake.OnOpen = $null
        $script:errors | Where-Object { $_ } | Should -BeNullOrEmpty
        Assert-Good 'a=made-up-a', 'b=made-up-b'
        if ($Daily) { (Get-State).lastDailyAt | Should -Not -BeNullOrEmpty }
    }

    It 'goes round again when a write has not asked for its backup yet' {
        $script:fake.OnOpen = {
            $script:fake.OnOpen = $null
            & (Get-Module Strongbox) { Save-StrongboxRecord -Name 'b' -Value 'made-up-b' -NoBackup }
        }
        Invoke-StrongboxBackup
        Assert-Good 'a=made-up-a', 'b=made-up-b'
    }

    It 'takes a send during the comparison for no fault' {
        $script:fake.OnOpen = { Send 'a' }
        Invoke-StrongboxBackup -Daily
        $script:fake.OnOpen = $null
        Assert-Good 'a=made-up-a'
        Get-Local | Should -HaveCount 1
    }

    It 'backs up a write that came between its last look and its release' {
        # Another thread writes while the run still holds its lock, so that write starts no run.
        $script:starts = -1
        $script:fake.OnRelease = {
            $script:starts = Start-ThreadJob -ArgumentList $script:modulePath {
                param($Module)
                Import-Module $Module
                & (Get-Module Strongbox) {
                    $script:starts = 0
                    function script:Start-StrongboxBackupRun { $script:starts++; $PID }
                    Save-StrongboxRecord -Name 'b' -Value 'made-up-b'
                    $script:starts
                }
            } | Receive-Job -Wait -AutoRemoveJob
        }
        Invoke-StrongboxBackup
        $script:starts | Should -Be 0
        Assert-Good 'a=made-up-a', 'b=made-up-b'
        Get-Local | Should -HaveCount 2
    }

    It 'counts no file as good that holds something else than the store' {
        $script:fake.OnOpen = { param($Opened) $Opened.Records[0].Value = 'made-up-other' }
        $thrown = Get-ThrownError { Invoke-StrongboxBackup }
        $script:fake.OnOpen = $null
        $thrown.Exception.Message | Should -Match 'does not hold what the store holds'
        $thrown.Exception.Message | Should -Not -Match 'made-up'
        (Get-State).lastError | Should -Be $thrown.Exception.Message
        (Get-State).lastGoodFile | Should -BeNullOrEmpty
        Get-Local | Should -BeNullOrEmpty
        Get-Calls '*' | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:due | Should -BeTrue
    }

    It 'leaves its trace when <Case>, also when nothing was owed' -ForEach @(
        @{ Case = 'a record is damaged'; Break = { [IO.File]::WriteAllText((Join-Path $script:home1 'store' 's_a.json'), '{') }; Says = "secret 'a' \(damaged\)" }
        @{ Case = 'the backup keys are damaged'; Break = { [IO.File]::WriteAllText((Join-Path $script:home1 'backup-keys.json'), 'x') }; Says = 'backup keys.*damaged' }
        @{ Case = 'the host is not set'; Break = { [IO.File]::Delete((Join-Path $script:home1 'config.json')); [IO.File]::Delete((Join-Path $script:home1 'backup-state.json')) }; Says = 'no host is set' }
        @{ Case = 'the config file is damaged'; Break = { [IO.File]::WriteAllText((Join-Path $script:home1 'config.json'), '{') }; Says = 'config.json.*damaged' }
    ) {
        Invoke-StrongboxBackup
        Test-Path -LiteralPath $script:due | Should -BeFalse
        & $Break
        $thrown = Get-ThrownError { Invoke-StrongboxBackup }
        $thrown.Exception.Message | Should -Match $Says
        (Get-State).lastError | Should -Be $thrown.Exception.Message
        (Get-Json 'backup-due').id | Should -Not -BeNullOrEmpty
    }

    It 'clears what a killed run left' {
        $null = New-Item -ItemType Directory -Path (Join-Path $script:home1 'backups')
        [IO.File]::WriteAllText((Join-Path $script:home1 'backups' 'strongbox-20260101T0000000000000Z.age.unchecked'), 'x')
        Invoke-StrongboxBackup
        Assert-Good 'a=made-up-a'
        Get-Local | Should -HaveCount 1
    }
}

Describe 'The copy on the host' {
    BeforeEach { Use-NewHome; Save 'a' }
    AfterEach { Set-Go; Wait-Runs }

    It 'is tried once per write while the host is away, and the run ends' {
        $script:fake.Start = 'real'
        Set-Link 'offline'
        Remove-Item -LiteralPath $script:due
        $script:fake.Starts = 0
        Save 'b'
        $id = (Get-Json 'backup-due').id
        Wait-Runs
        $script:fake.Starts | Should -Be 1
        Get-Calls 'put' | Should -HaveCount 1
        (Get-Json 'backup-due').id | Should -Be $id
        $state = Get-State
        $state.lastError | Should -Match 'Connection timed out'
        $state.lastGoodFile | Should -Be @(Get-Local)[0]
        $state.piFile | Should -BeNullOrEmpty
    }

    It 'is brought up to date by the daily run once the host is back' {
        Set-Link 'offline'
        $null = Get-ThrownError { Invoke-StrongboxBackup }
        Save 'b'
        $null = Get-ThrownError { Invoke-StrongboxBackup -Daily }
        (Get-State).lastDailyAt | Should -BeNullOrEmpty
        Get-Local | Should -HaveCount 2
        Set-Link 'online'
        Invoke-StrongboxBackup -Daily
        Get-Remote | Should -Be (Get-Local)
        (Get-State).lastDailyAt | Should -Not -BeNullOrEmpty
        Assert-Good 'a=made-up-a', 'b=made-up-b'
    }

    It 'makes the daily run fail when a byte of it changed, and is replaced by the next run' {
        Invoke-StrongboxBackup -Daily
        $good = Get-State
        $path = Join-Path $script:pi $good.piFile
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[-1] = $bytes[-1] -bxor 1
        [IO.File]::WriteAllBytes($path, $bytes)
        $thrown = Get-ThrownError { Invoke-StrongboxBackup -Daily }
        $state = Get-State
        $state.lastError | Should -Be $thrown.Exception.Message
        $state.lastError | Should -Match "newest backup on 'example-host', '.*', could not be confirmed as a good copy"
        $state.lastDailyError | Should -Be $state.lastError
        $script:fake.Notices | Should -Be 1
        $state.piFile | Should -BeNullOrEmpty
        $state.lastDailyAt | Should -Be $good.lastDailyAt
        Test-Path -LiteralPath $script:due | Should -BeTrue
        Invoke-StrongboxBackup -Daily
        Assert-Good 'a=made-up-a'
        Get-Local | Should -HaveCount 1
    }

    It 'is not kept when it arrives changed' {
        Set-Link 'twist'
        (Get-ThrownError { Invoke-StrongboxBackup }).Exception.Message | Should -Match 'arrived incomplete or changed'
        Get-Remote | Should -BeNullOrEmpty
        (Get-State).piFile | Should -BeNullOrEmpty
        (Get-State).lastError | Should -Match 'arrived incomplete or changed'
        Test-Path -LiteralPath $script:due | Should -BeTrue
    }

    It 'has no final name when the run is killed halfway, and the next run sends it' {
        $script:fake.Start = 'real'
        Set-Link 'half'
        Remove-Item -LiteralPath $script:due
        Save 'b'
        Wait-File 'held'
        $run = $script:fake.Processes[-1]
        $run.Kill()
        $run.WaitForExit(10000) | Should -BeTrue
        $copying = @(Get-Process -Name ssh -ErrorAction Ignore | Where-Object Path -EQ (Join-Path $script:tools 'ssh.exe'))
        $copying | Should -HaveCount 1
        Get-Remote | Where-Object { $_ -like 'strongbox-*' } | Should -BeNullOrEmpty
        Set-Go
        $copying[0].WaitForExit(30000) | Should -BeTrue
        Get-Remote | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:due | Should -BeTrue
        # Left by a copy whose connection died with the host.
        [IO.File]::WriteAllText((Join-Path $script:pi '.strongbox-20260101T0000000000000Z.age.abc123'), 'x')
        Set-Link 'online'
        Invoke-StrongboxBackup
        Assert-Good 'a=made-up-a', 'b=made-up-b'
    }

    It 'goes to a new host or folder at the next run' {
        Invoke-StrongboxBackup
        Set-StrongboxBackupHost -HostName 'other-host' -Folder "it's/new"
        $script:pi = Join-Path $env:STUB_PI "it's" 'new'
        Invoke-StrongboxBackup
        Get-Calls 'put' | Should -Be 'put example-host', 'put other-host'
        Assert-Good 'a=made-up-a'
    }
}

Describe 'Set-StrongboxBackupHost' {
    BeforeEach { Use-NewHome -NoKeys -NoHost }

    It 'writes the host, keeps the first time and contacts nobody' {
        Set-StrongboxBackupHost -HostName 'example-host'
        $first = Get-Json 'config.json'
        $first.backupHost, $first.backupFolder | Should -Be 'example-host', 'strongbox-backups'
        $first.since | Should -Not -BeNullOrEmpty
        Set-StrongboxBackupHost -HostName 'other' -Folder 'x/y'
        $second = Get-Json 'config.json'
        $second.backupHost, $second.backupFolder | Should -Be 'other', 'x/y'
        $second.since | Should -Be $first.since
        Get-Calls '*' | Should -BeNullOrEmpty
        Get-ChildItem -LiteralPath $script:home1 -File | ForEach-Object Name | Should -Be 'config.json'
    }

    It 'refuses <HostName> with <Folder>' -ForEach @(
        @{ HostName = '-oProxyCommand=x'; Folder = 'f' }, @{ HostName = 'a b'; Folder = 'f' }, @{ HostName = 'h'; Folder = '../f' }
        @{ HostName = 'h'; Folder = '~/f' }, @{ HostName = 'h'; Folder = '-f' }, @{ HostName = 'h'; Folder = ' ' }, @{ HostName = 'h'; Folder = '/' }, @{ HostName = 'h'; Folder = "f`n" }
    ) {
        (Get-ThrownError { Set-StrongboxBackupHost -HostName $HostName -Folder $Folder }).FullyQualifiedErrorId | Should -Match '^StrongboxHostRefused'
        Get-Json 'config.json' | Should -BeNullOrEmpty
    }

    It 'works before there is a store, and replaces a damaged file' {
        Remove-Item -LiteralPath $script:home1 -Recurse
        Set-StrongboxBackupHost -HostName 'example-host'
        [IO.File]::WriteAllText((Join-Path $script:home1 'config.json'), '{')
        Set-StrongboxBackupHost -HostName 'example-host'
        (Get-Json 'config.json').since | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:home1 'store') | Should -BeFalse
    }
}

Describe 'Receive-StrongboxBackup' {
    BeforeAll {
        Use-NewHome
        Save 'a'
        Invoke-StrongboxBackup
        Save 'b'
        Invoke-StrongboxBackup
        $script:newest = (Get-State).lastGoodFile
    }
    BeforeEach {
        # A new PC: no keys, no store and no backups.
        Remove-Item -LiteralPath $script:home1 -Recurse -Force
        Set-StrongboxBackupHost -HostName 'example-host'
        Set-Link 'online'
    }

    It 'brings back the newest backup, and again when it is here already (<Link>)' -ForEach @(@{ Link = 'online' }, @{ Link = 'noise' }) {
        Set-Link $Link
        $path = Join-Path $script:home1 'backups' $script:newest
        Receive-StrongboxBackup | Should -Be $path
        Receive-StrongboxBackup | Should -Be $path
        (Get-FileHash $path).Hash | Should -Be (Get-FileHash (Join-Path $script:pi $script:newest)).Hash
        Get-Local | Should -HaveCount 1
    }

    It 'replaces no other file of the same name' {
        $path = Receive-StrongboxBackup
        [IO.File]::WriteAllText($path, 'x')
        (Get-ThrownError { Receive-StrongboxBackup }).Exception.Message | Should -Match 'one of them is damaged'
        [IO.File]::ReadAllText($path) | Should -Be 'x'
    }

    It 'says when the host is away, holds no backup, or is not set' {
        Set-Link 'offline'
        (Get-ThrownError { Receive-StrongboxBackup }).Exception.Message | Should -Match 'Connection timed out'
        Set-Link 'online'
        Set-StrongboxBackupHost -HostName 'example-host' -Folder 'empty'
        (Get-ThrownError { Receive-StrongboxBackup }).Exception.Message | Should -Match 'no backup in'
        Remove-Item -LiteralPath (Join-Path $script:home1 'config.json')
        (Get-ThrownError { Receive-StrongboxBackup }).Exception.Message | Should -Match 'no host is set'
        Get-Local | Should -BeNullOrEmpty
    }
}

Describe 'After all of these' {
    It 'no process and no plain value is left' {
        foreach ($process in $script:fake.Processes) { $process.HasExited | Should -BeTrue }
        Get-Process -Name ssh, dash -ErrorAction Ignore | Where-Object { $_.Path -eq (Join-Path $script:tools 'ssh.exe') } | Should -BeNullOrEmpty
        Get-ChildItem -LiteralPath $env:TEMP -Recurse -File -Force | Should -BeNullOrEmpty
        foreach ($file in Get-ChildItem -LiteralPath $TestDrive -Recurse -File -Force | Where-Object Extension -NotIn '.exe', '.cs', '.ps1') {
            [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($file.FullName)) | Should -Not -Match 'made-up-|AGE-SECRET-KEY'
        }
    }
}
