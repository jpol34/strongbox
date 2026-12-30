#Requires -Version 7.0
<#
.SYNOPSIS
    Probes SecretStore with one writer at a time: a file lock, a fresh pwsh that writes, a second
    fresh pwsh that reads back.
.DESCRIPTION
    Erases the SecretStore of the account it runs in. It starts only on a GitHub-hosted runner, or
    on Linux with HOME in an empty temporary folder. All values are made up.
.PARAMETER Authentication
    'Password' opens the store with a random password through Unlock-SecretStore.
.PARAMETER Through
    'Strongbox' saves with Set-StrongboxSecret of this checkout, which brings its own lock and
    helper processes. 'Store' saves with the probe's own lock.
#>
param(
    [ValidateSet('Store', 'Strongbox')][string] $Through = 'Store',
    [ValidateSet('None', 'Password')][string] $Authentication = 'None',
    [int] $Rounds = 3,
    [int] $Callers = 8,
    [int] $Saves = 50,
    [string] $ReportPath = (Join-Path ([IO.Path]::GetTempPath()) 'onewriter-report.json'),
    [switch] $SkipSideProbes
)
$ErrorActionPreference = 'Stop'

# GUARD-BEGIN
function Test-ProbeMayRun {
    if ($env:GITHUB_ACTIONS -eq 'true' -and $env:RUNNER_ENVIRONMENT -eq 'github-hosted') { return $true }
    if (-not $IsLinux -or -not $env:HOME -or -not $env:HOME.StartsWith('/tmp/')) { return $false }
    $item = Get-Item -LiteralPath $env:HOME -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.LinkType) { return $false }
    # pwsh creates these three in any HOME as it starts.
    $others = Get-ChildItem -LiteralPath $env:HOME -Force | Where-Object Name -NotIn '.cache', '.config', '.local'
    return -not $others
}
if (-not (Test-ProbeMayRun)) {
    throw 'Refusing to run: this probe erases the SecretStore. Use a GitHub-hosted runner, or Linux with HOME in an empty folder under /tmp.'
}
# GUARD-END
if ($Through -eq 'Strongbox' -and $Authentication -eq 'Password') { throw 'Strongbox does not open a store with a password.' }

$library = @'
param([string] $Role = 'lib', [string] $Work)
$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
$script:Utf8 = [Text.UTF8Encoding]::new($false)
$script:Opened = $false

# STORE-BEGIN
$script:Vault = 'Strongbox'

function Open-Store([string] $Password) {
    if ($script:Opened) { return }
    Import-Module Microsoft.PowerShell.SecretManagement, Microsoft.PowerShell.SecretStore
    if ($Password) {
        Unlock-SecretStore -Password (ConvertTo-SecureString $Password -AsPlainText -Force) -PasswordTimeout -1
    }
    $script:Opened = $true
}

function New-Store([string] $Password) {
    Import-Module Microsoft.PowerShell.SecretManagement, Microsoft.PowerShell.SecretStore
    $settings = @{ Scope = 'CurrentUser'; Interaction = 'None'; PasswordTimeout = -1; Force = $true; Confirm = $false }
    if ($Password) {
        $settings.Authentication = 'Password'
        $settings.Password = ConvertTo-SecureString $Password -AsPlainText -Force
    } else {
        $settings.Authentication = 'None'
    }
    Reset-SecretStore @settings | Out-Null
    # Strongbox would put its last good copy back in place of a store file that is missing.
    $folder = if ($IsWindows) { Join-Path $env:LOCALAPPDATA 'Microsoft/PowerShell/secretmanagement/localstore' } else { Join-Path $HOME '.secretmanagement/localstore' }
    Get-ChildItem -Path $folder -File -ErrorAction SilentlyContinue |
        Where-Object Name -Match '^(last-good-copy$|kept-|before-repair-|notice-)' | Remove-Item -Force
    if (-not (Get-SecretVault -Name $script:Vault -ErrorAction SilentlyContinue)) {
        Register-SecretVault -Name $script:Vault -ModuleName Microsoft.PowerShell.SecretStore
    }
    $script:Opened = $true
}

