#Requires -Version 7.0
<#
.SYNOPSIS
    Installs a complete copy of Strongbox for the current user. Running it again repairs the copy, or changes nothing.
.DESCRIPTION
    Copies the module, the command line and the web page to <ModulesPath>\Strongbox\<version>, so that nothing depends on
    this folder afterwards. An older version beside it stays.

    Then it creates the store and the secret tools.StrongboxSelfTest when they are absent, installs age through winget and
    the module Pode from the PowerShell Gallery when they are absent, puts the command 'strongbox' in the PowerShell profile
    and its folder on the user's PATH, and registers a hidden daily task that runs 'strongbox backup daily'.
.PARAMETER ModulesPath
    The folder for PowerShell modules. It is added to the user's PSModulePath when PowerShell does not look there by itself.
.PARAMETER StoreHome
    The home folder to set up. The installed command does not remember it: it uses STRONGBOX_HOME, or the default folder.
.PARAMETER EnvironmentKey
    The registry key below HKEY_CURRENT_USER that holds the user's environment variables.
#>
param(
    [ValidateNotNullOrEmpty()][string] $ModulesPath = (Join-Path $HOME 'Documents\PowerShell\Modules'),
    [ValidateNotNullOrEmpty()][string] $ProfilePath = $PROFILE,
    [string] $StoreHome,
    [ValidateNotNullOrEmpty()][string] $EnvironmentKey = 'Environment',
    [ValidateNotNullOrEmpty()][string] $TaskName = 'Strongbox daily backup'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$podeVersion = '2.14.1'
$blockStart = '# >>> Strongbox CLI >>>'
$blockEnd = '# <<< Strongbox CLI <<<'

function Write-Problem {
    param([string] $Text)
    Write-Host $Text -ForegroundColor Yellow
}

function Get-SourceFile {
    # Each file of the installed copy, by its path there. What a running checkout leaves, such as an old page token, is not one.
    $files = [ordered]@{}
    $add = {
        param($From, $Items, $To)
        foreach ($item in $Items) { $files[$To + [IO.Path]::GetRelativePath($From, $item.FullName)] = $item.FullName }
    }
    $module, $bin, $ui = 'Strongbox', 'bin', 'ui' | ForEach-Object { Join-Path $PSScriptRoot $_ }
    & $add $module (Get-Item -LiteralPath (Join-Path $module 'Strongbox.psd1'), (Join-Path $module 'Strongbox.psm1')) ''
    & $add $module (Get-ChildItem -LiteralPath (Join-Path $module 'Public'), (Join-Path $module 'Private') -Filter '*.ps1' -File) ''
    & $add $bin (Get-Item -LiteralPath (Join-Path $bin 'strongbox'), (Join-Path $bin 'strongbox.cmd'), (Join-Path $bin 'strongbox.ps1')) 'bin\'
    & $add $ui (Get-ChildItem -LiteralPath $ui -Filter '*.ps1' -File) 'ui\'
    & $add $ui (Get-ChildItem -LiteralPath (Join-Path $ui 'public') -Recurse -File) 'ui\'
    $files
}

function Test-SameCopy {
    param([Collections.IDictionary] $Files, [string] $Folder)
    if (-not [IO.Directory]::Exists($Folder)) { return $false }
    $there = @([IO.Directory]::GetFiles($Folder, '*', 'AllDirectories') | ForEach-Object { [IO.Path]::GetRelativePath($Folder, $_) })
    if ($there.Count -ne $Files.Count) { return $false }
    foreach ($name in $there) {
        if (-not $Files.Contains($name)) { return $false }
        if ((Get-FileHash -LiteralPath (Join-Path $Folder $name)).Hash -ne (Get-FileHash -LiteralPath $Files[$name]).Hash) { return $false }
    }
    $true
}

function Remove-Leftover {
    # What killed installs left beside the copy, of the kinds given.
    param([string] $Parent, [string] $Kinds)
    foreach ($left in [IO.Directory]::GetDirectories($Parent)) {
        if ([IO.Path]::GetFileName($left) -match "\A\.($Kinds)-[0-9a-f]{32}\z") { try { [IO.Directory]::Delete($left, $true) } catch { } }
    }
}

function Install-Copy {
    # The new copy is made beside the old one and then takes its place, so no shell loads half of it.
    param([Collections.IDictionary] $Files, [string] $Folder)
    $parent = [IO.Path]::GetDirectoryName($Folder)
    $null = [IO.Directory]::CreateDirectory($parent)
    $id = [guid]::NewGuid().ToString('N')
    $new, $old = "$parent\.new-$id", "$parent\.old-$id"
    try {
        foreach ($name in $Files.Keys) {
            $path = Join-Path $new $name
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            # Copying a file would take along the mark that Windows puts on downloaded ones.
            [IO.File]::WriteAllBytes($path, [IO.File]::ReadAllBytes($Files[$name]))
        }
        if ([IO.Directory]::Exists($Folder)) { [IO.Directory]::Move($Folder, $old) }
        [IO.Directory]::Move($new, $Folder)
    } finally {
        # Also runs after Ctrl+C, which can come between the two moves.
        if (-not [IO.Directory]::Exists($Folder) -and [IO.Directory]::Exists($old)) { try { [IO.Directory]::Move($old, $Folder) } catch { } }
        # An old copy goes only when there is one in its place. What stays now, also of a killed run, goes at the next install.
        Remove-Leftover $parent ([IO.Directory]::Exists($Folder) ? 'new|old' : 'new')
    }
}

function Initialize-Home {
    param([object] $Module)
    $storeHome = & $Module { Get-StrongboxHome }
    if (-not [IO.Directory]::Exists((Join-Path $storeHome 'store'))) {
        if ([IO.Directory]::Exists($storeHome) -and [IO.Directory]::GetFileSystemEntries($storeHome).Count) {
            Write-Problem "The store is gone: '$storeHome' has files of Strongbox, but no folder 'store'. No empty one was made in its place. To restore a backup, run 'strongbox backup restore <file>' with the newest file in '$(Join-Path $storeHome 'backups')'. If there is none, get the one on the backup host first, with 'strongbox backup fetch'."
            return
        }
        & $Module { Initialize-StrongboxStore }
        Write-Host "Created an empty store in $storeHome."
    }
    try {
        # The record itself, because a name can also stand for the secret of the project in the current folder.
        if (& $Module { Get-StrongboxRecord -Name 'tools.StrongboxSelfTest' }) { return }
        & $Module {
            Set-StrongboxSecret -Name 'tools.StrongboxSelfTest' -Value 'THIS IS A SAFE TEST VALUE - NOT A REAL SECRET' -Owner 'tools' -Purpose 'Made up, for trying out commands. Safe to show' -IfAbsent
        }
        Write-Host "Stored the made-up secret 'tools.StrongboxSelfTest', for trying out commands."
    } catch { Write-Problem "The secret 'tools.StrongboxSelfTest' could not be checked or stored: $($_.Exception.Message)" }
}

function Test-Age {
    param([object] $Module, [string] $SearchPath)
    $before = $env:PATH
    try {
        $env:PATH = $SearchPath
        $null = & $Module { Find-StrongboxTool -Tool age; Find-StrongboxTool -Tool age-keygen }
        $true
    } catch { $false } finally { $env:PATH = $before }
}

function Get-NewShellPath {
    # The PATH that a shell started now gets. That of this process is as old as the process.
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($EnvironmentKey)
    try { $user = $key ? [string]$key.GetValue('Path', '') : '' } finally { if ($key) { $key.Dispose() } }
    [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + $user
}

function Install-Age {
    param([object] $Module)
    if (Test-Age $Module $env:PATH) { return }
    if (Test-Age $Module (Get-NewShellPath)) {
        Write-Host 'age is there, but this shell was started before it was. Start a new shell to use it.'
        return
    }
    $problem = $null
    if (Get-Command winget -CommandType Application -ErrorAction Ignore) {
        Write-Host 'Installing age...'
        try {
            & winget install --id FiloSottile.age --exact --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Host
            if ($LASTEXITCODE) { $problem = "winget ended with exit code $LASTEXITCODE" }
        } catch { $problem = "winget could not be started ($($_.Exception.GetBaseException().GetType().Name))" }
    } else { $problem = 'winget was not found' }
    if ($problem) {
        Write-Problem "Backups are off until age is there, and it could not be installed: $problem. Install it with 'winget install FiloSottile.age', or put age.exe and age-keygen.exe in a folder on the PATH."
    } else { Write-Host 'Installed age. Shells and programs find it once they are started again.' }
}

function Install-Pode {
    $manifest = Join-Path $ModulesPath "Pode\$podeVersion\Pode.psd1"
    if ([IO.File]::Exists($manifest) -or (Get-Module -ListAvailable -Name Pode | Where-Object Version -GE ([version]$podeVersion))) { return }
    Write-Host "Installing Pode $podeVersion..."
    $problem = $null
    try {
        $null = Save-PSResource -Name Pode -Version "[$podeVersion]" -Path $ModulesPath -Repository PSGallery -TrustRepository -ErrorAction Stop
        if (-not [IO.File]::Exists($manifest)) { $problem = 'it did not arrive' }
    } catch { $problem = $_.Exception.Message }
    if ($problem) {
        Write-Problem "The web page is off until the module Pode is there, and it could not be installed: $problem. Install it with 'Install-PSResource Pode -Version $podeVersion'."
    } else { Write-Host "Installed Pode $podeVersion." }
}

function Open-Profile {
    # For reading and writing. Until it is closed, no other program can write it.
    param([IO.FileMode] $Mode)
    [IO.File]::Open($ProfilePath, $Mode, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
}

function Read-Profile {
    param([IO.Stream] $File)
    $memory = [IO.MemoryStream]::new()
    if ($File) { $File.CopyTo($memory) } elseif ([IO.File]::Exists($ProfilePath)) { $memory.Write([IO.File]::ReadAllBytes($ProfilePath)) }
    $bytes = $memory.ToArray()
    # One character for each byte, so that text in any encoding goes back as it was. UTF-16 is known by its mark.
    $mark = $bytes.Count -ge 2 ? ($bytes[0] * 256 + $bytes[1]) : 0
    $encoding = $mark -eq 0xFFFE ? [Text.Encoding]::Unicode : ($mark -eq 0xFEFF ? [Text.Encoding]::BigEndianUnicode : [Text.Encoding]::Latin1)
    @{ Text = $encoding.GetString($bytes); Encoding = $encoding }
}

function Get-ProfileWithBlock {
    # The profile's text with exactly one block, in the place of the first one it had.
    param([hashtable] $Current, [string] $CliPath)
    $text = $Current.Text
    $line = $text.Contains("`n") -and -not $text.Contains("`r`n") ? "`n" : "`r`n"
    $path = "'$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($CliPath))'"
    $block = @(
        $blockStart
        '# For what PowerShell reads from any program in this session. Strongbox writes UTF-8.'
        '[Console]::OutputEncoding = [Text.UTF8Encoding]::new()'
        "function strongbox { if (`$MyInvocation.ExpectingInput) { `$input | & $path @args } else { & $path @args } }"
        $blockEnd
    ) -join $line
    if ($Current.Encoding -eq [Text.Encoding]::Latin1) { $block = [Text.Encoding]::Latin1.GetString([Text.Encoding]::UTF8.GetBytes($block)) }

    $start, $end = [regex]::Escape($blockStart), [regex]::Escape($blockEnd)
    $found = [regex]::Matches($text, "(?s)$start(?:(?!$start).)*?$end(\r?\n)?")
    $rest = $text
    for ($i = $found.Count - 1; $i -ge 0; $i--) { $rest = $rest.Remove($found[$i].Index, $found[$i].Length) }
    if ($rest.Contains($blockStart) -or $rest.Contains($blockEnd)) {
        throw "the profile '$ProfilePath' has only one end of a Strongbox block. Delete what is left of the block, which starts with '$blockStart' and ends with '$blockEnd', and run this again."
    }
    if ($found.Count) { return $rest.Insert($found[0].Index, $block + $found[0].Groups[1].Value) }
    $gap = $text.Trim([char]0xFEFF) ? ($text.EndsWith("`n") ? $line : "$line$line") : ''
    "$text$gap$block$line"
}

function Test-ProfileChange {
    param([string] $CliPath)
    $current = Read-Profile
    -not (Get-ProfileWithBlock $current $CliPath).Equals($current.Text)
}

function Set-ProfileBlock {
    param([string] $CliPath)
    if (-not (Test-ProfileChange $CliPath)) { return }
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($ProfilePath))
    $file = Open-Profile OpenOrCreate
    try {
        $current = Read-Profile $file
        $bytes = $current.Encoding.GetBytes((Get-ProfileWithBlock $current $CliPath))
        # Written over the old text and only then cut to length, so the file is never empty in between.
        $file.Position = 0
        $file.Write($bytes, 0, $bytes.Length)
        $file.SetLength($bytes.Length)
    } finally { $file.Dispose() }
    Write-Host "Put the command 'strongbox' in $ProfilePath."
}

function Add-UserFolder {
    # Adds a folder to a list of folders in the user's environment, and leaves the other entries as they are written there.
    param([string] $Name, [string] $Folder)
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($EnvironmentKey)
    try {
        $text = [string]$key.GetValue($Name, '', 'DoNotExpandEnvironmentNames')
        foreach ($entry in $text.Split(';')) {
            if ([Environment]::ExpandEnvironmentVariables($entry).Trim().Trim('"').TrimEnd('\') -eq $Folder.TrimEnd('\')) { return }
        }
        $kind = $key.GetValueNames() -contains $Name ? $key.GetValueKind($Name) : [Microsoft.Win32.RegistryValueKind]::ExpandString
        $key.SetValue($Name, ($text ? "$($text.TrimEnd(';'));$Folder" : $Folder), $kind)
    } finally { $key.Dispose() }
    # Tells running programs that the user's variables have changed. There is no variable of this name.
    if ($EnvironmentKey -eq 'Environment') { [Environment]::SetEnvironmentVariable('STRONGBOX_INSTALLED', $null, 'User') }
    Write-Host "Added $Folder to the user's $Name."
}

function New-StrongboxDailyTask {
    # The definition of the daily task. Registers nothing.
    param([string] $CliPath)
    # PowerShell from the Microsoft Store has its version in its folder, which goes at an update. This alias stays.
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'
    $pwsh = $PSHOME -like '*\WindowsApps\*' -and (Test-Path -LiteralPath $alias) ? $alias : (Join-Path $PSHOME 'pwsh.exe')
    # A console program shows a window for a moment even when told to hide it. This host never opens one. It does not pass
    # the exit code on, so Task Scheduler shows success for a failed run too. The run itself records and shows its failure.
    $action = New-ScheduledTaskAction -Execute (Join-Path ([Environment]::SystemDirectory) 'conhost.exe') -Argument "--headless `"$pwsh`" -NoProfile -File `"$CliPath`" backup daily"
    $trigger = New-ScheduledTaskTrigger -Daily -At '12:00'
    # Without a time zone, so that it stays noon when the clocks change.
    $trigger.StartBoundary = '2026-01-01T12:00:00'
    $task = @{
        Action      = $action
        Trigger     = $trigger
        Settings    = New-ScheduledTaskSettingsSet -Hidden -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        # In the session of the user, where a notification can be seen.
        Principal   = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
        Description = 'Backs up the Strongbox store, and checks the newest copy on the backup host.'
    }
    New-ScheduledTask @task
}

function Get-TaskText {
    # What makes two definitions the same. The user is left out, because Windows writes it in another way than it was given.
    param([object] $Task)
    @(
        $Task.Actions | ForEach-Object { $_.Execute, $_.Arguments }
        $Task.Triggers | ForEach-Object { $_.StartBoundary, $_.DaysInterval }
        $Task.Settings | ForEach-Object { $_.Hidden, $_.StartWhenAvailable, $_.DisallowStartIfOnBatteries, $_.StopIfGoingOnBatteries }
        $Task.Principal | ForEach-Object { $_.LogonType, $_.RunLevel }
    ) -join '|'
}

function Install-DailyTask {
    param([string] $CliPath)
    $task = New-StrongboxDailyTask -CliPath $CliPath
    $there = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($there -and (Get-TaskText $there) -eq (Get-TaskText $task)) { return }
    $null = Register-ScheduledTask -TaskPath '\' -TaskName $TaskName -InputObject $task -Force -ErrorAction Stop
    Write-Host "Registered the daily task '$TaskName'."
}

$ModulesPath, $ProfilePath = $ModulesPath, $ProfilePath | ForEach-Object { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($_) }
$version = (Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Strongbox\Strongbox.psd1')).ModuleVersion
$folder = Join-Path $ModulesPath "Strongbox\$version"
$cli = Join-Path $folder 'bin\strongbox.ps1'
$files = Get-SourceFile
# Tried before anything is changed, because it can fail.
try {
    if ((Test-ProfileChange $cli) -and ([IO.File]::Exists($ProfilePath) -or [IO.Directory]::Exists($ProfilePath))) { (Open-Profile Open).Dispose() }
} catch { throw "Nothing was installed: $($_.Exception.GetBaseException().Message)" }

if (Test-SameCopy $files $folder) {
    Remove-Leftover ([IO.Path]::GetDirectoryName($folder)) 'new|old'
    Write-Host "Strongbox $version is there already, in $folder."
} else {
    Install-Copy $files $folder
    Write-Host "Installed Strongbox $version in $folder."
}

$homeBefore = $env:STRONGBOX_HOME
try {
    if ($StoreHome) { $env:STRONGBOX_HOME = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StoreHome) }
    $module = Import-Module (Join-Path $folder 'Strongbox.psd1') -Force -Scope Local -PassThru
    Initialize-Home $module
    Install-Age $module
    Remove-Module $module
} finally { $env:STRONGBOX_HOME = $homeBefore }
Install-Pode

# The profile is read again here: the steps above can take minutes, and someone can have changed it meanwhile.
$profileProblem = $null
try { Set-ProfileBlock $cli } catch { $profileProblem = $_.Exception.GetBaseException().Message }
Add-UserFolder 'Path' (Join-Path $folder 'bin')
# PowerShell looks in this one folder without being told. Without DoNotVerify, Windows names no folder that does not exist yet.
if ($ModulesPath.TrimEnd('\') -ne (Join-Path ([Environment]::GetFolderPath('MyDocuments', 'DoNotVerify')) 'PowerShell\Modules')) { Add-UserFolder 'PSModulePath' $ModulesPath }
Install-DailyTask $cli
if ($profileProblem) { throw "Strongbox $version is installed, but the command 'strongbox' could not be put in the profile. Run this again once that is solved: $profileProblem" }
Write-Host "Done. Open a new shell to use the command 'strongbox'."
