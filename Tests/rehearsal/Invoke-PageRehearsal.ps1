#Requires -Version 7.0
<#
.SYNOPSIS
    Rehearses the web page across the switch from Strongbox 1.0.0 to 2.0.0 and back, then over HTTPS, on a fresh GitHub runner.
.DESCRIPTION
    It installs and uninstalls in the real user profile, resets SecretStore and makes a certificate, so it runs only on
    GitHub Actions. The tag v1-secretstore has to be in the clone. SecretManagement, SecretStore, Pode and age have to be
    there already. Every value it stores or prints is made up. Ends with 0 when every step passed, else with 1.
#>
if ($env:GITHUB_ACTIONS -cne 'true') {
    [Console]::Error.WriteLine('Refused: this rehearsal changes the user profile, resets SecretStore and makes a certificate, so it runs only on GitHub Actions.')
    exit 1
}
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
$work = Join-Path $env:RUNNER_TEMP 'page-rehearsal'
$main = Join-Path $work 'main'
$plain = Join-Path $work 'plain'
$project = Join-Path $work 'project'
$manifest = Join-Path $main 'manifest.json'
$tool = Join-Path $repo 'tools\Move-FromSecretStore.ps1'
$storeFile = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerShell\secretmanagement\localstore\storefile'
$storeHome = Join-Path $env:LOCALAPPDATA 'Strongbox'
$modules = Join-Path $HOME 'Documents\PowerShell\Modules'
$oldCli = Join-Path $main 'bin\strongbox.ps1'
$newCli = Join-Path $modules 'Strongbox\2.0.0\bin\strongbox.ps1'
$slug = 'example/rehearsal'
$oldToken = 'made-up-old-page-token'
$newToken = 'made-up-new-page-token'
$hostName = 'strongbox.local'
$reload = 'This page is from before the switch. Press Ctrl+F5.'

$started = [Collections.Generic.HashSet[int]]::new()
$step = 'start'
$count = 0

. (Join-Path $repo 'ui\Get-StrongboxPageServer.ps1')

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

function Assert-SameSet([object[]] $Got, [object[]] $Wanted, [string] $What) {
    Assert ($Wanted.Count -gt 0) "${What}: nothing is expected, so nothing would be checked."
    $left, $right = $Got, $Wanted | ForEach-Object { (@($_ | ForEach-Object { "$_".ToLowerInvariant() }) | Sort-Object) -join ', ' }
    Assert ($left -ceq $right) "${What}: got [$left], expected [$right]."
}