function Set-ProbeValue([string] $Name, [string] $Value) {
    Set-Secret -Name $Name -Secret $Value -Vault $script:Vault
}

function Set-ProbeNote([string] $Name, [string] $Note) {
    Set-SecretInfo -Name $Name -Vault $script:Vault -Metadata @{ Note = $Note }
}

function Get-ProbeValue([string] $Name) {
    Get-Secret -Name $Name -Vault $script:Vault -AsPlainText -ErrorAction SilentlyContinue
}

function Get-ProbeInfo([string] $Filter) {
    foreach ($info in @(Get-SecretInfo -Name $Filter -Vault $script:Vault)) {
        @{ name = $info.Name; note = if ($info.Metadata) { $info.Metadata['Note'] ?? $info.Metadata['Owner'] } }
    }
}

function Remove-ProbeValue([string] $Name) {
    Remove-Secret -Name $Name -Vault $script:Vault
}

function Set-ThroughStrongbox([string] $Name, [string] $Value, [string] $Note) {
    Import-Module $env:PROBE_MODULE -DisableNameChecking
    # Returns the lines that tell the time and the outcome of each run.
    Set-StrongboxSecret -Name $Name -Value $Value -Owner $Note -Verbose 4>&1 | Where-Object { "$_" -like 'Save run*' }
}

function Invoke-StrongboxBatch([object[]] $Changes) {
    Import-Module $env:PROBE_MODULE -DisableNameChecking
    & (Get-Module Strongbox) { param($Changes) Invoke-StrongboxVaultChange -Changes $Changes } $Changes
}

function Set-HalfStoreFile {
    Import-Module $env:PROBE_MODULE -DisableNameChecking
    $file = Join-Path (& (Get-Module Strongbox) { Get-StrongboxStoreFolder }) 'storefile'
    $bytes = [IO.File]::ReadAllBytes($file)
    [IO.File]::WriteAllBytes($file, $bytes[0..([int]($bytes.Length / 2))])
}
# STORE-END

function ConvertTo-Wire($Object) {
    ConvertTo-Json -InputObject $Object -Compress -Depth 8 -EscapeHandling EscapeNonAscii
}

function Get-Expected([int] $Round, [int] $Caller, [int] $Index) {
    $valueLetters = -join [char[]](0xE6, 0xF8, 0xE5, 0xDF, 0x17D, 0x3A9, 0x416, 0x65E5, 0xE9)
    $noteLetters = -join [char[]](0xF1, 0xFC, 0xE7, 0x111, 0x142, 0xC5, 0x3BB)
    @{
        name  = "probe.c$Caller.i$Index"
        value = "value-$Round-$Caller-$Index-$valueLetters"
        note  = "note-$Round-$Caller-$Index-$noteLetters"
    }
}

function Invoke-Op($Op, [string] $Password) {
    switch ($Op.op) {
        'new' { New-Store $Password; return @{} }
        'strongbox' { $null = Set-ThroughStrongbox $Op.name $Op.value $Op.note; return @{} }
        'batch' { return @{ leftOut = @(Invoke-StrongboxBatch $Op.changes) } }
        'halve' { Set-HalfStoreFile; return @{} }
    }
    Open-Store $Password
    switch ($Op.op) {
        'set' { Set-ProbeValue $Op.name $Op.value; Set-ProbeNote $Op.name $Op.note; return @{} }
        'plain' { Set-ProbeValue $Op.name $Op.value; return @{} }
        'remove' { Remove-ProbeValue $Op.name; return @{} }
        'names' { return @{ names = @(Get-ProbeInfo $Op.filter | ForEach-Object { $_.name }) } }
        'get' {
            $info = @(Get-ProbeInfo $Op.name)
            return @{
                value = Get-ProbeValue $Op.name
                note  = if ($info.Count) { $info[0].note }
            }
        }
        'dump' {
            return @{ items = @(Get-ProbeInfo '*' | ForEach-Object {
                        @{ name = $_.name; note = $_.note; value = Get-ProbeValue $_.name }
                    }) }
        }
        default { throw "unknown op $($Op.op)" }
    }
}

