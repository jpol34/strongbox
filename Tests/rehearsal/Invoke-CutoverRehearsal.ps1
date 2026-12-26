#Requires -Version 7.0
<#
.SYNOPSIS
    Rehearses the cutover from Strongbox 1.0.0 to 2.0.0 and the rollback, with made-up secrets, on a fresh GitHub runner.
.DESCRIPTION
    It installs and uninstalls in the real user profile and resets SecretStore, so it runs only on GitHub Actions. The
    tag v1-secretstore has to be in the clone. SecretManagement, SecretStore, Pode and age have to be there already.
    Every value it stores or prints is made up. Ends with 0 when every step passed, else with 1.
#>
if ($env:GITHUB_ACTIONS -cne 'true') {
    [Console]::Error.WriteLine('Refused: this rehearsal changes the user profile and resets SecretStore, so it runs only on GitHub Actions.')
    exit 1
}
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$work = Join-Path $env:RUNNER_TEMP 'rehearsal'
$main = Join-Path $work 'main'
$plain = Join-Path $work 'plain'
$project = Join-Path $work 'project'
$manifest = Join-Path $main 'manifest.json'
$tool = Join-Path $repo 'tools\Move-FromSecretStore.ps1'
$storeFile = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerShell\secretmanagement\localstore\storefile'
$storeHome = Join-Path $env:LOCALAPPDATA 'Strongbox'
$freezeNote = Join-Path $storeHome 'freeze.json'
$documents = [Environment]::GetFolderPath('MyDocuments', 'DoNotVerify')
$modules = Join-Path $HOME 'Documents\PowerShell\Modules'
$taskName = 'Strongbox daily backup'
$slug = 'example/rehearsal'

$started = [Collections.Generic.HashSet[int]]::new()
$step = 'start'
$count = 0

function Start-Step([string] $Name) {
    $script:step = $Name
    Write-Host "::group::$Name"
}

function Complete-Step {
    Write-Host '::endgroup::'
    Write-Host "PASS: $script:step"
}