function Get-UserModulePath {
    # Windows gives a new process the user's value, or the machine's when the user has none. pwsh adds the rest only then.
    [Environment]::GetEnvironmentVariable('PSModulePath', 'User') ?? [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
}

function Start-Shell {
    # A new pwsh process that runs $Code, with $in holding $In. It gets the user's PATH as it is now, and has
    # nothing on stdin, so that nothing can answer a prompt.
    param([string] $Code, [hashtable] $In = @{}, [switch] $NoProfile)
    $script:count++
    $base = Join-Path $work "shell-$script:count"
    $In.result = "$base.result.json"
    ConvertTo-Json -InputObject $In -Depth 6 | Set-Content -LiteralPath "$base.in.json" -Encoding utf8
    $head = "`$in = Get-Content -LiteralPath '$base.in.json' -Raw | ConvertFrom-Json"
    Set-Content -LiteralPath "$base.ps1" -Value "$head`n$Code" -Encoding utf8
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    foreach ($word in @(if ($NoProfile) { '-NoProfile' }) + '-NonInteractive', '-File', "$base.ps1") { $info.ArgumentList.Add($word) }
    $info.WorkingDirectory = $plain
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.Environment['Path'] = "$env:Path;$([Environment]::GetEnvironmentVariable('Path', 'User'))"
    $info.Environment['NO_COLOR'] = '1'
    $info.Environment['PSModulePath'] = Get-UserModulePath
    $process = [Diagnostics.Process]::Start($info)
    $null = $script:started.Add($process.Id)
    $process.StandardInput.Close()
    [pscustomobject]@{
        Process = $process; Result = $In.result
        Out = $process.StandardOutput.ReadToEndAsync(); Err = $process.StandardError.ReadToEndAsync()
    }
}

function Invoke-Shell {
    # Runs a shell to its end, at most $Seconds, and prints what it said. With -MayBeLate, one that is late is ended and
    # reported as such instead of failing the rehearsal.
    param([string] $Label, [string] $Code, [hashtable] $In = @{}, [switch] $NoProfile, [int] $Seconds = 120, [switch] $MayBeLate)
    $shell = Start-Shell -Code $Code -In $In -NoProfile:$NoProfile
    $isLate = -not $shell.Process.WaitForExit($Seconds * 1000)
    if ($isLate) { $shell.Process.Kill($true); $null = $shell.Process.WaitForExit(10000) }
    $text = @(foreach ($task in $shell.Out, $shell.Err) { if ($task.Wait(20000)) { $task.Result.TrimEnd() } }) -join "`n"
    $code = $shell.Process.ExitCode
    Write-Host "--- $Label (exit $code)"
    if ($text.Trim()) { Write-Host $text.Trim() }
    Assert ($MayBeLate -or -not $isLate) "'$Label' did not end within $Seconds seconds."
    $result = if ([IO.File]::Exists($shell.Result)) { Get-Content -LiteralPath $shell.Result -Raw | ConvertFrom-Json }
    [pscustomobject]@{ Exit = $code; Text = $text; Result = $result; Late = $isLate }
}

function Invoke-Good {
    # A shell that has to end with 0.
    param([string] $Label, [string] $Code, [hashtable] $In = @{}, [switch] $NoProfile, [int] $Seconds = 120)
    $run = Invoke-Shell -Label $Label -Code $Code -In $In -NoProfile:$NoProfile -Seconds $Seconds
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

$runStrongbox = @'
$failed = $false
try {
    $words = [string[]] $in.words
    & $command @words *>&1 | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { $failed = $true }; Write-Host "$_" }
} catch { Write-Host "$_"; exit 1 }
if ($failed) { exit 1 }
'@

function Invoke-Strongbox {
    # 'strongbox <words>' in a new shell, through the command in the profile. Returns what it printed.
    param([string[]] $Words)
    (Invoke-Good -Label "strongbox $($Words[0]) $($Words[1])" -In @{ words = $Words } -Code "`$command = 'strongbox'`n$runStrongbox").Text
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
ConvertTo-Json -Depth 4 @{ rows = @($found); command = $command } | Set-Content -LiteralPath $in.result
'@
    Assert $run.Result.command.Contains($CommandPath, [StringComparison]::OrdinalIgnoreCase) "The command 'strongbox' does not run $CommandPath."
    $read = @($run.Result.rows)
    Assert ($read.Count -eq $Expected.Count) "$($read.Count) secrets were read, not $($Expected.Count)."
    $wrong = @(foreach ($row in $read) {
            if (-not [string]::Equals($row.value, $Expected[$row.key], 'Ordinal')) {
                "$($row.key): read '$($row.value)', expected '$($Expected[$row.key])'. $($row.problem)"
            }
        })
    Assert (-not $wrong) ($wrong -join "`n")
    Write-Host "$($read.Count) secrets read with the expected value."
}

function Stop-Started {
    # Ends what this script started, and what those processes started, such as a backup in the background.
    $all = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'")
    do {
        $found = @($all | Where-Object {
                $_.ProcessId -ne $PID -and -not $script:started.Contains([int] $_.ProcessId) -and
                ($script:started.Contains([int] $_.ParentProcessId) -or "$($_.CommandLine)" -match 'strongbox\.ps1|Start-StrongboxUi')
            })
        foreach ($each in $found) { $null = $script:started.Add([int] $each.ProcessId) }
    } while ($found)
    foreach ($each in $all) {
        if ($each.ProcessId -ne $PID -and $script:started.Contains([int] $each.ProcessId)) {
            Stop-Process -Id $each.ProcessId -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $each.ProcessId -Timeout 15 -ErrorAction SilentlyContinue
        }
    }
}

function Get-Listener([int[]] $Ports) {
    # What keeps a server off these ports of 127.0.0.1.
    Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in $Ports -and $_.LocalAddress -in '127.0.0.1', '0.0.0.0', '::' } |
        ForEach-Object { "port $($_.LocalPort): $((Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName) (PID $($_.OwningProcess))" }
}

function Assert-NoPageServer([string] $When) {
    # A process that was just ended can hold its socket for a moment.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ((@(Get-StrongboxPageServer) -or @(Get-Listener 443, 80)) -and $clock.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 200 }
    $servers = @(Get-StrongboxPageServer)
    Assert ($servers.Count -eq 0) "$When, a page server runs: PID $($servers.Process.Id -join ', ')."
    $held = @(Get-Listener 443, 80)
    Assert ($held.Count -eq 0) "$When, something listens: $($held -join '; ')."
    Write-Host "$When, no page server runs and nothing listens on 443 or 80."
}