function Start-Worker([string] $WorkerRole, [string] $WorkDir) {
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($argument in '-NoProfile', '-NonInteractive', '-File', (Join-Path $WorkDir 'worker.ps1'), '-Role', $WorkerRole, '-Work', $WorkDir) {
        $start.ArgumentList.Add($argument)
    }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = $script:Utf8
    $start.StandardOutputEncoding = $script:Utf8
    $process = [Diagnostics.Process]::Start($start)
    @{ process = $process; errors = $process.StandardError.ReadToEndAsync() }
}

# One request line in, one reply line out. Throws when the worker fails or does not answer.
function Send-Request($Worker, [string] $Password, [object[]] $Ops) {
    $Worker.process.StandardInput.WriteLine((ConvertTo-Wire @{ password = $Password; ops = @($Ops) }))
    $Worker.process.StandardInput.Flush()
    while ($true) {
        $read = $Worker.process.StandardOutput.ReadLineAsync()
        if (-not $read.Wait(180000)) { $Worker.process.Kill(); throw 'worker did not answer in 180 s' }
        if ($null -eq $read.Result) { throw "worker ended without a reply: $($Worker.errors.Result)" }
        if ($read.Result.StartsWith('REPLY ')) { break }
    }
    $reply = $read.Result.Substring(6) | ConvertFrom-Json
    if ($reply.error) { throw "worker: $($reply.error)" }
    return , @($reply.results)
}

function Stop-Worker($Worker) {
    $Worker.process.StandardInput.Close()
    if (-not $Worker.process.WaitForExit(60000)) { $Worker.process.Kill() }
}

function Invoke-Fresh([string] $WorkDir, [string] $Password, [object[]] $Ops) {
    $worker = Start-Worker 'serve' $WorkDir
    try { return , (Send-Request $worker $Password $Ops) }
    finally { Stop-Worker $worker }
}

if ($Role -eq 'serve') {
    while ($null -ne ($line = [Console]::In.ReadLine())) {
        $reply = @{ results = @(); error = $null }
        try {
            $request = $line | ConvertFrom-Json
            $reply.results = @(foreach ($op in $request.ops) { Invoke-Op $op $request.password })
        } catch {
            $reply.error = "$_"
        }
        [Console]::Out.WriteLine('REPLY ' + (ConvertTo-Wire $reply))
        [Console]::Out.Flush()
    }
}

if ($Role -like 'caller*') {
    $job = Get-Content -LiteralPath (Join-Path $Work "$Role.json") -Raw | ConvertFrom-Json
    $lockPath = Join-Path $Work 'vault.lock'
    $results = foreach ($index in 1..$job.saves) {
        $want = Get-Expected $job.round $job.caller $index
        $result = @{ caller = $job.caller; index = $index; error = $null; held = $false }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $lock = $null
        if ($job.through -eq 'Strongbox') {
            $runs = [Collections.Generic.List[string]]::new()
            try {
                Set-ThroughStrongbox $want.name $want.value $want.note | ForEach-Object { $runs.Add("$_") }
                $result.held = $true
            } catch {
                $result.error = "$_"
            }
            # The wait for the lock is a part of this time.
            $result.saveMs = $clock.ElapsedMilliseconds
            if ($result.error) {
                Start-Sleep -Seconds 1
                $result.runs = @($runs)
                try {
                    $back = (Invoke-Fresh $Work $job.password @{ op = 'get'; name = $want.name })[0]
                    $result.valueRightLater = [string]::Equals($back.value, $want.value, 'Ordinal')
                    $result.noteRightLater = [string]::Equals($back.note, $want.note, 'Ordinal')
                } catch {
                    $result.laterError = "$_"
                }
            }
            $result.doneTicks = [DateTime]::UtcNow.Ticks
            $result
            continue
        }
        try {
            while (-not $lock) {
                try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
                catch [IO.IOException] {
                    if ($clock.Elapsed.TotalMinutes -gt 20) { throw 'lock not free within 20 minutes' }
                    Start-Sleep -Milliseconds 50
                }
            }
            $result.waitMs = $clock.ElapsedMilliseconds
            $clock.Restart()
            $null = Invoke-Fresh $Work $job.password @{ op = 'set'; name = $want.name; value = $want.value; note = $want.note }
            $result.writeMs = $clock.ElapsedMilliseconds
            $back = (Invoke-Fresh $Work $job.password @{ op = 'get'; name = $want.name })[0]
            $result.saveMs = $clock.ElapsedMilliseconds
            $result.held = [string]::Equals($back.value, $want.value, 'Ordinal') -and
                [string]::Equals($back.note, $want.note, 'Ordinal')
        } catch {
            $result.error = "$_"
        } finally {
            if ($lock) { $lock.Dispose() }
        }
        $result.doneTicks = [DateTime]::UtcNow.Ticks
        $result
    }
    Set-Content -LiteralPath (Join-Path $Work "$Role.result.json") -Value (ConvertTo-Wire @($results))
}
'@