function Assert([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

function Start-Shell {
    # A new pwsh process that runs $Code, with $in holding $In. It gets the user's PATH as it is now, and has
    # nothing on stdin, so that nothing can answer a prompt.
    param([string] $Code, [hashtable] $In = @{}, [switch] $NoProfile, [string] $Directory = $plain)
    $script:count++
    $base = Join-Path $work "shell-$script:count"
    $In.result = "$base.result.json"
    ConvertTo-Json -InputObject $In -Depth 6 | Set-Content -LiteralPath "$base.in.json" -Encoding utf8
    $head = "`$in = Get-Content -LiteralPath '$base.in.json' -Raw | ConvertFrom-Json"
    Set-Content -LiteralPath "$base.ps1" -Value "$head`n$Code" -Encoding utf8
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    foreach ($word in @(if ($NoProfile) { '-NoProfile' }) + '-NonInteractive', '-File', "$base.ps1") { $info.ArgumentList.Add($word) }
    $info.WorkingDirectory = $Directory
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.Environment['Path'] = "$env:Path;$([Environment]::GetEnvironmentVariable('Path', 'User'))"
    $info.Environment['NO_COLOR'] = '1'
    # Windows gives a new process the user's value, or the machine's when the user has none. pwsh adds the rest only then.
    $info.Environment['PSModulePath'] = [Environment]::GetEnvironmentVariable('PSModulePath', 'User') ?? [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
    $process = [Diagnostics.Process]::Start($info)
    $null = $script:started.Add($process.Id)
    $process.StandardInput.Close()
    [pscustomobject]@{
        Process = $process; Result = $In.result
        Out = $process.StandardOutput.ReadToEndAsync(); Err = $process.StandardError.ReadToEndAsync()
    }
}

function Receive-Shell {
    # Waits for a shell to end, at most $Seconds, and prints what it said.
    param([object] $Shell, [int] $Seconds, [string] $Label)
    $isLate = -not $Shell.Process.WaitForExit($Seconds * 1000)
    if ($isLate) { $Shell.Process.Kill($true); $null = $Shell.Process.WaitForExit(10000) }
    $text = @(foreach ($task in $Shell.Out, $Shell.Err) { if ($task.Wait(20000)) { $task.Result.TrimEnd() } }) -join "`n"
    $code = $Shell.Process.ExitCode
    Write-Host "--- $Label (exit $code)"
    if ($text.Trim()) { Write-Host $text.Trim() }
    Assert (-not $isLate) "'$Label' did not end within $Seconds seconds."
    $result = if ([IO.File]::Exists($Shell.Result)) { Get-Content -LiteralPath $Shell.Result -Raw | ConvertFrom-Json }
    [pscustomobject]@{ Exit = $code; Text = $text; Result = $result }
}

function Invoke-Shell {
    param([string] $Label, [string] $Code, [hashtable] $In = @{}, [switch] $NoProfile, [string] $Directory = $plain, [int] $Seconds = 120)
    Receive-Shell (Start-Shell -Code $Code -In $In -NoProfile:$NoProfile -Directory $Directory) $Seconds $Label
}

function Invoke-Good {
    # A shell that has to end with 0.
    param([string] $Label, [string] $Code, [hashtable] $In = @{}, [switch] $NoProfile, [string] $Directory = $plain, [int] $Seconds = 120)
    $run = Invoke-Shell -Label $Label -Code $Code -In $In -NoProfile:$NoProfile -Directory $Directory -Seconds $Seconds
    Assert ($run.Exit -eq 0) "'$Label' ended with exit code $($run.Exit)."
    $run
}

function Invoke-Tool {
    # The move tool in a new process.
    param([string] $Label, [string] $Arguments, [int] $Expected = 0)
    $run = Invoke-Shell -NoProfile -Label $Label -In @{ tool = $tool; manifest = $manifest } -Code "& `$in.tool $Arguments`nexit `$LASTEXITCODE"
    Assert ($run.Exit -eq $Expected) "'$Label' ended with exit code $($run.Exit), not $Expected."
    $run
}

function Invoke-Strongbox {
    # 'strongbox <words>' in a new shell, through the command in the profile.
    param([string[]] $Words, [string] $Directory = $plain)
    $null = Invoke-Good -Label "strongbox $($Words[0]) $($Words[1])" -Directory $Directory -In @{ words = $Words } -Code @'
$failed = $false
try {
    $words = [string[]] $in.words
    strongbox @words *>&1 | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { $failed = $true }; Write-Host "$_" }
} catch { Write-Host "$_"; exit 1 }
if ($failed) { exit 1 }
'@
}

function Invoke-SetSecret {
    # 'strongbox set' in a new shell. The words are variables, because 2.0.0 refuses a splatted 'set' it cannot vouch for.
    param([string] $Name, [string] $Value)
    $null = Invoke-Good -Label "strongbox set $Name" -In @{ name = $Name; value = $Value } -Code @'
try { $name = [string] $in.name; $value = [string] $in.value; strongbox set $name $value } catch { Write-Host "$_"; exit 1 }
'@
}

function Assert-Reads {
    # A new shell reads each expected secret through its 'strongbox' command, which is that of the given version.
    param([Collections.IDictionary] $Expected, [string] $Version, [string] $CommandPath)
    $rows = @(foreach ($key in $Expected.Keys) {
            $name, $owner = $key -split '::', 2
            @{ key = $key; name = $name; folder = $owner ? $project : $plain }
        })
    $run = Invoke-Good -Label "A new shell reads every secret through $Version" -Seconds 180 -In @{ rows = $rows } -Code @'
$found = foreach ($row in $in.rows) {
    Set-Location -LiteralPath $row.folder
    $value = $null
    $problem = $null
    try { $value = @(strongbox get $row.name --real) -join "`n" } catch { $problem = "$_" }
    @{ key = $row.key; value = $value; problem = $problem }
}
$command = (Get-Command strongbox).Definition
$versions = @(Get-Module Strongbox -All | ForEach-Object { "$($_.Version)" } | Select-Object -Unique)
ConvertTo-Json -Depth 4 @{ rows = @($found); command = $command; versions = $versions } | Set-Content -LiteralPath $in.result
'@
    Write-Host "Command: $($run.Result.command.Trim())"
    Write-Host "Module versions loaded: $($run.Result.versions -join ', ')"
    Assert $run.Result.command.Contains($CommandPath, [StringComparison]::OrdinalIgnoreCase) "The command 'strongbox' does not run $CommandPath."
    Assert (($run.Result.versions -join ',') -eq $Version) "The shell loaded Strongbox $($run.Result.versions -join ', '), not $Version."
    $read = @($run.Result.rows)
    Assert ($read.Count -eq $Expected.Count) "$($read.Count) secrets were read, not $($Expected.Count)."
    $wrong = @(foreach ($row in $read) {
            if (-not [string]::Equals($row.value, $Expected[$row.key], 'Ordinal')) {
                "$($row.key): read '$($row.value)', expected '$($Expected[$row.key])'. $($row.problem)"
            }
        })
    Assert (-not $wrong) ($wrong -join "`n")
    Write-Host "$($read.Count) secrets read with the expected value: $(@($Expected.Keys) -join ', ')"
}

function Assert-RotationDays {
    $run = Invoke-Good -NoProfile -Label 'The rotation days in the old vault' -Code @'
$days = (Get-SecretInfo -Name tools.RehearsalRotated -Vault Strongbox -ErrorAction Stop).Metadata.RotationDays
ConvertTo-Json @{ days = $days } | Set-Content -LiteralPath $in.result
'@
    Assert ($run.Result.days -eq 30) "tools.RehearsalRotated has '$($run.Result.days)' rotation days in the old vault, not 30."
}

function Get-StoreHash { (Get-FileHash -LiteralPath $storeFile).Hash }

function Test-ReadOnly { [IO.File]::GetAttributes($storeFile).HasFlag([IO.FileAttributes]::ReadOnly) }

function Wait-ForFile([string] $Path, [int] $Seconds, [object] $Shell) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($Path)) {
        if ($Shell.Process.HasExited) { $null = Receive-Shell $Shell 5 'The shell that was waited for'; throw "It ended before it wrote $Path." }
        Assert ($clock.Elapsed.TotalSeconds -lt $Seconds) "Nothing arrived at $Path within $Seconds seconds."
        Start-Sleep -Milliseconds 200
    }
}

