#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Nothing here may reach a real location. Install and uninstall run only through Invoke-Script, which gives them throwaway
# folders, a throwaway registry key and stand-ins for winget, the PowerShell Gallery and the scheduled tasks.

BeforeAll {
    $script:saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'PATH', 'CLAUDECODE') { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    $env:CLAUDECODE = $null
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:pwsh = Join-Path $PSHOME 'pwsh.exe'
    $script:git = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $script:bash = 'bin\bash.exe', '..\bin\bash.exe', '..\..\bin\bash.exe' | ForEach-Object { [IO.Path]::GetFullPath($_, $git) } | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
    if (-not $bash) { throw 'Git Bash was not found.' }
    $script:blockStart, $script:blockEnd = '# >>> Strongbox CLI >>>', '# <<< Strongbox CLI <<<'
    . (Join-Path $root 'ui' 'Get-StrongboxPageServer.ps1')

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function New-Source {
        # A copy of the checkout, whose web page has a host name without a certificate, and whose install reads a made-up
        # PATH in the place of the one for the whole PC, which could have age on it.
        $source = New-Folder
        foreach ($name in 'bin', 'ui', 'Strongbox') { Copy-Item -LiteralPath (Join-Path $root $name) -Destination $source -Recurse }
        foreach ($name in 'Install-Strongbox.ps1', 'Uninstall-Strongbox.ps1') { Copy-Item -LiteralPath (Join-Path $root $name) -Destination $source }
        foreach ($name in 'bin\strongbox.ps1', 'ui\Start-StrongboxUi.ps1') {
            $path = Join-Path $source $name
            $text = [IO.File]::ReadAllText($path)
            [regex]::Matches($text, "'strongbox\.local'") | Should -HaveCount 1
            [IO.File]::WriteAllText($path, $text.Replace("'strongbox.local'", "'page.invalid'"))
        }
        $path = Join-Path $source 'Install-Strongbox.ps1'
        $text = [IO.File]::ReadAllText($path)
        $machine = "[Environment]::GetEnvironmentVariable('Path', 'Machine')"
        [regex]::Matches($text, [regex]::Escape($machine)) | Should -HaveCount 1
        [IO.File]::WriteAllText($path, $text.Replace($machine, '$env:MADE_UP_MACHINE_PATH'))
        $source
    }
    function New-Place([string] $Source = $script:source) {
        # Every location of one installation.
        $base = New-Folder
        $place = @{
            Source = $Source; Base = $base; Modules = "$base\my modules"; Profile = "$base\the profile\profile.ps1"; Home = "$base\home"
            Tools = "$base\tools"; User = "$base\user"; Log = "$base\calls.log"; Task = "$base\task.xml"
            Key = "$((Get-PSDrive TestRegistry).Root)\$([guid]::NewGuid().ToString('N'))" -replace '\A(Registry::)?HKEY_CURRENT_USER\\'
        }
        $place.Copy = Join-Path $place.Modules 'Strongbox\2.0.0'
        $place.Cli = Join-Path $place.Copy 'bin\strongbox.ps1'
        $place.Key | Should -Match '\ASoftware\\Pester\\'
        foreach ($folder in $place.Tools, "$($place.User)\AppData\Local\Temp", "$($place.User)\AppData\Roaming") { $null = New-Item -ItemType Directory -Path $folder }
        Set-Winget $place 0
        $place
    }
    function Set-Winget([hashtable] $Place, [int] $Code) {
        Set-Content -LiteralPath "$($Place.Tools)\winget.cmd" -Value "@echo winget %*>>`"$($Place.Log)`"`r`n@exit /b $Code"
    }
    function Add-Age([hashtable] $Place, [string] $Folder = $Place.Tools) { foreach ($name in 'age', 'age-keygen') { Set-Content -LiteralPath "$Folder\$name.cmd" -Value '@exit /b 0' } }
    function Add-WingetStep([hashtable] $Place, [string] $Command) {
        # Something that happens while the install runs.
        Set-Content -LiteralPath "$($Place.Tools)\winget.cmd" -Value "$Command`r`n@exit /b 0"
    }
    function Set-Break([string] $Source, [switch] $NoWayBack) {
        # The install in this source ends between its two moves. With -NoWayBack the old copy cannot be moved back either.
        $path = Join-Path $Source 'Install-Strongbox.ps1'
        $text = [IO.File]::ReadAllText($path)
        $move = '(?m)^.*\[IO\.Directory\]::Move\(\$new, \$Folder\)'
        [regex]::Matches($text, $move) | Should -HaveCount 1
        $text = [regex]::Replace($text, $move, { "throw 'made-up break'`n$($args[0].Value)" })
        if ($NoWayBack) {
            $back = '[IO.Directory]::Move($old, $Folder)'
            $text.Contains($back) | Should -BeTrue
            $text = $text.Replace($back, "throw 'made-up trouble'")
        }
        [IO.File]::WriteAllText($path, $text)
    }
    function Add-Leftovers([hashtable] $Place) {
        # What killed installs leave, and a folder of another name.
        $parent = Split-Path $Place.Copy
        foreach ($name in ".old-$('a' * 32)", ".new-$('b' * 32)") { $null = New-Item -ItemType File -Path "$parent\$name\bin\strongbox.ps1" -Value 'made-up' -Force }
        $null = New-Item -ItemType Directory -Path "$parent\.old-mine"
    }
    function Block-Profile([hashtable] $Place, [string] $Case) {
        # Makes the profile one that can be read and not written. Returns what to dispose of afterwards.
        if ($Case -eq 'is read-only') { (Get-Item -LiteralPath $Place.Profile).IsReadOnly = $true }
        else { [IO.File]::Open($Place.Profile, 'Open', 'Read', 'Read') }
    }
    function Get-Quoted([string] $Text) { "'$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Text))'" }

    function Start-Program([string] $File, [string[]] $Arguments, [hashtable] $Variables = @{}, [byte[]] $InputBytes = @()) {
        $start = [Diagnostics.ProcessStartInfo]::new($File)
        foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
        foreach ($name in $Variables.Keys) { $start.Environment[$name] = $Variables[$name] }
        $start.WorkingDirectory = $TestDrive
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
        $process = [Diagnostics.Process]::Start($start)
        try {
            $out, $errors = $process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync()
            $process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length)
            $process.StandardInput.Close()
            if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($out, $errors), 180000)) { throw 'The program did not end within 180 seconds.' }
            $process.WaitForExit()
            [pscustomobject]@{ Out = $out.Result.Replace("`r`n", "`n"); Err = $errors.Result.Replace("`r`n", "`n"); Code = $process.ExitCode }
        } finally {
            if (-not $process.HasExited) { $process.Kill($true) }
            $process.Dispose()
        }
    }
    function Get-Variables([hashtable] $Place) {
        # For a program that must not find the folders of the real user either.
        @{
            PATH = "$($Place.Tools);$PSHOME;$([Environment]::SystemDirectory);$git"; STRONGBOX_HOME = "$($Place.User)\wrong home"
            USERPROFILE = $Place.User; HOMEPATH = $Place.User; LOCALAPPDATA = "$($Place.User)\AppData\Local"; APPDATA = "$($Place.User)\AppData\Roaming"
            TEMP = "$($Place.User)\AppData\Local\Temp"; TMP = "$($Place.User)\AppData\Local\Temp"
            MADE_UP_MACHINE_PATH = "$($Place.User)\machine tools"
        }
    }
    function Invoke-Script([hashtable] $Place, [string] $Name, [string] $More = '', [string] $Gallery = 'works') {
        # In a process of its own, where aliases stand in for the commands that would change this PC. An alias wins over the
        # functions of the module ScheduledTasks, which loads by itself and would replace a function of the same name.
        # A script without these parameters would work on the real locations.
        $has = (Get-Command (Join-Path $Place.Source "$Name-Strongbox.ps1")).Parameters
        foreach ($parameter in 'ModulesPath', 'ProfilePath', 'EnvironmentKey', 'TaskName', ($Name -eq 'Install' ? 'StoreHome' : 'Port')) {
            if (-not $has.ContainsKey($parameter)) { throw "$Name-Strongbox.ps1 has no parameter $parameter, so it was not run." }
        }
        $q = @{}
        foreach ($key in 'Log', 'Task', 'Modules', 'Profile', 'Home', 'Key', 'Source') { $q[$key] = Get-Quoted $Place[$key] }
        $code = @"
`$ErrorActionPreference = 'Stop'
`$env:PSModulePath = "`$PSHOME\Modules;`$([Environment]::SystemDirectory)\WindowsPowerShell\v1.0\Modules;" + $($q.Modules)
function Add-Call(`$Text) { [IO.File]::AppendAllText($($q.Log), "`$Text``r``n") }
function Read-MadeUpTask { [CmdletBinding()] param(`$TaskPath, `$TaskName)
    if ([IO.File]::Exists($($q.Task))) { Import-Clixml -LiteralPath $($q.Task) } }
function Save-MadeUpTask { [CmdletBinding()] param(`$TaskPath, `$TaskName, `$InputObject, [switch] `$Force)
    Add-Call "register `$TaskPath`$TaskName"
    `$InputObject | Export-Clixml -LiteralPath $($q.Task) -Depth 5 }
function Remove-MadeUpTask { [CmdletBinding(SupportsShouldProcess)] param(`$TaskPath, `$TaskName)
    Add-Call "unregister `$TaskPath`$TaskName"
    [IO.File]::Delete($($q.Task)) }
function Save-MadeUpModule { [CmdletBinding()] param(`$Name, `$Version, `$Path, `$Repository, [switch] `$TrustRepository)
    Add-Call "save `$Name `$Version `$Repository `$Path"
    if ('$Gallery' -ne 'works') { throw 'made-up gallery trouble' }
    `$null = New-Item -ItemType Directory -Path "`$Path\Pode\2.14.1"
    Set-Content -LiteralPath "`$Path\Pode\2.14.1\Pode.psd1" -Value "@{ ModuleVersion = '2.14.1' }" }
`$standIns = @{ 'Get-ScheduledTask' = 'Read-MadeUpTask'; 'Register-ScheduledTask' = 'Save-MadeUpTask'; 'Unregister-ScheduledTask' = 'Remove-MadeUpTask'; 'Save-PSResource' = 'Save-MadeUpModule' }
foreach (`$command in `$standIns.Keys) { Set-Alias -Name `$command -Value `$standIns[`$command] -Scope Global -Option AllScope }
Import-Module ScheduledTasks
foreach (`$command in `$standIns.Keys) { if ((Get-Command `$command).Definition -ne `$standIns[`$command]) { throw "The real `$command would run." } }
& (Join-Path $($q.Source) '$Name-Strongbox.ps1') -ModulesPath $($q.Modules) -ProfilePath $($q.Profile) -EnvironmentKey $($q.Key) -TaskName 'Strongbox test' $More
"@
        $path = Join-Path (New-Folder) 'run.ps1'
        Set-Content -LiteralPath $path -Value $code -Encoding utf8BOM
        Start-Program $pwsh @('-NoProfile', '-File', $path) (Get-Variables $Place)
    }
    function Install([hashtable] $Place, [string] $Gallery = 'works') { Invoke-Script $Place 'Install' "-StoreHome $(Get-Quoted $Place.Home)" $Gallery }
    function Uninstall([hashtable] $Place, [int] $Port) { Invoke-Script $Place 'Uninstall' "-Port $Port" }
    function Get-Calls([hashtable] $Place) { if (Test-Path -LiteralPath $Place.Log) { Get-Content -LiteralPath $Place.Log } }

    function Get-Tree([string] $Folder) {
        # Each file with its time and content.
        if (-not (Test-Path -LiteralPath $Folder)) { return }
        Get-ChildItem -LiteralPath $Folder -Recurse -Force | Sort-Object FullName | ForEach-Object {
            "$([IO.Path]::GetRelativePath($Folder, $_.FullName))|$($_.PSIsContainer ? '' : "$($_.LastWriteTimeUtc.Ticks)|$((Get-FileHash -LiteralPath $_.FullName).Hash)")"
        }
    }
    function Get-UserValue([hashtable] $Place, [string] $Name) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Place.Key)
        if (-not $key) { return }
        try { $key.GetValue($Name, $null, 'DoNotExpandEnvironmentNames') } finally { $key.Dispose() }
    }
    function Set-UserValue([hashtable] $Place, [string] $Name, [string] $Value, [string] $Kind) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($Place.Key)
        try { $key.SetValue($Name, $Value, $Kind) } finally { $key.Dispose() }
    }
    function Get-UserKind([hashtable] $Place, [string] $Name) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Place.Key)
        try { "$($key.GetValueKind($Name))" } finally { $key.Dispose() }
    }
    function Set-Profile([hashtable] $Place, [string] $Text, [Text.Encoding] $Encoding = [Text.UTF8Encoding]::new($false)) {
        $null = [IO.Directory]::CreateDirectory((Split-Path $Place.Profile))
        [IO.File]::WriteAllText($Place.Profile, $Text, $Encoding)
    }
    function Get-Block([string] $Cli, [string] $Line = "`r`n") {
        @(
            $blockStart
            '# For what PowerShell reads from any program in this session. Strongbox writes UTF-8.'
            '[Console]::OutputEncoding = [Text.UTF8Encoding]::new()'
            "function strongbox { if (`$MyInvocation.ExpectingInput) { `$input | & $(Get-Quoted $Cli) @args } else { & $(Get-Quoted $Cli) @args } }"
            $blockEnd
        ) -join $Line
    }
    function Add-OldVersion([hashtable] $Place) {
        # A stand-in for the module folder of 1.0.0.
        $folder = Join-Path $Place.Modules 'Strongbox\1.0.0'
        $null = New-Item -ItemType Directory -Path $folder
        Set-Content -LiteralPath "$folder\Strongbox.psm1" -Value 'function Get-OldVersion { 1 }'
        Set-Content -LiteralPath "$folder\Strongbox.psd1" -Value "@{ ModuleVersion = '1.0.0'; RootModule = 'Strongbox.psm1'; FunctionsToExport = '*' }"
        $folder
    }
    function Get-FreePort {
        $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $probe.Start()
        try { $probe.LocalEndpoint.Port } finally { $probe.Stop() }
    }
    function Get-RealState {
        # What the real locations look like. The profile and the variables show only as hashes.
        $hash = { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$($args[0])"))) }
        "profile $((Test-Path -LiteralPath $PROFILE) ? (Get-FileHash -LiteralPath $PROFILE).Hash : 'none')"
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
        try { foreach ($name in $key.GetValueNames() | Sort-Object) { "$name $($key.GetValueKind($name)) $(& $hash $key.GetValue($name, $null, 'DoNotExpandEnvironmentNames'))" } } finally { $key.Dispose() }
        foreach ($folder in "$HOME\Documents\PowerShell\Modules", (Join-Path ([Environment]::GetFolderPath('MyDocuments', 'DoNotVerify')) 'PowerShell\Modules')) {
            foreach ($name in 'Strongbox', 'Pode') { "$folder\$name $(& $hash ((Get-Tree "$folder\$name") -join "`n"))" }
        }
        Get-ScheduledTask | Where-Object TaskName -Like '*Strongbox*' | ForEach-Object { "task $($_.TaskPath)$($_.TaskName)" }
    }

    $script:realState = Get-RealState
    $script:source = New-Source
}

AfterAll {
    # The page servers of the copies in the test folder, and no other.
    foreach ($row in Get-CimInstance -ClassName Win32_Process -Filter "Name = 'pwsh.exe'") {
        if ("$($row.CommandLine)".Contains("$TestDrive\")) { Stop-Process -Id $row.ProcessId -Force -ErrorAction SilentlyContinue }
    }
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
}

Describe 'Install-Strongbox.ps1' {
    It 'installs all that runs, and no file that a running checkout leaves' {
        $here = New-Source
        foreach ($name in 'ui\.token', 'ui\audit.log', 'ui\.certs\made-up.pfx', 'Strongbox\manifest-path.txt') {
            $null = New-Item -ItemType File -Path (Join-Path $here $name) -Value 'made-up' -Force
        }
        $place = New-Place $here
        $result = Install $place
        $result.Code | Should -Be 0 -Because $result.Err
        $result.Err | Should -BeExactly ''
        $wanted = & {
            'Strongbox.psd1', 'Strongbox.psm1', 'bin\strongbox', 'bin\strongbox.cmd', 'bin\strongbox.ps1'
            'ui\Get-StrongboxPageServer.ps1', 'ui\New-StrongboxCert.ps1', 'ui\Start-StrongboxUi.ps1', 'ui\public\app.js', 'ui\public\index.html', 'ui\public\styles.css'
            foreach ($name in 'Private', 'Public') { Get-ChildItem -LiteralPath (Join-Path $root "Strongbox\$name") -File | ForEach-Object { "$name\$($_.Name)" } }
        }
        $there = @(Get-ChildItem -LiteralPath $place.Copy -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($place.Copy, $_.FullName) })
        $there | Sort-Object | Should -Be @($wanted | Sort-Object)
        foreach ($name in $there) {
            $from = $name -match '\A(bin|ui)\\' ? (Join-Path $here $name) : (Join-Path $here 'Strongbox' $name)
            (Get-FileHash -LiteralPath (Join-Path $place.Copy $name)).Hash | Should -Be (Get-FileHash -LiteralPath $from).Hash -Because $name
        }
        [IO.File]::ReadAllBytes((Join-Path $place.Copy 'bin\strongbox')) | Should -Not -Contain 13
        @(Get-ChildItem -LiteralPath (Split-Path $place.Copy) -Force).Name | Should -Be '2.0.0'
    }

    It 'changes nothing the second time, with a profile that <Case>' -ForEach @(
        @{ Case = 'does not exist'; Before = $null; After = '{new}' + "`r`n" }
        @{ Case = 'is empty'; Before = ''; After = '{new}' + "`r`n" }
        @{ Case = 'has other lines'; Before = "`$a = 'é'`r`n"; After = "`$a = 'é'`r`n`r`n{new}`r`n" }
        @{ Case = 'has no line end'; Before = '$a = 1'; After = "`$a = 1`r`n`r`n{new}`r`n" }
        @{ Case = 'has the block of 1.0.0'; Before = "`n{old}`r`n"; After = "`n{new}`r`n" }
        @{ Case = 'has the block of 1.0.0 between other lines'; Before = "`$a = 1`r`n{old}`r`n`$b = 'é'"; After = "`$a = 1`r`n{new}`r`n`$b = 'é'" }
        @{ Case = 'has it twice, with line feeds only'; Before = "{old}`n`$a = 1`n{old}`n`$b = 1`n"; After = "{new}`n`$a = 1`n`$b = 1`n"; Line = "`n" }
        @{ Case = 'is UTF-16'; Before = "`$a = 'é'`r`n{old}`r`n"; After = "`$a = 'é'`r`n{new}`r`n"; Encoding = 'unicode' }
        @{ Case = 'is in an old code page'; Before = "`$a = 'é'`r`n{old}`r`n"; After = "`$a = 'é'`r`n{new}`r`n"; Encoding = 'iso-8859-1' }
    ) {
        $place = New-Place
        $lineEnd = $Line ? $Line : "`r`n"
        $old = $blockStart, "function strongbox { & 'C:\made up\bin\strongbox.ps1' @args }", $blockEnd -join $lineEnd
        $text = $Encoding ? [Text.Encoding]::GetEncoding($Encoding) : [Text.UTF8Encoding]::new($false)
        if ($null -ne $Before) { Set-Profile $place $Before.Replace('{old}', $old) $text }
        $first = Install $place
        $first.Code | Should -Be 0 -Because $first.Err
        [IO.File]::ReadAllText($place.Profile, $text) | Should -BeExactly $After.Replace('{new}', (Get-Block $place.Cli $lineEnd))
        $null = Add-Age $place
        $before = Get-Tree $place.Base
        $values = foreach ($name in 'Path', 'PSModulePath') { Get-UserValue $place $name }

        $second = Install $place
        $second.Code | Should -Be 0 -Because $second.Err
        $second.Out | Should -Not -Match 'Installed|Added|Put|Registered|Created|Stored'
        # PowerShell keeps its own notes in the folder of the user.
        @(Get-Tree $place.Base) -notmatch '\Auser\\' | Should -Be (@($before) -notmatch '\Auser\\')
        @(foreach ($name in 'Path', 'PSModulePath') { Get-UserValue $place $name }) | Should -Be $values
    }

    It 'refuses a profile with half a block, before it changes anything' {
        $place = New-Place
        Set-Profile $place "`$a = 1`r`n$blockStart`r`nfunction strongbox { }`r`n"
        $before = [IO.File]::ReadAllText($place.Profile)
        $result = Install $place
        $result.Code | Should -Be 1
        $result.Err | Should -Match 'Nothing was installed'
        [IO.File]::ReadAllText($place.Profile) | Should -BeExactly $before
        foreach ($path in $place.Modules, $place.Home, $place.Log) { Test-Path -LiteralPath $path | Should -BeFalse }
    }

    It 'repairs a copy that was changed, and clears what a killed install left' {
        $place = New-Place
        (Install $place).Code | Should -Be 0
        $names = @(Get-Tree $place.Copy) -replace '\|\d+\|', '|'
        Add-Content -LiteralPath $place.Cli -Value '# changed'
        Set-Content -LiteralPath (Join-Path $place.Copy 'Public\Old.ps1') -Value 'function Old { }'
        Remove-Item -LiteralPath (Join-Path $place.Copy 'ui\public\app.js')
        $null = New-Item -ItemType Directory -Path "$(Split-Path $place.Copy)\.new-$('0' * 32)"
        (Install $place).Code | Should -Be 0
        @(Get-Tree $place.Copy) -replace '\|\d+\|', '|' | Should -Be $names
        @(Get-ChildItem -LiteralPath (Split-Path $place.Copy) -Force).Name | Should -Be '2.0.0'
    }

    It 'clears what a killed install left, and nothing else, when the copy is there already' {
        $place = New-Place
        (Install $place).Code | Should -Be 0
        $before = Get-Tree $place.Copy
        Add-Leftovers $place
        $result = Install $place
        $result.Code | Should -Be 0 -Because $result.Err
        $result.Out | Should -Match 'is there already'
        @(Get-ChildItem -LiteralPath (Split-Path $place.Copy) -Force).Name | Sort-Object | Should -Be '.old-mine', '2.0.0'
        Get-Tree $place.Copy | Should -Be $before
    }

    It 'refuses a profile that <Case>, before it changes anything' -ForEach @(@{ Case = 'is read-only' }, @{ Case = 'another program holds open' }) {
        $place = New-Place
        Set-Profile $place "`$a = 1`r`n"
        $held = Block-Profile $place $Case
        try { $result = Install $place } finally { if ($held) { $held.Dispose() } }
        $result.Code | Should -Be 1
        $result.Err | Should -Match 'Nothing was installed'
        [IO.File]::ReadAllText($place.Profile) | Should -BeExactly "`$a = 1`r`n"
        foreach ($path in $place.Modules, $place.Home, $place.Log) { Test-Path -LiteralPath $path | Should -BeFalse }
    }

    It 'refuses a folder in the place of the profile, before it changes anything' {
        $place = New-Place
        $null = New-Item -ItemType Directory -Path $place.Profile
        $result = Install $place
        $result.Code | Should -Be 1
        $result.Err | Should -Match 'Nothing was installed'
        foreach ($path in $place.Modules, $place.Home, $place.Log) { Test-Path -LiteralPath $path | Should -BeFalse }
    }

    It 'accepts a read-only profile that needs no change' {
        $place = New-Place
        Set-Profile $place "$(Get-Block $place.Cli)`r`n"
        $null = Block-Profile $place 'is read-only'
        $result = Install $place
        $result.Code | Should -Be 0 -Because $result.Err
        $result.Out | Should -Match 'Done\.'
    }

    It 'keeps what was put in the profile while it ran, when the profile <Case> before' -ForEach @(
        @{ Case = 'was there'; Before = "`$a = 1`r`n" }
        @{ Case = 'was not there'; Before = '' }
    ) {
        $place = New-Place
        if ($Before) { Set-Profile $place $Before }
        Add-WingetStep $place "@if not exist `"$(Split-Path $place.Profile)`" mkdir `"$(Split-Path $place.Profile)`"`r`n@>>`"$($place.Profile)`" echo `$late = 1"
        $result = Install $place
        $result.Code | Should -Be 0 -Because $result.Err
        [IO.File]::ReadAllText($place.Profile) | Should -BeExactly "$Before`$late = 1`r`n`r`n$(Get-Block $place.Cli)`r`n"
    }

    It 'does the rest and says what is missing when the profile became unusable while it ran' {
        $place = New-Place
        Set-Profile $place "`$a = 1`r`n"
        Add-WingetStep $place "@>>`"$($place.Profile)`" echo # ^>^>^> Strongbox CLI ^>^>^>"
        $result = Install $place
        $result.Code | Should -Be 1
        $result.Err | Should -Match 'is installed, but'
        $result.Err | Should -Not -Match 'Nothing was installed'
        $result.Out | Should -Not -Match 'Done\.'
        [IO.File]::ReadAllText($place.Profile) | Should -BeExactly "`$a = 1`r`n$blockStart`r`n"
        Test-Path -LiteralPath $place.Cli | Should -BeTrue
        Get-UserValue $place 'Path' | Should -BeExactly "$($place.Copy)\bin"
        Test-Path -LiteralPath $place.Task | Should -BeTrue
    }

    It 'still has the old copy after a break between the two moves' {
        $here = New-Source
        $place = New-Place $here
        (Install $place).Code | Should -Be 0
        Add-Content -LiteralPath $place.Cli -Value '# changed'
        $before = Get-Tree $place.Copy
        Set-Break $here
        $result = Install $place
        $result.Code | Should -Be 1
        $result.Err | Should -Match 'made-up break'
        Get-Tree $place.Copy | Should -Be $before
        @(Get-ChildItem -LiteralPath (Split-Path $place.Copy) -Force).Name | Should -Be '2.0.0'
    }

    It 'keeps the old copy beside its place when it cannot be moved back, until an install succeeds' {
        $here = New-Source
        $place = New-Place $here
        (Install $place).Code | Should -Be 0
        Add-Content -LiteralPath $place.Cli -Value '# changed'
        $before = Get-Tree $place.Copy
        $parent = Split-Path $place.Copy
        Set-Break $here -NoWayBack
        # The second run finds what the first one left, as after a killed one.
        foreach ($run in 1, 2) {
            (Install $place).Code | Should -Be 1
            $left = @(Get-ChildItem -LiteralPath $parent -Force)
            $left.Name | Should -Match '\A\.old-[0-9a-f]{32}\z'
            $left | Should -HaveCount 1
            Get-Tree $left[0].FullName | Should -Be $before
        }
        $place.Source = $source
        (Install $place).Code | Should -Be 0
        @(Get-ChildItem -LiteralPath $parent -Force).Name | Should -Be '2.0.0'
    }

    It 'is what a new process loads by name, also with 1.0.0 beside it' {
        $place = New-Place
        $old = Add-OldVersion $place
        $before = Get-Tree $old
        (Install $place).Code | Should -Be 0
        $result = Start-Program $pwsh @('-NoProfile', '-Command', "`$env:PSModulePath = $(Get-Quoted $place.Modules); Import-Module Strongbox; (Get-Module Strongbox).Path")
        $result.Out.Trim() | Should -Be (Join-Path $place.Copy 'Strongbox.psm1') -Because $result.Err
        Get-Tree $old | Should -Be $before
    }

    It 'adds its folders to the user''s variables, and keeps the other entries as written' {
        $place = New-Place
        Set-UserValue $place 'Path' '%USERPROFILE%\made up;C:\other;' 'ExpandString'
        Set-UserValue $place 'PSModulePath' 'C:\made-up' 'String'
        (Install $place).Code | Should -Be 0
        Get-UserValue $place 'Path' | Should -BeExactly "%USERPROFILE%\made up;C:\other;$($place.Copy)\bin"
        Get-UserKind $place 'Path' | Should -Be 'ExpandString'
        Get-UserValue $place 'PSModulePath' | Should -BeExactly "C:\made-up;$($place.Modules)"
        Get-UserKind $place 'PSModulePath' | Should -Be 'String'
    }

    It 'gives PowerShell a command that works with arguments and with a pipeline' {
        $place = New-Place
        (Install $place).Code | Should -Be 0
        $variables = @{ STRONGBOX_HOME = $place.Home }
        $script = ". $(Get-Quoted $place.Profile); 'made-up-é' | strongbox set made.key - --purpose 'a é'; strongbox get tools.StrongboxSelfTest; strongbox list; [Console]::OutputEncoding.WebName; exit `$LASTEXITCODE"
        $result = Start-Program $pwsh @('-NoProfile', '-Command', $script) $variables
        $result.Err | Should -BeExactly ''
        $result.Out | Should -Match "Set 'made\.key'\.\nTHIS IS A SAFE TEST VALUE - NOT A REAL SECRET\n(.|\n)*made\.key.* a é *\n(.|\n)*utf-8"
    }

    It 'works from Bash with its bin folder on PATH and the checkout renamed' {
        $here = New-Source
        $place = New-Place $here
        (Install $place).Code | Should -Be 0
        Rename-Item -LiteralPath $here -NewName "$(Split-Path $here -Leaf)-renamed"
        Test-Path -LiteralPath $here | Should -BeFalse
        $variables = @{ PATH = "$($place.Copy)\bin;$PSHOME;$git;$([Environment]::SystemDirectory)"; STRONGBOX_HOME = $place.Home }
        $list = Start-Program $bash @('-c', 'strongbox list') $variables
        $list.Code | Should -Be 0 -Because $list.Err
        $list.Out | Should -Match 'tools\.StrongboxSelfTest'
        $port = Get-FreePort
        $start = Start-Program $bash @('-c', "strongbox serve start --port $port") $variables
        try {
            $start.Code | Should -Be 0 -Because $start.Err
            $start.Out | Should -Match "is running on http://127\.0\.0\.1:$port "
            (Invoke-WebRequest -Uri "http://127.0.0.1:$port/" -UseBasicParsing).StatusCode | Should -Be 200
            $id = (Get-StrongboxPageServer -Port $port).Process.Id
            (Get-CimInstance Win32_Process -Filter "ProcessId = $id").CommandLine | Should -Match ([regex]::Escape($place.Copy))
        } finally { $stop = Start-Program $bash @('-c', "strongbox serve stop --port $port") $variables }
        $stop.Out | Should -Match 'was stopped'
    }

    Context 'the daily task' {
        BeforeAll {
            $tree = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Install-Strongbox.ps1'), [ref] $null, [ref] $null)
            $found = $tree.Find({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'New-StrongboxDailyTask' }, $true)
            . ([scriptblock]::Create($found.Extent.Text))
        }

        It 'is defined to run the installed command each day, without a window, in the session of the user' {
            Mock Register-ScheduledTask { throw 'called' }
            $task = New-StrongboxDailyTask -CliPath 'C:\made up\bin\strongbox.ps1'
            Should -Invoke Register-ScheduledTask -Times 0 -Exactly
            @($task.Actions).Count | Should -Be 1
            $task.Actions[0].Execute | Should -Be (Join-Path ([Environment]::SystemDirectory) 'conhost.exe')
            $task.Actions[0].Arguments | Should -Match '\A--headless "([^"]+\\pwsh\.exe)" -NoProfile -File "C:\\made up\\bin\\strongbox\.ps1" backup daily\z'
            $shell = [regex]::Match($task.Actions[0].Arguments, '"([^"]+)"').Groups[1].Value
            Test-Path -LiteralPath $shell | Should -BeTrue
            $shell | Should -Not -Match 'Microsoft\.PowerShell_\d'
            @($task.Triggers).Count | Should -Be 1
            $task.Triggers[0].CimClass.CimClassName | Should -Be 'MSFT_TaskDailyTrigger'
            $task.Triggers[0].DaysInterval | Should -Be 1
            $task.Triggers[0].StartBoundary | Should -Match '\A\d{4}-\d\d-\d\dT12:00:00\z'
            $task.Settings.Hidden | Should -BeTrue
            $task.Settings.StartWhenAvailable | Should -BeTrue
            $task.Settings.DisallowStartIfOnBatteries | Should -BeFalse
            $task.Settings.StopIfGoingOnBatteries | Should -BeFalse
            "$($task.Principal.LogonType)" | Should -Be 'Interactive'
            "$($task.Principal.RunLevel)" | Should -Be 'Limited'
            $task.Principal.UserId | Should -Be "$env:USERDOMAIN\$env:USERNAME"
        }

        It 'runs the command line that its action names' {
            # The same call with a made-up script in the place of the installed command.
            $folder = New-Folder
            Set-Content -LiteralPath "$folder\strongbox.ps1" -Value '[IO.File]::WriteAllText("$PSScriptRoot\ran.txt", "$args")'
            $action = (New-StrongboxDailyTask -CliPath "$folder\strongbox.ps1").Actions[0]
            $process = Start-Process -FilePath $action.Execute -ArgumentList $action.Arguments -PassThru
            $process.WaitForExit(60000) | Should -BeTrue
            [IO.File]::ReadAllText("$folder\ran.txt") | Should -BeExactly 'backup daily'
        }

        It 'is registered once, and again when it was changed' {
            $place = New-Place
            (Install $place).Code | Should -Be 0
            @(Get-Calls $place) -match 'register' | Should -Be 'register \Strongbox test'
            (Import-Clixml -LiteralPath $place.Task).Actions[0].Arguments | Should -Match ([regex]::Escape($place.Cli))
            (Install $place).Code | Should -Be 0
            @(@(Get-Calls $place) -match 'register').Count | Should -Be 1
            $task = Import-Clixml -LiteralPath $place.Task
            $task.Actions[0].Arguments = 'made-up'
            $task | Export-Clixml -LiteralPath $place.Task -Depth 5
            (Install $place).Code | Should -Be 0
            @(@(Get-Calls $place) -match 'register').Count | Should -Be 2
        }
    }

    Context 'the store' {
        It 'is made with the self-test secret, which is not replaced' {
            $place = New-Place
            (Install $place).Out | Should -Match 'Created an empty store'
            $record = @(Get-ChildItem -LiteralPath "$($place.Home)\store" -File)
            $record.Name | Should -Be 's_tools.strongboxselftest.json'
            $before = [IO.File]::ReadAllText($record.FullName)
            (Install $place).Code | Should -Be 0
            [IO.File]::ReadAllText($record.FullName) | Should -BeExactly $before
        }

        It 'is not made when <Left> shows that there was one' -ForEach @(@{ Left = 'config.json' }, @{ Left = 'backups\made-up.age' }) {
            $place = New-Place
            $null = New-Item -ItemType File -Path (Join-Path $place.Home $Left) -Force
            $before = Get-Tree $place.Home
            $result = Install $place
            $result.Code | Should -Be 0 -Because $result.Err
            $result.Out | Should -Match 'The store is gone'
            $result.Out | Should -Match 'strongbox backup restore <file>'
            Get-Tree $place.Home | Should -Be $before
            Test-Path -LiteralPath $place.Cli | Should -BeTrue
        }

        It 'leaves a damaged self-test secret alone, and finishes' {
            $place = New-Place
            $path = Join-Path $place.Home 'store\s_tools.strongboxselftest.json'
            $null = New-Item -ItemType File -Path $path -Value 'made-up' -Force
            $result = Install $place
            $result.Code | Should -Be 0 -Because $result.Err
            $result.Out | Should -Match 'could not be checked or stored'
            [IO.File]::ReadAllText($path) | Should -BeExactly 'made-up'
        }
    }

    Context 'age and Pode' {
        It 'installs both when they are absent' {
            $place = New-Place
            $result = Install $place
            $calls = @(Get-Calls $place)
            @($calls -match '\Awinget') | Should -HaveCount 1
            $calls -match '\Awinget' | Should -Match 'winget install --id FiloSottile\.age --exact --source winget .*--accept-package-agreements --accept-source-agreements --disable-interactivity'
            $calls -match '\Asave' | Should -Be "save Pode [2.14.1] PSGallery $($place.Modules)"
            $result.Out | Should -Not -Match 'off until'
        }

        It 'installs neither when they are there' {
            $place = New-Place
            Add-Age $place
            $null = New-Item -ItemType File -Path "$($place.Modules)\Pode\2.14.1\Pode.psd1" -Value "@{ ModuleVersion = '2.14.1' }" -Force
            (Install $place).Code | Should -Be 0
            @(Get-Calls $place) | Should -Be 'register \Strongbox test'
        }

        It 'asks for a new shell when age came on the PATH of <Case> after this one was started' -ForEach @(
            @{ Case = 'the user'; Folder = 'new tools' }, @{ Case = 'the whole PC'; Folder = 'machine tools' }
        ) {
            $place = New-Place
            Set-Winget $place 5
            Add-Age $place (New-Item -ItemType Directory -Path "$($place.User)\$Folder").FullName
            if ($Case -eq 'the user') { Set-UserValue $place 'Path' '%USERPROFILE%\new tools' 'ExpandString' }
            $result = Install $place
            $result.Code | Should -Be 0 -Because $result.Err
            $result.Out | Should -Match 'age is there.*Start a new shell'
            $result.Out | Should -Not -Match 'Backups are off'
            @(Get-Calls $place) -match '\Awinget' | Should -BeNullOrEmpty
        }

        It 'finishes and says that backups are off when winget <Case>' -ForEach @(@{ Case = 'is missing' }, @{ Case = 'is refused' }) {
            $place = New-Place
            if ($Case -eq 'is missing') { Remove-Item -LiteralPath "$($place.Tools)\winget.cmd" } else { Set-Winget $place 5 }
            $result = Install $place
            $result.Code | Should -Be 0 -Because $result.Err
            $result.Out | Should -Match 'Backups are off until age is there'
            $result.Out | Should -Match ($Case -eq 'is missing' ? 'winget was not found' : 'exit code 5')
            [IO.File]::ReadAllText($place.Profile) | Should -Match ([regex]::Escape($blockStart))
            @(Get-Calls $place) -match '\Aregister' | Should -HaveCount 1
        }

        It 'finishes and says that the web page is off when the Gallery fails' {
            $place = New-Place
            $result = Install $place 'fails'
            $result.Code | Should -Be 0 -Because $result.Err
            $result.Out | Should -Match 'The web page is off until the module Pode is there.*made-up gallery trouble'
            @(Get-Calls $place) -match '\Aregister' | Should -HaveCount 1
        }
    }
}

Describe 'Uninstall-Strongbox.ps1' {
    It 'takes away what was installed, and leaves the store, the backups, 1.0.0 and another page server' {
        $place = New-Place
        $old = Add-OldVersion $place
        Set-Profile $place "`$a = 1`r`n"
        Set-UserValue $place 'Path' '%USERPROFILE%\made up;C:\other' 'ExpandString'
        (Install $place).Code | Should -Be 0
        $null = New-Item -ItemType File -Path "$($place.Home)\backups\made-up.age" -Value 'made-up' -Force
        $port, $second = (Get-FreePort), (Get-FreePort)
        $variables = @{ STRONGBOX_HOME = $place.Home }
        foreach ($each in $port, $second) {
            $start = Start-Program $pwsh @('-NoProfile', '-File', $place.Cli, 'serve', 'start', '--port', $each) $variables
            $start.Code | Should -Be 0 -Because $start.Err
        }
        $ids = foreach ($each in $port, $second) { (Get-StrongboxPageServer -Port $each).Process.Id }
        $homeBefore, $oldBefore = (Get-Tree $place.Home), (Get-Tree $old)
        try {
            $result = Uninstall $place $port
            $result.Code | Should -Be 0 -Because $result.Err
            Get-Process -Id $ids[0] -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            Get-StrongboxPageServer -Port $port | Should -BeNullOrEmpty
            (Get-StrongboxPageServer -Port $second).Process.Id | Should -Be $ids[1]
            Test-Path -LiteralPath $place.Copy | Should -BeFalse
            [IO.File]::ReadAllText($place.Profile) | Should -BeExactly "`$a = 1`r`n"
            Get-UserValue $place 'Path' | Should -BeExactly '%USERPROFILE%\made up;C:\other'
            Get-UserKind $place 'Path' | Should -Be 'ExpandString'
            Test-Path -LiteralPath $place.Task | Should -BeFalse
            Get-Tree $place.Home | Should -Be $homeBefore
            Get-Tree $old | Should -Be $oldBefore
            Test-Path -LiteralPath "$($place.Modules)\Pode\2.14.1\Pode.psd1" | Should -BeTrue
            Get-UserValue $place 'PSModulePath' | Should -BeExactly $place.Modules

            $again = Uninstall $place $port
            $again.Code | Should -Be 0 -Because $again.Err
            $again.Out | Should -Not -Match 'Removed'
        } finally { $last = Start-Program $pwsh @('-NoProfile', '-File', (Join-Path $source 'bin\strongbox.ps1'), 'serve', 'stop', '--port', $second) $variables }
        $last.Out | Should -Match 'was stopped'
    }

    It 'removes what a killed install left, and nothing else, when the copy <Case>' -ForEach @(@{ Case = 'is there' }, @{ Case = 'is gone' }) {
        $place = New-Place
        if ($Case -eq 'is there') { (Install $place).Code | Should -Be 0 }
        Add-Leftovers $place
        $result = Uninstall $place (Get-FreePort)
        $result.Code | Should -Be 0 -Because $result.Err
        $parent = Split-Path $place.Copy
        @(Get-ChildItem -LiteralPath $parent -Force).Name | Should -Be '.old-mine'
        Remove-Item -LiteralPath "$parent\.old-mine"
        $null = New-Item -ItemType Directory -Path "$parent\.new-$('c' * 32)"
        (Uninstall $place (Get-FreePort)).Code | Should -Be 0
        Test-Path -LiteralPath $parent | Should -BeFalse
    }

    It 'finishes when what a killed install left is in use, and says which folder that is' {
        $place = New-Place
        Add-Leftovers $place
        $left = "$(Split-Path $place.Copy)\.old-$('a' * 32)"
        $held = [IO.File]::Open("$left\bin\strongbox.ps1", 'Open', 'Read', 'None')
        try { $result = Uninstall $place (Get-FreePort) } finally { $held.Dispose() }
        $result.Code | Should -Be 0 -Because $result.Err
        $result.Out | Should -Match "$([regex]::Escape($left)) could not be removed"
        $result.Out | Should -Match 'Done\.'
    }

    It 'removes the block from a profile that <Case>' -ForEach @(
        @{ Case = 'has lines on both sides'; Text = "`$a = 'é'`n{block}`n`$b = 1`n"; Rest = "`$a = 'é'`n`$b = 1`n"; Encoding = 'utf-8' }
        @{ Case = 'is UTF-16'; Text = "`$a = 'é'`n`n{block}`n"; Rest = "`$a = 'é'`n"; Encoding = 'unicode' }
        @{ Case = 'also has the block of another copy'; Text = "{block}`n$('# >>> Strongbox CLI >>>')`nother`n$('# <<< Strongbox CLI <<<')`n"; Rest = "# >>> Strongbox CLI >>>`nother`n# <<< Strongbox CLI <<<`n"; Encoding = 'utf-8' }
    ) {
        $place = New-Place
        $text8 = $Encoding -eq 'utf-8' ? [Text.UTF8Encoding]::new($false) : [Text.Encoding]::GetEncoding($Encoding)
        Set-Profile $place $Text.Replace('{block}', (Get-Block $place.Cli "`n")) $text8
        $result = Uninstall $place (Get-FreePort)
        $result.Code | Should -Be 0 -Because $result.Err
        [IO.File]::ReadAllText($place.Profile, $text8) | Should -BeExactly $Rest
    }

    It 'removes nothing when the page server cannot be stopped' {
        $here = New-Source
        $place = New-Place $here
        (Install $place).Code | Should -Be 0
        Set-Content -LiteralPath (Join-Path $here 'bin\strongbox.ps1') -Value 'exit 1'
        $before = Get-Tree $place.Modules
        $result = Uninstall $place (Get-FreePort)
        $result.Code | Should -Be 1
        $result.Err | Should -Match 'Nothing was removed'
        Get-Tree $place.Modules | Should -Be $before
        Test-Path -LiteralPath $place.Task | Should -BeTrue
    }

    It 'removes nothing when the profile <Case>' -ForEach @(@{ Case = 'is read-only' }, @{ Case = 'another program holds open' }) {
        $place = New-Place
        (Install $place).Code | Should -Be 0
        $before = @(Get-Tree $place.Modules) + @(Get-UserValue $place 'Path') + [IO.File]::ReadAllText($place.Profile)
        $held = Block-Profile $place $Case
        try { $result = Uninstall $place (Get-FreePort) } finally { if ($held) { $held.Dispose() } }
        $result.Code | Should -Be 1
        $result.Err | Should -Match 'Nothing was removed'
        $result.Out | Should -BeExactly ''
        @(Get-Tree $place.Modules) + @(Get-UserValue $place 'Path') + [IO.File]::ReadAllText($place.Profile) | Should -Be $before
        Test-Path -LiteralPath $place.Task | Should -BeTrue
    }

    It 'leaves the daily task of another copy, and says so' {
        $place = New-Place
        (Install $place).Code | Should -Be 0
        $task = Import-Clixml -LiteralPath $place.Task
        $task.Actions[0].Arguments = $task.Actions[0].Arguments.Replace($place.Copy, 'C:\made up\Strongbox\2.0.0')
        $task | Export-Clixml -LiteralPath $place.Task -Depth 5
        $result = Uninstall $place (Get-FreePort)
        $result.Code | Should -Be 0 -Because $result.Err
        $result.Out | Should -Match "Left the daily task 'Strongbox test'"
        Test-Path -LiteralPath $place.Task | Should -BeTrue
        @(Get-Calls $place) -match '\Aunregister' | Should -BeNullOrEmpty
        Test-Path -LiteralPath $place.Copy | Should -BeFalse
    }

    It 'removes a link in the place of the copy, and not what it leads to' {
        $place = New-Place
        $target = New-Folder
        Set-Content -LiteralPath "$target\kept.txt" -Value 'made-up'
        $null = New-Item -ItemType Directory -Path (Split-Path $place.Copy)
        $null = New-Item -ItemType Junction -Path $place.Copy -Target $target
        $result = Uninstall $place (Get-FreePort)
        $result.Code | Should -Be 0 -Because $result.Err
        Test-Path -LiteralPath $place.Copy | Should -BeFalse
        Test-Path -LiteralPath "$target\kept.txt" | Should -BeTrue
    }

    It 'looks at ports 443 and 80 when none is given' {
        $tree = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Uninstall-Strongbox.ps1'), [ref] $null, [ref] $null)
        ($tree.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Port' }).DefaultValue.SafeGetValue() | Should -Be 443, 80
    }
}

Describe 'Both scripts, with every location given' {
    It 'write nowhere else' {
        $here = New-Source
        $place = New-Place $here
        $sourceBefore = Get-Tree $here
        foreach ($run in { Install $place }, { Uninstall $place (Get-FreePort) }) {
            $result = & $run
            $result.Code | Should -Be 0 -Because $result.Err
            $result.Out | Should -Match 'Done\.'
            Get-Tree $here | Should -Be $sourceBefore
            # The folders of the user of that process. PowerShell and .NET keep notes of their own there.
            @(Get-ChildItem -LiteralPath $place.User -Recurse -File -Force | Where-Object FullName -NotMatch '\\AppData\\Local\\(Microsoft\\|Temp\\__PSScriptPolicyTest_)').FullName | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath $place.Base).Name | Should -BeIn 'my modules', 'the profile', 'home', 'tools', 'user', 'calls.log', 'task.xml'
        }
    }

    It 'left the real locations as they were, in every test above' {
        Get-RealState | Should -Be $realState
    }
}