function Get-OnePageServer([string] $Script) {
    # The one page server, which has to be the one of the given script.
    $servers = @(Get-StrongboxPageServer)
    Assert ($servers.Count -eq 1) "$($servers.Count) page servers run, not 1."
    $line = (Get-CimInstance Win32_Process -Filter "ProcessId = $($servers[0].Process.Id)").CommandLine
    Assert $line.Contains($Script, [StringComparison]::OrdinalIgnoreCase) "The page server does not run ${Script}: $line"
    $null = $script:started.Add($servers[0].Process.Id)
    $servers[0]
}

function New-Client {
    param([Net.Security.RemoteCertificateValidationCallback] $Check)
    $handler = [Net.Http.SocketsHttpHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    if ($Check) { $handler.SslOptions.RemoteCertificateValidationCallback = $Check }
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds(60)
    $client
}

$client = New-Client

function Send-Request {
    param([string] $Path, [string] $Method = 'GET', [object] $Body, [string] $Token, [string] $Scheme = 'http',
        [int] $Port = 80, [string] $HostHeader, [Net.Http.HttpClient] $With = $script:client)
    $request = [Net.Http.HttpRequestMessage]::new($Method, "${Scheme}://127.0.0.1:$Port$Path")
    try {
        if ($HostHeader) { $request.Headers.Host = $HostHeader }
        if ($Token) { $null = $request.Headers.TryAddWithoutValidation('Authorization', "Bearer $Token") }
        if ($null -ne $Body) { $request.Content = [Net.Http.StringContent]::new((ConvertTo-Json -InputObject $Body -Depth 4), [Text.Encoding]::UTF8, 'application/json') }
        $answer = $With.SendAsync($request).GetAwaiter().GetResult()
        try {
            $text = $answer.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $json = $null
            if ("$($answer.Content.Headers.ContentType)" -like 'application/json*') { $json = ConvertFrom-Json $text -DateKind String -NoEnumerate }
            [pscustomobject]@{ Status = [int] $answer.StatusCode; Text = $text; Json = $json; Location = $answer.Headers.Location }
        } finally { $answer.Dispose() }
    } finally { $request.Dispose() }
}

function Send-Page {
    # One of the new page's five actions.
    param([string] $Action, [hashtable] $Body = @{}, [int] $Status = 200)
    $answer = Send-Request "/api/page/$Action" -Method POST -Body $Body -Token $newToken
    Assert ($answer.Status -eq $Status) "The page's '$Action' answered $($answer.Status), not ${Status}: $($answer.Text)"
    $answer.Json
}

function Start-OldPage {
    # The 1.0.0 page, from the checkout of the tag, with a made-up token so that it prints none.
    Set-Content -LiteralPath (Join-Path $main 'ui\.token') -Value $oldToken -NoNewline
    $script:count++
    $out, $err = "out", "err" | ForEach-Object { Join-Path $work "old-page-$script:count.$_" }
    $process = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList '-NoProfile', '-File', "`"$(Join-Path $main 'ui\Start-StrongboxUi.ps1')`"" `
        -Environment @{ PSModulePath = (Get-UserModulePath); NO_COLOR = '1' } -WorkingDirectory $plain -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $null = $script:started.Add($process.Id)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $problem = 'it did not answer within 90 seconds'
    while ($clock.Elapsed.TotalSeconds -lt 90) {
        if ($process.HasExited) { $problem = "it ended with exit code $($process.ExitCode)"; break }
        try { if ((Send-Request '/').Status -eq 200) { $null = Get-OnePageServer (Join-Path $main 'ui\Start-StrongboxUi.ps1'); return } } catch [Net.Http.HttpRequestException], [Threading.Tasks.TaskCanceledException] { }
        Start-Sleep -Milliseconds 500
    }
    foreach ($file in $out, $err) {
        $stream = [IO.FileStream]::new($file, 'Open', 'Read', 'ReadWrite, Delete')
        try { Write-Host ([IO.StreamReader]::new($stream).ReadToEnd()) } finally { $stream.Dispose() }
    }
    throw "The 1.0.0 page did not start: $problem."
}

function Get-OldList {
    $answer = Send-Request '/api/secrets' -Token $oldToken
    Assert ($answer.Status -eq 200) "The 1.0.0 page's list answered $($answer.Status): $($answer.Text)"
    @($answer.Json | ForEach-Object name)
}

function Assert-OldReveal([string] $Name, [string] $Value) {
    $answer = Send-Request "/api/secrets/$([uri]::EscapeDataString($Name))/reveal" -Token $oldToken
    Assert ($answer.Status -eq 200) "The 1.0.0 page's reveal of $Name answered $($answer.Status): $($answer.Text)"
    Assert ([string]::Equals($answer.Json.value, $Value, 'Ordinal')) "The 1.0.0 page reveals $Name as '$($answer.Json.value)', expected '$Value'."
}

function Get-GlobalName { @($script:expected.Keys | Where-Object { $_ -notlike '*::*' }) }

function Get-StoreHash { (Get-FileHash -LiteralPath $storeFile).Hash }

function Set-PageToken([string] $At, [string] $Token) {
    # What 'strongbox serve token' writes. A runner has no terminal to run it at.
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Token)))
    [IO.File]::WriteAllText((Join-Path $At 'page-token.json'), (ConvertTo-Json @{ hash = $hash; made = '2026-01-01T00:00:00Z' }))
}