function Stop-Started {
    # Ends what this script started, and what those processes started, such as a backup in the background. $Keep stays.
    param([int] $Keep)
    $all = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'")
    do {
        $found = @($all | Where-Object {
                $_.ProcessId -ne $PID -and -not $script:started.Contains([int] $_.ProcessId) -and
                ($script:started.Contains([int] $_.ParentProcessId) -or "$($_.CommandLine)" -match 'strongbox\.ps1|Start-StrongboxUi')
            })
        foreach ($each in $found) { $null = $script:started.Add([int] $each.ProcessId) }
    } while ($found)
    foreach ($each in $all) {
        if ($each.ProcessId -notin $PID, $Keep -and $script:started.Contains([int] $each.ProcessId)) {
            Stop-Process -Id $each.ProcessId -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $each.ProcessId -Timeout 15 -ErrorAction SilentlyContinue
        }
    }
}

function Show-State {
    Write-Host '--- State'
    if ([IO.File]::Exists($storeFile)) {
        Write-Host "storefile: $([IO.File]::GetAttributes($storeFile)), $([IO.FileInfo]::new($storeFile).Length) bytes, $(Get-StoreHash)"
    } else { Write-Host 'storefile: absent' }
    Write-Host "freeze.json: $([IO.File]::Exists($freezeNote) ? [IO.File]::ReadAllText($freezeNote) : 'absent')"
    foreach ($folder in $storeHome, (Join-Path $modules 'Strongbox')) {
        Write-Host "${folder}:"
        if ([IO.Directory]::Exists($folder)) { Get-ChildItem -LiteralPath $folder -Recurse -Depth 1 -Force | ForEach-Object { Write-Host "  $($_.FullName)" } }
    }
    Write-Host "User Path: $([Environment]::GetEnvironmentVariable('Path', 'User'))"
    Write-Host "User PSModulePath: $([Environment]::GetEnvironmentVariable('PSModulePath', 'User'))"
    Write-Host "Daily task: $((Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue).Actions.Arguments)"
}

# What each secret has to read as. A project's secret is named NAME::owner/repo.
$expected = [ordered]@{
    'tools.StrongboxSelfTest'            = 'THIS IS A SAFE TEST VALUE - NOT A REAL SECRET'
    'tools.RehearsalPlain'               = 'made-up-plain-1'
    'tools.RehearsalRotated'             = 'made-up-rotated-1'
    'personal.RehearsalOdd'              = 'made up: "quotes", $dollar; `tick é and spaces'
    'relay.RehearsalDrift'               = 'made-up-drift-1'
    'tools.RehearsalRemoved'             = 'made-up-removed-1'
    "personal.RehearsalScoped::$slug"    = 'made-up-scoped-1'
}