$work = Join-Path ([IO.Path]::GetTempPath()) "onewriter-$([guid]::NewGuid().ToString('n'))"
New-Item -ItemType Directory -Path $work | Out-Null
$libraryPath = Join-Path $work 'worker.ps1'
Set-Content -LiteralPath $libraryPath -Value $library
. $libraryPath -Role lib -Work $work
$ErrorActionPreference = 'Stop'
$env:PROBE_MODULE = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' 'Strongbox' 'Strongbox.psd1')).Path
$env:STRONGBOX_HOME = Join-Path $work 'home'

$password = if ($Authentication -eq 'Password') { "Probe-$([guid]::NewGuid().ToString('n'))" } else { '' }

function Invoke-Store([object[]] $Ops) { return , (Invoke-Fresh $work $password $Ops) }
function Reset-ProbeStore { $null = Invoke-Store @{ op = 'new' } }
function Get-Ms([long] $FromTicks, [long] $ToTicks) { [int](($ToTicks - $FromTicks) / [TimeSpan]::TicksPerMillisecond) }

function Get-Spread([object[]] $Values) {
    $sorted = @($Values | Where-Object { $null -ne $_ } | Sort-Object)
    if (-not $sorted.Count) { return $null }
    @{
        count  = $sorted.Count
        median = $sorted[[int][math]::Ceiling($sorted.Count * 0.5) - 1]
        p95    = $sorted[[int][math]::Ceiling($sorted.Count * 0.95) - 1]
        max    = $sorted[-1]
    }
}

function Measure-Case {
    Reset-ProbeStore
    $null = Invoke-Store @{ op = 'set'; name = 'Probe.Case'; value = 'first'; note = 'note-first' }
    $null = Invoke-Store @{ op = 'set'; name = 'probe.case'; value = 'second'; note = 'note-second' }
    $listed = (Invoke-Store @{ op = 'names'; filter = '*' })[0].names
    $reads = [ordered]@{}
    foreach ($name in 'Probe.Case', 'probe.case', 'PROBE.CASE') {
        $got = (Invoke-Store @{ op = 'get'; name = $name })[0]
        $reads[$name] = @{ value = $got.value; note = $got.note }
    }
    $filtered = (Invoke-Store @{ op = 'names'; filter = 'PROBE.CASE' })[0].names
    $removeError = $null
    try { $null = Invoke-Store @{ op = 'remove'; name = 'PROBE.CASE' } } catch { $removeError = "$_" }
    [ordered]@{
        savedAs            = 'Probe.Case then probe.case'
        listedAfterBoth    = @($listed)
        reads              = $reads
        listedByPROBE_CASE = @($filtered)
        removeByPROBE_CASE = $removeError
        listedAfterRemove  = @((Invoke-Store @{ op = 'names'; filter = '*' })[0].names)
    }
}

function Measure-PlainSave {
    Reset-ProbeStore
    $null = Invoke-Store @{ op = 'set'; name = 'item.noted'; value = 'old'; note = 'note-old' }
    $null = Invoke-Store @{ op = 'plain'; name = 'item.noted'; value = 'new' }
    $got = (Invoke-Store @{ op = 'get'; name = 'item.noted' })[0]
    @{ value = $got.value; noteAfterPlainSave = $got.note }
}