function Get-ReadLine {
    $path = Join-Path $storeHome 'reads.log'
    if ([IO.File]::Exists($path)) { [IO.File]::ReadAllLines($path) | ForEach-Object { ConvertFrom-Json $_ } }
}

function Get-Certificate([string] $StoreName) {
    Get-ChildItem "Cert:\CurrentUser\$StoreName" | Where-Object { $_.Subject -eq "CN=$hostName" -and $_.NotAfter -gt (Get-Date) }
}

function Show-State {
    Write-Host '--- State'
    Write-Host "storefile: $([IO.File]::Exists($storeFile) ? "$([IO.File]::GetAttributes($storeFile)), $(Get-StoreHash)" : 'absent')"
    Write-Host "Page servers: $(@(Get-StrongboxPageServer | ForEach-Object { "PID $($_.Process.Id) on $($_.Port)" }) -join ', ')"
    Write-Host "Listening on 443 or 80: $(@(Get-Listener 443, 80) -join '; ')"
    foreach ($folder in $storeHome, (Join-Path $modules 'Strongbox')) {
        Write-Host "${folder}:"
        if ([IO.Directory]::Exists($folder)) { Get-ChildItem -LiteralPath $folder -Recurse -Depth 1 -Force | ForEach-Object { Write-Host "  $($_.FullName)" } }
    }
}

# What each secret has to read as. A project's secret is named NAME::owner/repo.
$expected = [ordered]@{
    'tools.StrongboxSelfTest'         = 'THIS IS A SAFE TEST VALUE - NOT A REAL SECRET'
    'tools.RehearsalPlain'            = 'made-up-plain-1'
    'tools.RehearsalDrift'            = 'made-up-drift-1'
    'tools.RehearsalRemoved'          = 'made-up-removed-1'
    'personal.RehearsalOdd'           = 'made up: "quotes", $dollar; `tick é and spaces'
    "personal.RehearsalScoped::$slug" = 'made-up-scoped-1'
}

if ([IO.File]::Exists($storeFile)) {
    [Console]::Error.WriteLine('Refused: there is a SecretStore file already, so this is not a fresh machine. Nothing was changed.')
    exit 1
}