if ([IO.File]::Exists($storeFile)) {
    [Console]::Error.WriteLine('Refused: there is a SecretStore file already, so this is not a fresh machine. Nothing was changed.')
    exit 1
}

try {
    Start-Step 'Set up: SecretStore without a password, and 1.0.0 from the tag'
    Write-Host "Documents: $documents"
    Assert ($documents -eq (Join-Path $HOME 'Documents')) "Windows' Documents folder is not the one 1.0.0 installs into."
    $null = New-Item -ItemType Directory -Force -Path $work, $plain, $project, (Join-Path $documents 'PowerShell')
    git -C $project init --quiet
    git -C $project remote add origin "https://github.com/$slug.git"
    git -C $repo worktree add --detach $main v1-secretstore
    Assert ($LASTEXITCODE -eq 0) 'The tag v1-secretstore could not be checked out.'
    $null = Invoke-Good -NoProfile -Label 'SecretStore without a password' -Code @'
Reset-SecretStore -Authentication None -Interaction None -Force -ErrorAction Stop
'@
    $null = Invoke-Good -NoProfile -Label '1.0.0 Install-StrongboxPrerequisites.ps1' -Seconds 300 -In @{ main = $main } -Code @'
& (Join-Path $in.main 'Install-StrongboxPrerequisites.ps1')
'@
    foreach ($key in @($expected.Keys)) {
        if ($key -eq 'tools.StrongboxSelfTest') { continue }
        $name, $owner = $key -split '::', 2
        $words = @('set', $name, $expected[$key], '--owner', ($name -split '\.')[0])
        if ($key -eq 'tools.RehearsalRotated') { $words += '--rotation-days', '30' }
        if ($owner) { $words += '--scope', 'project', '--project', $owner }
        Invoke-Strongbox $words
    }
    $rows = @(foreach ($key in $expected.Keys) {
            $name, $owner = $key -split '::', 2
            $row = [ordered]@{ oldName = $null; newName = $name; purpose = "Made up: $name"; status = 'keep' }
            if ($owner) { $row.scope = 'project'; $row.project = $owner }
            $row
        })
    ConvertTo-Json -InputObject $rows -Depth 4 | Set-Content -LiteralPath $manifest -Encoding utf8
    Assert-Reads $expected '1.0.0' (Join-Path $main 'bin\strongbox.ps1')
    Assert-RotationDays
    Complete-Step

    Start-Step 'T6.1: move, and a change in 1.0.0 afterwards'
    $null = Invoke-Tool 'Move' '-ManifestPath $in.manifest'
    $expected['relay.RehearsalDrift'] = 'made-up-drift-2'
    Invoke-Strongbox 'set', 'relay.RehearsalDrift', 'made-up-drift-2', '--owner', 'relay'
    Complete-Step

    Start-Step 'T6.3 step 1: freeze, compare and move again, with a shell open that loaded 1.0.0'
    $signals = Join-Path $work 'old-shell'
    $null = New-Item -ItemType Directory -Force -Path $signals
    $oldShell = Start-Shell -In @{ signals = $signals } -Code @'
function Wait-Signal($Name) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists((Join-Path $in.signals $Name))) {
        if ($clock.Elapsed.TotalSeconds -gt 420) { exit 3 }
        Start-Sleep -Milliseconds 200
    }
}
function Send-Signal($Name, $Text) {
    $path = Join-Path $in.signals $Name
    [IO.File]::WriteAllText("$path.tmp", $Text)
    [IO.File]::Move("$path.tmp", $path)
}
$null = strongbox get tools.StrongboxSelfTest --real
Send-Signal 'ready' "$((Get-Module Strongbox).Version)"
Wait-Signal 'go'
$commands = [ordered]@{
    set      = { strongbox set tools.RehearsalPlain made-up-refused-set }
    generate = { strongbox generate tools.RehearsalRefused }
    remove   = { strongbox remove tools.RehearsalRemoved --force }
}
$rows = foreach ($name in $commands.Keys) {
    $said = [Collections.Generic.List[string]]::new()
    $errors = [Collections.Generic.List[string]]::new()
    try {
        & $commands[$name] *>&1 | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { $errors.Add("$_") } else { $said.Add("$_") } }
    } catch { $errors.Add("$_") }
    @{ command = $name; said = @($said); errors = @($errors) }
}
Send-Signal 'done' (ConvertTo-Json -Depth 4 @($rows))
Wait-Signal 'stop'
'@
    Wait-ForFile (Join-Path $signals 'ready') 90 $oldShell
    Assert ([IO.File]::ReadAllText((Join-Path $signals 'ready')) -eq '1.0.0') 'The open shell did not load 1.0.0.'
    $null = Invoke-Tool 'Freeze' '-Freeze'
    $run = Invoke-Tool 'CompareOnly after the freeze' '-CompareOnly' 1
    Assert ($run.Text -match 'Value differs: relay\.RehearsalDrift') 'The comparison did not name the changed secret.'
    Assert ($run.Text -match 'Mismatches: 1\.') 'The comparison found more than the one change.'
    # A backup that the move started may still write into the home folder.
    Stop-Started -Keep $oldShell.Process.Id
    [IO.Directory]::Delete((Join-Path $storeHome 'store'), $true)
    $null = Invoke-Tool 'Move again' '-ManifestPath $in.manifest'
    $run = Invoke-Tool 'CompareOnly in a new process' '-CompareOnly'
    Assert ($run.Text -match 'Mismatches: 0\.') 'The second move does not match the old vault.'
    Complete-Step

    Start-Step 'AC2: after the freeze, the open 1.0.0 shell cannot write, and -Unfreeze and -Reverse refuse'
    Assert (-not $oldShell.Process.HasExited) 'The shell that loaded 1.0.0 is no longer open.'
    $hash = Get-StoreHash
    [IO.File]::WriteAllText((Join-Path $signals 'go'), '')
    Wait-ForFile (Join-Path $signals 'done') 120 $oldShell
    $rows = @(Get-Content -LiteralPath (Join-Path $signals 'done') -Raw | ConvertFrom-Json)
    Assert ($rows.Count -eq 3) "The open shell answered for $($rows.Count) commands, not 3."
    foreach ($row in $rows) {
        Write-Host "In the open shell, $($row.command) printed: $($row.said -join ' | ')"
        Write-Host "In the open shell, $($row.command) showed $(@($row.errors).Count) errors: $($row.errors -join ' | ')"
    }
    Write-Host "storefile before: $hash, after: $(Get-StoreHash)"
    $silent = @($rows | Where-Object { -not @($_.errors).Count } | ForEach-Object command)
    Assert (-not $silent) "These showed no error in the open shell: $($silent -join ', ')."
    Assert ((Get-StoreHash) -eq $hash) 'storefile changed.'
    Assert-Reads $expected '1.0.0' (Join-Path $main 'bin\strongbox.ps1')
    Assert (-not $oldShell.Process.HasExited) 'The shell that loaded 1.0.0 is no longer open.'
    foreach ($mode in '-Unfreeze', '-Reverse -ManifestPath $in.manifest') {
        $run = Invoke-Tool "$mode with that shell open" $mode 1
        Assert ($run.Text -match 'Refused: Windows has not restarted') "$mode did not refuse for want of a restart."
    }
    Assert ((Get-StoreHash) -eq $hash -and (Test-ReadOnly) -and [IO.File]::Exists($freezeNote)) 'The old vault did not stay frozen.'
    [IO.File]::WriteAllText((Join-Path $signals 'stop'), '')
    $null = Receive-Shell $oldShell 60 'The open 1.0.0 shell'
    Complete-Step

    Start-Step 'AC3: each in its own process, set and generate fail on the frozen vault'
    $calls = [ordered]@{
        'set of a new name'       = @('set', 'tools.RehearsalFresh', 'made-up-refused-new')
        'set of an existing name' = @('set', 'tools.RehearsalPlain', 'made-up-refused-old')
        'generate'                = @('generate', 'tools.RehearsalGenerated')
        'remove'                  = @('remove', 'tools.RehearsalRemoved', '--force')
    }
    $faults = @()
    foreach ($label in $calls.Keys) {
        $run = Invoke-Shell -NoProfile -Label $label -In @{ cli = (Join-Path $main 'bin\strongbox.ps1'); words = $calls[$label] } -Code @'
& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File $in.cli @([string[]] $in.words)
exit $LASTEXITCODE
'@
        if ($label -eq 'remove') {
            Write-Host "REPORT: remove on the frozen vault ended with exit code $($run.Exit) and printed: $($run.Text.Trim())"
            continue
        }
        if ($run.Exit -eq 0) { $faults += "$label ended with exit code 0" }
        if ($run.Text -match "(?m)^(Set '|Generated and stored)") { $faults += "$label printed a success line" }
    }
    Assert ((Get-StoreHash) -eq $hash) 'storefile changed.'
    Assert-Reads $expected '1.0.0' (Join-Path $main 'bin\strongbox.ps1')
    Assert (-not $faults) ($faults -join '; ')
    Complete-Step

    Start-Step 'Stopping at step 1: -Unfreeze lets 1.0.0 write again, and a new freeze and move take the change along'
    $null = Invoke-Tool '-Unfreeze after a restart' '-Unfreeze -WindowsStarted (Get-Date)'
    Assert (-not (Test-ReadOnly) -and -not [IO.File]::Exists($freezeNote)) 'The old vault is still frozen.'
    $expected['tools.RehearsalPlain'] = 'made-up-plain-2'
    Invoke-Strongbox 'set', 'tools.RehearsalPlain', 'made-up-plain-2', '--owner', 'tools'
    Assert-Reads $expected '1.0.0' (Join-Path $main 'bin\strongbox.ps1')
    $null = Invoke-Tool 'Freeze again' '-Freeze'
    $run = Invoke-Tool 'CompareOnly after the second freeze' '-CompareOnly' 1
    Assert ($run.Text -match 'Value differs: tools\.RehearsalPlain' -and $run.Text -match 'Mismatches: 1\.') 'The comparison did not name just the changed secret.'
    Stop-Started
    [IO.Directory]::Delete((Join-Path $storeHome 'store'), $true)
    # A refused generate in 1.0.0 leaves its name in the manifest. The move names each, and moves nothing until they are gone.
    $refused = 'tools.RehearsalRefused', 'tools.RehearsalGenerated'
    $run = Invoke-Tool 'Move with the names of refused generates' '-ManifestPath $in.manifest' 1
    foreach ($name in $refused) { Assert $run.Text.Contains("'$name': the manifest keeps it, and the vault has no value for it.") "The move did not name $name." }
    Assert ($run.Text -match 'Nothing was moved, because of the 2 listed above') 'The move named something else too, or moved something.'
    $rows = @(Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json | Where-Object newName -NotIn $refused)
    ConvertTo-Json -InputObject $rows -Depth 4 | Set-Content -LiteralPath $manifest -Encoding utf8
    $null = Invoke-Tool 'Move once more' '-ManifestPath $in.manifest'
    $run = Invoke-Tool 'CompareOnly in a new process' '-CompareOnly'
    Assert ($run.Text -match 'Mismatches: 0\.') 'The last move does not match the old vault.'
    Complete-Step

    Start-Step 'T6.3 step 2: install 2.0.0 and compare'
    $null = Invoke-Good -NoProfile -Label '2.0.0 Install-Strongbox.ps1' -Seconds 300 -In @{ repo = $repo } -Code @'