# A process that opened the store before others changed it saves without the lock.
function Measure-Careless([string] $Variant) {
    Reset-ProbeStore
    $null = Invoke-Store @(
        @{ op = 'set'; name = 'item.changed'; value = 'old'; note = 'note-old' }
        @{ op = 'set'; name = 'item.removed'; value = 'kept'; note = 'note-kept' }
    )
    $old = Start-Worker 'serve' $work
    try {
        $null = Send-Request $old $password @{ op = 'get'; name = 'item.changed' }
        $ownWrite = $null
        if ($Variant -eq 'wrote-just-before') {
            $null = Send-Request $old $password @{ op = 'plain'; name = 'item.earlier'; value = 'earlier' }
            $ownWrite = [DateTime]::UtcNow.Ticks
        }
        $null = Invoke-Store @(
            @{ op = 'set'; name = 'item.added'; value = 'added'; note = 'note-added' }
            @{ op = 'set'; name = 'item.changed'; value = 'new'; note = 'note-new' }
            @{ op = 'remove'; name = 'item.removed' }
        )
        $changed = [DateTime]::UtcNow.Ticks
        if ($Variant -ne 'at-once') { Start-Sleep -Seconds 15 }
        $oldSees = (Send-Request $old $password @{ op = 'get'; name = 'item.changed' })[0]
        $saved = [DateTime]::UtcNow.Ticks
        $null = Send-Request $old $password @{ op = 'plain'; name = 'item.careless'; value = 'careless' }
    } finally {
        Stop-Worker $old
    }
    $after = @{}
    foreach ($item in (Invoke-Store @{ op = 'dump' })[0].items) { $after[$item.name] = @{ value = $item.value; note = $item.note } }
    [ordered]@{
        msFromOwnWriteToOthersChange = if ($ownWrite) { Get-Ms $ownWrite $changed }
        msFromChangeToCarelessSave   = Get-Ms $changed $saved
        oldProcessReadsChanged       = $oldSees.value
        addedSurvives                = $after.ContainsKey('item.added')
        changedIsNow                 = $after['item.changed']
        removedCameBack              = $after.ContainsKey('item.removed')
        carelessSaved                = $after.ContainsKey('item.careless')
    }
}

# Many changes in one call, then a save after the store file was cut in half.
function Measure-Strongbox {
    Reset-ProbeStore
    $count = 40
    $wanted = @(foreach ($index in 1..$count) { Get-Expected 0 0 $index })
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-Store @{ op = 'batch'; changes = @($wanted | ForEach-Object {
                @{ Action = 'set'; InternalName = $_.name; Value = $_.value; Metadata = @{ Owner = $_.note }; Expected = $null }
            }) }
    $batchMs = $clock.ElapsedMilliseconds
    $leftOut = (Invoke-Store @{ op = 'batch'; changes = @(
                @{ Action = 'set'; InternalName = $wanted[0].name; Value = 'late'; Metadata = @{}; Expected = 'other' }
                @{ Action = 'remove'; InternalName = $wanted[1].name; Expected = $wanted[1].value }
            ) })[0].leftOut
    $null = Invoke-Store @{ op = 'halve' }
    $opensWhenHalved = $true
    try { $null = Invoke-Store @{ op = 'names'; filter = '*' } } catch { $opensWhenHalved = $false }
    $after = @{ name = 'probe.after'; value = 'after'; note = 'note-after' }
    $null = Invoke-Store @{ op = 'strongbox'; name = $after.name; value = $after.value; note = $after.note }

    $held = @{}
    foreach ($item in (Invoke-Store @{ op = 'dump' })[0].items) { $held[$item.name] = $item }
    $expected = @($wanted[0]) + $wanted[2..($count - 1)] + $after
    $wrong = @($expected | Where-Object {
            $item = $held[$_.name]
            -not $item -or -not [string]::Equals($item.value, $_.value, 'Ordinal') -or -not [string]::Equals($item.note, $_.note, 'Ordinal')
        }).Count
    [ordered]@{
        changes         = $count
        batchMs         = $batchMs
        leftOut         = @($leftOut)
        opensWhenHalved = $opensWhenHalved
        expected        = $expected.Count
        held            = $held.Count
        lostOrWrong     = $wrong
        unexpected      = @($held.Keys | Where-Object { $_ -notin $expected.name } | Sort-Object)
        passed          = -not $wrong -and $held.Count -eq $expected.Count -and -not $opensWhenHalved -and
            "$leftOut" -ceq $wanted[0].name
    }
}