try {
    Start-Step 'Set up: ports 443 and 80 free, and no certificate for the page'
    # The runner image can hold port 80 with its web server.
    if (@(Get-Listener 443, 80) -and (Get-Service W3SVC -ErrorAction SilentlyContinue).Status -eq 'Running') { Stop-Service W3SVC -Force }
    Assert-NoPageServer 'Before anything'
    Assert (-not @(Get-Certificate My)) "There is a certificate for $hostName already, so the pages would not run over plain HTTP."
    Complete-Step

    Start-Step 'Set up: SecretStore without a password, and 1.0.0 from the tag'
    $documents = [Environment]::GetFolderPath('MyDocuments', 'DoNotVerify')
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
        if ($owner) { $words += '--scope', 'project', '--project', $owner }
        $null = Invoke-Strongbox $words
    }
    # The 1.0.0 page's edit of an entry needs it to have usedBy.
    $rows = @(foreach ($key in $expected.Keys) {
            $name, $owner = $key -split '::', 2
            $row = [ordered]@{ oldName = $null; newName = $name; usedBy = @('rehearsal'); purpose = "Made up: $name"; status = 'keep' }
            if ($owner) { $row.scope = 'project'; $row.project = $owner }
            $row
        })
    ConvertTo-Json -InputObject $rows -Depth 4 | Set-Content -LiteralPath $manifest -Encoding utf8
    Assert-Reads $expected '1.0.0' $oldCli
    Complete-Step

    Start-Step 'T6.1: move, then the running 1.0.0 page changes one secret and adds one'
    $null = Invoke-Tool 'Move' '-ManifestPath $in.manifest'
    Start-OldPage
    Assert-SameSet (Get-OldList) (Get-GlobalName) "The 1.0.0 page's list"
    $expected['tools.RehearsalDrift'] = 'made-up-drift-2'
    $expected['tools.RehearsalPageOld'] = 'made-up-old-page-1'
    foreach ($name in 'tools.RehearsalDrift', 'tools.RehearsalPageOld') {
        $answer = Send-Request '/api/secrets' -Method POST -Token $oldToken -Body @{ name = $name; value = $expected[$name] }
        Assert ($answer.Status -eq 200 -and $answer.Json.ok) "The 1.0.0 page did not save ${name}: $($answer.Status) $($answer.Text)"
        Assert-OldReveal $name $expected[$name]
    }
    Complete-Step

    Start-Step 'AC1: T6.3 step 1 stops the page, freezes, compares and moves again'
    $null = Get-OnePageServer (Join-Path $main 'ui\Start-StrongboxUi.ps1')
    $null = Invoke-Strongbox 'serve', 'stop'
    Assert-NoPageServer 'After the stop'
    $null = Invoke-Tool 'Freeze' '-Freeze'
    $frozen = Get-StoreHash
    $run = Invoke-Tool 'CompareOnly after the freeze' '-CompareOnly' 1
    Assert ($run.Text -match 'Value differs: tools\.RehearsalDrift') "The comparison did not name the secret the page changed."
    Assert ($run.Text -match 'Only in the old vault: tools\.RehearsalPageOld') "The comparison did not name the secret the page added."
    Assert ($run.Text -match 'Mismatches: 2\.') 'The comparison found something else too.'
    # A backup that the move started may still write into the home folder.
    Stop-Started
    [IO.Directory]::Delete((Join-Path $storeHome 'store'), $true)
    $null = Invoke-Tool 'Move again' '-ManifestPath $in.manifest'
    $run = Invoke-Tool 'CompareOnly in a new process' '-CompareOnly'
    Assert ($run.Text -match 'Mismatches: 0\.') 'The second move does not match the old vault.'
    Assert-NoPageServer 'After step 1'
    Assert ((Get-StoreHash) -eq $frozen) 'storefile changed since the freeze.'
    Complete-Step

    Start-Step 'T6.3 step 2: install 2.0.0, compare, and start the new page'
    $null = Invoke-Good -NoProfile -Label '2.0.0 Install-Strongbox.ps1' -Seconds 300 -In @{ repo = $repo } -Code @'
& (Join-Path $in.repo 'Install-Strongbox.ps1')
'@
    $run = Invoke-Tool 'CompareOnly after the install' '-CompareOnly'
    Assert ($run.Text -match 'Mismatches: 0\.') 'The new store does not match the old vault after the install.'
    Set-PageToken $storeHome $newToken
    $said = Invoke-Strongbox 'serve', 'start'
    Assert ($said -match 'The web page is running on http://') "'serve start' did not give an http address."
    $null = Get-OnePageServer (Join-Path $modules 'Strongbox\2.0.0\ui\Start-StrongboxUi.ps1')
    # T6.3 step 6, as in the cutover rehearsal.
    $null = Invoke-Good -NoProfile -Label 'Unregister the old vault name' -Code @'