& (Join-Path $in.repo 'Install-Strongbox.ps1')
'@
    $run = Invoke-Tool 'CompareOnly after the install' '-CompareOnly'
    Assert ($run.Text -match 'Mismatches: 0\.') 'The new store does not match the old vault after the install.'
    Complete-Step

    Start-Step 'T6.3 step 6: unregister the old vault name'
    $null = Invoke-Good -NoProfile -Label 'Unregister the vault name' -Code @'
Unregister-SecretVault -Name Strongbox -ErrorAction Stop
'@
    $run = Invoke-Shell -NoProfile -Label 'A direct read of the old vault' -Code @'
try { $null = Get-Secret -Name tools.StrongboxSelfTest -Vault Strongbox -ErrorAction Stop } catch { Write-Host "$_"; exit 1 }
'@
    Assert ($run.Exit -ne 0) 'A direct read of the old vault still works.'
    Complete-Step

    $newCommand = Join-Path $modules 'Strongbox\2.0.0\bin\strongbox.ps1'
    Start-Step 'AC1: a new shell reads every made-up secret through 2.0.0'
    Assert-Reads $expected '2.0.0' $newCommand
    $run = Invoke-Shell -Label 'strongbox check, which has no backup to find here' -Code @'
try { strongbox check } catch { Write-Host "$_"; exit 1 }
'@
    Write-Host "REPORT: strongbox check ended with exit code $($run.Exit)."
    Complete-Step

    Start-Step 'A calling program: existence check, read by a name in a variable, and a second create with -IfAbsent'
    $appKey = 'personal.RehearsalApp.db_key'
    $run = Invoke-Good -NoProfile -Label 'The calls a program makes' -In @{ name = $appKey } -Code @'