function Invoke-Round([int] $Round) {
    Reset-ProbeStore
    $null = Invoke-Store @{ op = 'set'; name = 'probe.marker'; value = 'seed'; note = 'seed' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $reader = Start-Worker 'serve' $work
    $processes = @()
    try {
        $null = Send-Request $reader $password @{ op = 'names'; filter = '*' }
        $processes = @(foreach ($caller in 1..$Callers) {
                $role = "caller$caller"
                Remove-Item -LiteralPath (Join-Path $work "$role.result.json") -ErrorAction SilentlyContinue
                Set-Content -LiteralPath (Join-Path $work "$role.json") -Value (ConvertTo-Wire @{
                        caller = $caller; round = $Round; saves = $Saves; password = $password; through = $Through
                    })
                $worker = Start-Worker $role $work
                $worker.output = $worker.process.StandardOutput.ReadToEndAsync()
                $worker
            })

        $seen = @{}
        $lookForNew = {
            foreach ($name in (Send-Request $reader $password @{ op = 'names'; filter = 'probe.c*' })[0].names) {
                if (-not $seen.ContainsKey($name)) { $seen[$name] = [DateTime]::UtcNow.Ticks }
            }
        }
        while (@($processes | Where-Object { -not $_.process.HasExited }).Count) {
            . $lookForNew
            Start-Sleep -Milliseconds 500
        }
        $loadEnded = [DateTime]::UtcNow.Ticks
        $seenDuringLoad = $seen.Count

        $results = @(foreach ($caller in 1..$Callers) {
                $file = Join-Path $work "caller$caller.result.json"
                if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file -Raw | ConvertFrom-Json | ForEach-Object { $_ } }
            })
        $callerErrors = @($processes | Where-Object { $_.process.ExitCode -ne 0 } | ForEach-Object { $_.errors.Result })

        $catchUp = [Diagnostics.Stopwatch]::StartNew()
        while ($seen.Count -lt $results.Count -and $catchUp.Elapsed.TotalSeconds -lt 60) {
            . $lookForNew
            Start-Sleep -Milliseconds 200
        }
        $allSeenMs = if ($seen.Count -ge $results.Count) { Get-Ms $loadEnded ([DateTime]::UtcNow.Ticks) }

        $quiet = @(foreach ($n in 1..3) {
                Start-Sleep -Seconds 8
                $null = Invoke-Store @{ op = 'set'; name = 'probe.marker'; value = "marker-$n"; note = "marker-$n" }
                $written = [Diagnostics.Stopwatch]::StartNew()
                $lag = $null
                while ($null -eq $lag -and $written.Elapsed.TotalSeconds -lt 60) {
                    if ((Send-Request $reader $password @{ op = 'get'; name = 'probe.marker' })[0].value -ceq "marker-$n") {
                        $lag = $written.ElapsedMilliseconds
                    } else {
                        Start-Sleep -Milliseconds 200
                    }
                }
                $lag
            })

        $inStore = @{}
        foreach ($item in (Invoke-Store @{ op = 'dump' })[0].items) { $inStore[$item.name] = $item }
        $atReader = @{}
        foreach ($item in (Send-Request $reader $password @{ op = 'dump' })[0].items) { $atReader[$item.name] = $item }
    } finally {
        foreach ($worker in $processes) { if (-not $worker.process.HasExited) { $worker.process.Kill($true) } }
        Stop-Worker $reader
    }

    $lost = 0; $wrongValue = 0; $wrongNote = 0; $readerWrong = 0
    foreach ($caller in 1..$Callers) {
        foreach ($index in 1..$Saves) {
            $want = Get-Expected $Round $caller $index
            $have = $inStore[$want.name]
            if (-not $have) {
                $lost++
            } else {
                if (-not [string]::Equals($have.value, $want.value, 'Ordinal')) { $wrongValue++ }
                if (-not [string]::Equals($have.note, $want.note, 'Ordinal')) { $wrongNote++ }
            }
            $read = $atReader[$want.name]
            if (-not $read -or -not [string]::Equals($read.value, $want.value, 'Ordinal') -or
                -not [string]::Equals($read.note, $want.note, 'Ordinal')) { $readerWrong++ }
        }
    }
    $done = @{}
    foreach ($result in $results) { $done["probe.c$($result.caller).i$($result.index)"] = $result.doneTicks }
    $lags = @(foreach ($name in $done.Keys) { if ($seen.ContainsKey($name)) { [math]::Max(0, (Get-Ms $done[$name] $seen[$name])) } })
    $errors = @($results | Where-Object error | ForEach-Object error) + $callerErrors

    [ordered]@{
        round                  = $Round
        expected               = $Callers * $Saves
        attempted              = $results.Count
        lost                   = $lost
        wrongValue             = $wrongValue
        wrongNote              = $wrongNote
        unexpectedNames        = @($inStore.Keys | Where-Object { $_ -ne 'probe.marker' -and -not $done.ContainsKey($_) }).Count
        readBackDiffered       = @($results | Where-Object { -not $_.held -and -not $_.error }).Count
        errors                 = $errors.Count
        firstErrors            = @($errors | Select-Object -First 5)
        failedSaves            = @($results | Where-Object error | Select-Object caller, index, saveMs, error, runs, valueRightLater, noteRightLater, laterError)
        readerWrongAtEnd       = $readerWrong
        readerSawDuringLoad    = $seenDuringLoad
        readerLagMs            = Get-Spread $lags
        readerAllSeenAfterLoad = $allSeenMs
        readerQuietLagMs       = $quiet
        writeMs                = Get-Spread @($results | ForEach-Object writeMs)
        saveMs                 = Get-Spread @($results | ForEach-Object saveMs)
        lockWaitMs             = Get-Spread @($results | ForEach-Object waitMs)
        lockWaitsOver60s       = @($results | Where-Object { $_.waitMs -gt 60000 }).Count
        savesOver60s           = @($results | Where-Object { $_.saveMs -gt 60000 }).Count
        roundSeconds           = [int]$clock.Elapsed.TotalSeconds
    }
}