Unregister-SecretVault -Name Strongbox -ErrorAction Stop
'@
    Complete-Step

    Start-Step 'AC2: the new page lists and reveals every secret, with one page line in reads.log for each'
    $list = Send-Page list
    Assert-SameSet @($list.secrets | ForEach-Object name) @($expected.Keys) "The new page's list"
    $before = @(Get-ReadLine).Count
    foreach ($key in $expected.Keys) {
        $value = (Send-Page reveal @{ name = $key }).value
        Assert ([string]::Equals($value, $expected[$key], 'Ordinal')) "The new page reveals $key as '$value', expected '$($expected[$key])'."
    }
    $lines = @(Get-ReadLine | Select-Object -Skip $before)
    $lines | ForEach-Object { Write-Host "reads.log: $($_.use) $($_.name)" }
    Assert (-not @($lines | Where-Object use -CNE 'page')) 'A reveal was logged with another use than page.'
    Assert-SameSet @($lines | ForEach-Object name) @($expected.Keys) 'The page lines in reads.log'
    Complete-Step

    Start-Step 'AC3: the four requests of the old page script each get the reload sentence'
    # A tab left open sends them with the token of the old page.
    $store = { Get-ChildItem -LiteralPath (Join-Path $storeHome 'store') -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.Name) $((Get-FileHash -LiteralPath $_.FullName).Hash)" } }
    $storeBefore = @(& $store) -join "`n"
    Assert ([bool] $storeBefore) 'The store has no file.'
    $readsBefore = @(Get-ReadLine).Count
    $answer = Send-Request '/api/secrets' -Token $oldToken
    Assert ($answer.Status -eq 200 -and @($answer.Json).Count -eq 1 -and @($answer.Json)[0].name -ceq $reload) "GET list: $($answer.Status) $($answer.Text)"
    $answer = Send-Request '/api/secrets/tools.RehearsalPlain/reveal' -Token $oldToken
    Assert ($answer.Status -eq 200 -and $answer.Json.value -ceq $reload) "GET reveal: $($answer.Status) $($answer.Text)"
    $answer = Send-Request '/api/secrets' -Method POST -Token $oldToken -Body @{ name = 'tools.RehearsalPlain'; value = 'made-up-from-old-tab' }
    Assert ($answer.Status -eq 410 -and $answer.Json.error -ceq $reload) "POST: $($answer.Status) $($answer.Text)"
    $answer = Send-Request '/api/secrets/tools.RehearsalPlain' -Method DELETE -Token $oldToken
    Assert ($answer.Status -eq 410 -and $answer.Json.error -ceq $reload) "DELETE: $($answer.Status) $($answer.Text)"
    Assert ((@(& $store) -join "`n") -ceq $storeBefore) 'A request of the old page changed the store.'
    Assert (@(Get-ReadLine).Count -eq $readsBefore) 'A request of the old page read a value.'
    Write-Host 'All four got the reload sentence, and nothing was read or changed.'
    Complete-Step

    Start-Step 'The new page changes one secret, adds one, copies it and removes one'
    $expected['tools.RehearsalPlain'] = 'made up: "changed" on the new page é'
    $expected['tools.RehearsalPageNew'] = 'made-up-new-page-1'
    $null = Send-Page save @{ name = 'tools.RehearsalPlain'; mode = 'edit'; value = $expected['tools.RehearsalPlain'] }
    $null = Send-Page save @{ name = 'tools.RehearsalPageNew'; mode = 'add'; value = $expected['tools.RehearsalPageNew']; owner = 'tools'; purpose = 'Made up' }
    $null = Send-Page copy @{ name = 'tools.RehearsalPageNew' }
    Assert ((Get-Clipboard -Raw) -ceq $expected['tools.RehearsalPageNew']) 'The clipboard does not hold the copied value.'
    $null = Send-Page remove @{ name = 'tools.RehearsalRemoved' }
    $expected.Remove('tools.RehearsalRemoved')
    $null = Send-Page reveal @{ name = 'tools.RehearsalRemoved' } -Status 404
    foreach ($name in 'tools.RehearsalPlain', 'tools.RehearsalPageNew') {
        Assert ((Send-Page reveal @{ name = $name }).value -ceq $expected[$name]) "The new page does not reveal what it saved as $name."
    }
    Assert-SameSet @((Send-Page list).secrets | ForEach-Object name) @($expected.Keys) "The new page's list after the changes"
    Assert-Reads $expected '2.0.0' $newCli
    Complete-Step

    Start-Step 'AC4: the rollback stops the new page'
    $null = Get-OnePageServer (Join-Path $modules 'Strongbox\2.0.0\ui\Start-StrongboxUi.ps1')
    $null = Invoke-Good -NoProfile -Label '2.0.0 Uninstall-Strongbox.ps1' -Seconds 180 -In @{ repo = $repo } -Code @'
& (Join-Path $in.repo 'Uninstall-Strongbox.ps1')
'@
    # Before anything else is ended, so that only the uninstall can have stopped it.
    Assert-NoPageServer 'After the uninstall'
    Stop-Started
    $null = Invoke-Good -NoProfile -Label '1.0.0 Register-StrongboxVault.ps1' -In @{ main = $main } -Code @'