$ErrorActionPreference = 'Stop'
$env:APP_SECRET_NAME = $in.name
Import-Module Strongbox -DisableNameChecking
$before = Test-StrongboxSecret -Name $env:APP_SECRET_NAME
Set-StrongboxSecret -Name $env:APP_SECRET_NAME -Value 'made-up-app-key-1' -Owner 'app' -Purpose 'Made up' -IfAbsent
$after = Test-StrongboxSecret -Name $env:APP_SECRET_NAME
$first = [string](Get-StrongboxSecret -Name $env:APP_SECRET_NAME)
$refusal = ''
try { Set-StrongboxSecret -Name $env:APP_SECRET_NAME -Value 'made-up-app-key-2' -Owner 'app' -Purpose 'Made up' -IfAbsent } catch { $refusal = $_.FullyQualifiedErrorId }
$second = [string](Get-StrongboxSecret -Name $env:APP_SECRET_NAME)
ConvertTo-Json @{ before = $before; after = $after; first = $first; refusal = $refusal; second = $second } | Set-Content -LiteralPath $in.result
'@
    $got = $run.Result
    Write-Host "Existed before: $($got.before), after: $($got.after). Refusal: $($got.refusal). Read: $($got.first), then $($got.second)."
    Assert ($got.before -is [bool] -and -not $got.before -and $got.after -is [bool] -and $got.after) 'The existence check answered wrongly.'
    Assert ($got.first -ceq 'made-up-app-key-1' -and $got.second -ceq $got.first) 'The value is not the one of the first create.'
    Assert ($got.refusal -like 'StrongboxSecretExists*') 'The second create was not refused as existing.'
    $expected[$appKey] = 'made-up-app-key-1'
    Complete-Step

    Start-Step 'After the cutover: change one secret with rotation days, add some and remove one, in 2.0.0'
    $expected['tools.RehearsalRotated'] = 'made-up-rotated-2'
    $expected['tools.RehearsalAdded'] = 'made-up-added-1'
    $expected['tools.RehearsalAddedToo'] = 'made-up-added-2'
    foreach ($name in 'tools.RehearsalRotated', 'tools.RehearsalAdded', 'tools.RehearsalAddedToo') { Invoke-SetSecret $name $expected[$name] }
    Invoke-Strongbox 'remove', 'tools.RehearsalRemoved', '--force'
    $expected.Remove('tools.RehearsalRemoved')
    Assert-Reads $expected '2.0.0' $newCommand
    Complete-Step

    Start-Step 'Rollback 1: uninstall 2.0.0, and end every process as a restart would'
    $newFolder = Join-Path $modules 'Strongbox\2.0.0'
    Assert ([IO.Directory]::Exists($newFolder)) "Before the uninstall there is no folder $newFolder."
    Assert ([Environment]::GetEnvironmentVariable('Path', 'User') -like '*\Strongbox\2.0.0\bin*') 'Before the uninstall 2.0.0 is not on the user PATH.'
    Assert ([bool] (Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue)) 'Before the uninstall there is no daily task.'
    $null = Invoke-Good -NoProfile -Label '2.0.0 Uninstall-Strongbox.ps1' -Seconds 180 -In @{ repo = $repo } -Code @'