$report = [ordered]@{
    os             = [Runtime.InteropServices.RuntimeInformation]::OSDescription
    pwsh           = "$($PSVersionTable.PSVersion)"
    authentication = $Authentication
    through        = $Through
    callers       = $Callers
    saves          = $Saves
}
$failed = $false
function Save-Report { Set-Content -LiteralPath $ReportPath -Value (ConvertTo-Json -InputObject $report -Depth 8) }
function Write-Part([string] $Name, $Value) {
    $report[$Name] = $Value
    Save-Report
    Write-Host "RESULT $Name $(ConvertTo-Json -InputObject $Value -Compress -Depth 8)"
}

try {
    if ($Through -eq 'Strongbox') {
        $outcome = Measure-Strongbox
        Write-Part 'strongbox' $outcome
        if (-not $outcome.passed) { $failed = $true }
    } elseif (-not $SkipSideProbes) {
        Write-Part 'letterCase' (Measure-Case)
        Write-Part 'plainSave' (Measure-PlainSave)
        foreach ($variant in 'at-once', 'after-15s', 'wrote-just-before') {
            Write-Part "careless-$variant" (Measure-Careless $variant)
        }
    }
    foreach ($round in 1..$Rounds) {
        $outcome = Invoke-Round $round
        Write-Part "round$round" $outcome
        if ($outcome.lost -or $outcome.wrongValue -or $outcome.wrongNote -or $outcome.errors -or
            $outcome.unexpectedNames -or $outcome.readBackDiffered -or $outcome.readerWrongAtEnd -or
            $outcome.attempted -ne $outcome.expected -or $outcome.savesOver60s) { $failed = $true }
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed) { throw 'At least one part lost or changed a value or a note, or a save failed or took over 60 s.' }
Write-Host 'Every round kept every value and note.'