& (Join-Path $in.main 'Register-StrongboxVault.ps1')
$null = Get-SecretVault -Name Strongbox -ErrorAction Stop
'@
    $null = Invoke-Tool '-Reverse after a restart' '-Reverse -ManifestPath $in.manifest -WindowsStarted (Get-Date)'
    $run = Invoke-Tool 'CompareOnly in a new process' '-CompareOnly' 1
    Assert ($run.Text -match 'Only in the old vault: tools\.RehearsalRemoved') 'The removed name was not listed.'
    Assert ($run.Text -match 'Mismatches: 1\.') 'Something differs besides the removed name.'
    # What the main session does with the names that -Reverse lists: remove them, and add manifest entries.
    $null = Invoke-Good -NoProfile -Label 'Remove the name that was removed after the freeze' -Code @'
Remove-Secret -Name tools.RehearsalRemoved -Vault Strongbox -ErrorAction Stop
'@
    $rows = @(Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json | Where-Object newName -NE 'tools.RehearsalRemoved')
    $rows += @{ oldName = $null; newName = 'tools.RehearsalPageNew'; usedBy = @('rehearsal'); purpose = 'Made up'; status = 'keep' }
    ConvertTo-Json -InputObject $rows -Depth 4 | Set-Content -LiteralPath $manifest -Encoding utf8
    $run = Invoke-Tool 'CompareOnly with every value back' '-CompareOnly'
    Assert ($run.Text -match 'Mismatches: 0\.') 'Not every value matches.'
    $null = Invoke-Good -NoProfile -Label '1.0.0 Install-StrongboxPrerequisites.ps1' -Seconds 300 -In @{ main = $main } -Code @'
& (Join-Path $in.main 'Install-StrongboxPrerequisites.ps1')
'@
    Assert-Reads $expected '1.0.0' $oldCli
    Complete-Step

    Start-Step 'AC4: after the rollback, the 1.0.0 page reveals the changed secret and the added one'
    Start-OldPage
    Assert-SameSet (Get-OldList) (Get-GlobalName) "The 1.0.0 page's list after the rollback"
    foreach ($name in Get-GlobalName) { Assert-OldReveal $name $expected[$name] }
    Write-Host "The 1.0.0 page reveals every global secret, tools.RehearsalPlain and tools.RehearsalPageNew among them."
    $null = Invoke-Strongbox 'serve', 'stop'
    Assert-NoPageServer 'After the last stop of the 1.0.0 page'
    Stop-Started
    Complete-Step

    Start-Step 'HTTPS: a certificate, made and if possible trusted by New-StrongboxCert.ps1'
    $trust = Invoke-Shell -NoProfile -Label 'New-StrongboxCert.ps1' -Seconds 90 -MayBeLate -In @{ repo = $repo } -Code @'
try { & (Join-Path $in.repo 'ui\New-StrongboxCert.ps1') } catch { Write-Host "$_"; exit 1 }
'@
    Assert ($trust.Late -or $trust.Exit -eq 0) "New-StrongboxCert.ps1 ended with exit code $($trust.Exit)."
    $made = @(Get-Certificate My)
    Assert ($made.Count -eq 1) "$($made.Count) certificates for $hostName are in CurrentUser\My, not 1."
    $thumbprint = $made[0].Thumbprint
    $isTrusted = -not $trust.Late
    if ($isTrusted) {
        Assert (@(Get-Certificate Root).Thumbprint -contains $thumbprint) 'New-StrongboxCert.ps1 ended well, and the certificate is not in CurrentUser\Root.'
        Write-Host 'REPORT: New-StrongboxCert.ps1 made and trusted the certificate without a question.'
    } else {
        Write-Host "::warning::Trusting the certificate without a question was not possible on this runner: it did not end in time, so Windows probably asked. The certificate is in CurrentUser\My, and the page is checked against its thumbprint."
    }
    Complete-Step

    Start-Step 'HTTPS: the new page lists and reveals a made-up secret, and port 80 leads to it'
    Add-Type -TypeDefinition @'
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;
public static class PinnedCertificate {
    public static string Thumbprint;
    public static int Accepted;
    public static bool Check(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors errors) {
        X509Certificate2 given = certificate as X509Certificate2;
        bool isIt = given != null && given.Thumbprint == Thumbprint && (errors & SslPolicyErrors.RemoteCertificateNameMismatch) == 0;
        if (isIt) { Accepted++; }
        return isIt;
    }
}
'@
    $check = [Delegate]::CreateDelegate([Net.Security.RemoteCertificateValidationCallback], [PinnedCertificate].GetMethod('Check'))
    $throwaway = Join-Path $work 'https-home'
    $env:STRONGBOX_HOME = $throwaway
    $null = Invoke-Good -NoProfile -Label 'A throwaway home' -In @{ repo = $repo } -Code @'