& (Join-Path $in.repo 'Uninstall-Strongbox.ps1')
'@
    Stop-Started
    Complete-Step

    Start-Step 'Rollback 2: register the old vault name again, with the script of 1.0.0'
    $null = Invoke-Good -NoProfile -Label '1.0.0 Register-StrongboxVault.ps1' -In @{ main = $main } -Code @'
& (Join-Path $in.main 'Register-StrongboxVault.ps1')
$null = Get-SecretVault -Name Strongbox -ErrorAction Stop
'@
    Complete-Step

    Start-Step 'AC4: -Reverse killed partway and run again ends with every value matching'
    $restarted = '-WindowsStarted (Get-Date)'
    $reverse = "-Reverse -ManifestPath `$in.manifest $restarted"
    $reached = Join-Path $work 'reverse-reached'
    # The third write to the old vault waits to be killed, so two are done and the others are not.
    $killed = Start-Shell -NoProfile -In @{ tool = $tool; manifest = $manifest; reached = $reached } -Code @'
$global:writes = 0
function global:Set-Secret {
    $global:writes++
    if ($global:writes -eq 3) {
        [IO.File]::WriteAllText($in.reached, '')
        Start-Sleep -Seconds 300
        exit 3
    }
    Microsoft.PowerShell.SecretManagement\Set-Secret @args
}
& $in.tool -Reverse -ManifestPath $in.manifest -WindowsStarted (Get-Date)
exit $LASTEXITCODE
'@
    Wait-ForFile $reached 120 $killed
    Stop-Process -Id $killed.Process.Id -Force
    $null = $killed.Process.WaitForExit(15000)
    $null = Receive-Shell $killed 5 '-Reverse, killed at its third write'
    $note = Get-Content -LiteralPath $freezeNote -Raw | ConvertFrom-Json
    Assert ([bool] $note.reverseBegun) 'freeze.json does not say that -Reverse had begun.'
    $run = Invoke-Tool 'CompareOnly after the kill' '-CompareOnly' 1
    Assert ($run.Text -match 'Value differs|Only in the new store') 'Nothing is left to write, so -Reverse was not cut off partway.'
    $null = Invoke-Tool '-Reverse run again' $reverse
    $run = Invoke-Tool 'CompareOnly in a new process' '-CompareOnly' 1
    Assert ($run.Text -match 'Only in the old vault: tools\.RehearsalRemoved') 'The removed name was not listed.'
    Assert ($run.Text -match 'Mismatches: 1\.') 'Something differs besides the removed name.'
    # What the main session does with the names that -Reverse lists: remove them, and add manifest entries.
    $null = Invoke-Good -NoProfile -Label 'Remove the name that was removed after the freeze' -Code @'