$module = Import-Module (Join-Path $in.repo 'Strongbox\Strongbox.psd1') -PassThru
& $module { Initialize-StrongboxStore }
'@
    Set-PageToken $throwaway $newToken
    $run = Invoke-Good -NoProfile -Label 'serve start, from the checkout' -In @{ words = @('serve', 'start'); cli = (Join-Path $repo 'bin\strongbox.ps1') } -Code "`$command = `$in.cli`n$runStrongbox"
    Assert ($run.Text -match 'The web page is running on https://') "'serve start' did not give an https address."
    $server = Get-OnePageServer (Join-Path $repo 'ui\Start-StrongboxUi.ps1')
    Assert ($server.Port -eq 443) "The page listens on port $($server.Port), not 443."

    $secure = @{ Scheme = 'https'; Port = 443; HostHeader = $hostName; Token = $newToken; Method = 'POST' }
    [PinnedCertificate]::Thumbprint = '0' * 40
    $isRefused = $false
    try { $null = Send-Request '/api/page/list' -Body @{} -With (New-Client $check) @secure } catch [Net.Http.HttpRequestException] { $isRefused = $true }
    Assert $isRefused 'The client accepted the server although another thumbprint was expected.'
    [PinnedCertificate]::Thumbprint = $thumbprint
    $pinned = New-Client $check
    $value = 'made-up-https-1'
    $answer = Send-Request '/api/page/save' -Body @{ name = 'tools.RehearsalHttps'; mode = 'add'; value = $value; owner = 'tools'; purpose = 'Made up' } -With $pinned @secure
    Assert ($answer.Status -eq 200) "save over HTTPS: $($answer.Status) $($answer.Text)"
    $answer = Send-Request '/api/page/list' -Body @{} -With $pinned @secure
    Assert ($answer.Status -eq 200) "list over HTTPS: $($answer.Status) $($answer.Text)"
    Assert-SameSet @($answer.Json.secrets | ForEach-Object name) @('tools.RehearsalHttps') 'The list over HTTPS'
    $answer = Send-Request '/api/page/reveal' -Body @{ name = 'tools.RehearsalHttps' } -With $pinned @secure
    Assert ($answer.Status -eq 200 -and $answer.Json.value -ceq $value) "reveal over HTTPS: $($answer.Status) $($answer.Text)"
    Assert ([PinnedCertificate]::Accepted -gt 0) "The server's certificate was never checked."
    Write-Host "Saved, listed and revealed over https://127.0.0.1 as $hostName, against the certificate $thumbprint."
    if ($isTrusted) {
        $answer = Send-Request '/' -Scheme https -Port 443 -HostHeader $hostName -With (New-Client)
        Assert ($answer.Status -eq 200) "With the default check of certificates the page answered $($answer.Status)."
        Write-Host 'The default check of certificates accepts the server too.'
    }
    $answer = Send-Request '/' -HostHeader $hostName
    Assert ($answer.Status -eq 302 -and $answer.Location) "Port 80 answered $($answer.Status), not a redirect."
    $to = [uri] $answer.Location
    Assert ($to.Scheme -eq 'https' -and $to.Host -eq $hostName -and $to.Port -eq 443) "Port 80 leads to $to."
    Write-Host "Port 80 leads to $to"
    $null = Invoke-Good -NoProfile -Label 'serve stop' -In @{ words = @('serve', 'stop'); cli = (Join-Path $repo 'bin\strongbox.ps1') } -Code "`$command = `$in.cli`n$runStrongbox"
    Assert-NoPageServer 'After the stop of the HTTPS page'
    Complete-Step

    Stop-Started
    Write-Host 'PASS: the whole page rehearsal'
    exit 0
} catch {
    Write-Host '::endgroup::'
    Write-Host "::error::$step failed: $($_.Exception.Message)"
    Write-Host "Line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())"
    try { Show-State } catch { Write-Host "The state could not be shown: $($_.Exception.Message)" }
    try { Stop-Started } catch { Write-Host "Not every process could be ended: $($_.Exception.Message)" }
    exit 1
}