Remove-Secret -Name tools.RehearsalRemoved -Vault Strongbox -ErrorAction Stop
'@
    $rows = @(Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json | Where-Object newName -NE 'tools.RehearsalRemoved')
    $rows += foreach ($name in 'tools.RehearsalAdded', 'tools.RehearsalAddedToo', $appKey) {
        @{ oldName = $null; newName = $name; purpose = "Made up: $name"; status = 'keep' }
    }
    ConvertTo-Json -InputObject $rows -Depth 4 | Set-Content -LiteralPath $manifest -Encoding utf8
    $run = Invoke-Tool 'CompareOnly with every value back' '-CompareOnly'
    Assert ($run.Text -match 'Mismatches: 0\.') 'Not every value matches.'
    Assert-RotationDays
    Assert (-not (Test-ReadOnly) -and -not [IO.File]::Exists($freezeNote)) 'The old vault is still frozen.'
    Complete-Step

    Start-Step 'AC5: after the rollback, a new shell runs 1.0.0 and reads every secret'
    $null = Invoke-Good -NoProfile -Label '1.0.0 Install-StrongboxPrerequisites.ps1' -Seconds 300 -In @{ main = $main } -Code @'
& (Join-Path $in.main 'Install-StrongboxPrerequisites.ps1')
'@
    Assert-Reads $expected '1.0.0' (Join-Path $main 'bin\strongbox.ps1')
    Complete-Step

    Start-Step 'AC6: no 2.0.0 folder, PATH entry, profile command or daily task remains'
    $left = @(
        if ([IO.Directory]::Exists($newFolder)) { "folder $newFolder" }
        Get-ChildItem -LiteralPath (Join-Path $modules 'Strongbox') -Force | Where-Object Name -Match '\A(2\.|\.new-|\.old-)' | ForEach-Object { "folder $($_.FullName)" }
        foreach ($scope in 'User', 'Machine') {
            if ([Environment]::GetEnvironmentVariable('Path', $scope) -like '*\Strongbox\2.0.0*') { "$scope PATH entry" }
        }
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) { "daily task '$taskName'" }
        $run = Invoke-Good -Label 'The profile of a new shell' -Code @'
ConvertTo-Json @{ text = "$(Get-Content -LiteralPath $PROFILE -Raw)" } | Set-Content -LiteralPath $in.result
'@
        if ($run.Result.text -like '*\2.0.0\*') { 'a line of the profile' }
    )
    Assert (-not $left) "Left behind: $($left -join ', ')."
    Complete-Step

    Stop-Started
    Write-Host 'PASS: the whole rehearsal'
    exit 0
} catch {
    Write-Host '::endgroup::'
    Write-Host "::error::$step failed: $($_.Exception.Message)"
    Write-Host "Line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())"
    try { Show-State } catch { Write-Host "The state could not be shown: $($_.Exception.Message)" }
    try { Stop-Started } catch { Write-Host "Not every process could be ended: $($_.Exception.Message)" }
    exit 1
}
