#Requires -Version 7.0
<#
.SYNOPSIS
    Takes away what Install-Strongbox.ps1 installed, for the version this script comes with. Can be run again.
.DESCRIPTION
    Stops the web page, and removes the daily task, the PATH entry, the command in the PowerShell profile and the installed
    copy.

    What stays: every secret and backup in the home folder, other versions of Strongbox, every vault registration, age,
    Pode, the folder in the user's PSModulePath, the web page's certificate and its line in the hosts file.
.PARAMETER Port
    The ports on which a web page server is stopped.
.PARAMETER EnvironmentKey
    The registry key below HKEY_CURRENT_USER that holds the user's environment variables.
#>
param(
    [ValidateNotNullOrEmpty()][string] $ModulesPath = (Join-Path $HOME 'Documents\PowerShell\Modules'),
    [ValidateNotNullOrEmpty()][string] $ProfilePath = $PROFILE,
    [ValidateNotNullOrEmpty()][string] $EnvironmentKey = 'Environment',
    [ValidateNotNullOrEmpty()][string] $TaskName = 'Strongbox daily backup',
    [ValidateNotNullOrEmpty()][ValidateRange(1, 65535)][int[]] $Port = @(443, 80)
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Remove-UserFolder {
    param([string] $Name, [string] $Folder)
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($EnvironmentKey, $true)
    if (-not $key) { return }
    try {
        if ($key.GetValueNames() -notcontains $Name) { return }
        $entries = ([string]$key.GetValue($Name, '', 'DoNotExpandEnvironmentNames')).Split(';')
        $kept = @($entries | Where-Object { [Environment]::ExpandEnvironmentVariables($_).Trim().Trim('"').TrimEnd('\') -ne $Folder })
        if ($kept.Count -eq $entries.Count) { return }
        $key.SetValue($Name, ($kept -join ';'), $key.GetValueKind($Name))
    } finally { $key.Dispose() }
    # Tells running programs that the user's variables have changed. There is no variable of this name.
    if ($EnvironmentKey -eq 'Environment') { [Environment]::SetEnvironmentVariable('STRONGBOX_INSTALLED', $null, 'User') }
    Write-Host "Removed $Folder from the user's $Name."
}

function Remove-ProfileBlock {
    # Only a block that calls the copy that goes. The block of another version stays.
    param([string] $CliPath)
    if (-not [IO.File]::Exists($ProfilePath)) { return }
    # One character for each byte, so that text in any encoding goes back as it was. UTF-16 is known by its mark.
    $bytes = [IO.File]::ReadAllBytes($ProfilePath)
    $mark = $bytes.Count -ge 2 ? ($bytes[0] * 256 + $bytes[1]) : 0
    $encoding = $mark -eq 0xFFFE ? [Text.Encoding]::Unicode : ($mark -eq 0xFEFF ? [Text.Encoding]::BigEndianUnicode : [Text.Encoding]::Latin1)
    $text = $encoding.GetString($bytes)
    $path = "'$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($CliPath))'"
    if ($encoding -eq [Text.Encoding]::Latin1) { $path = [Text.Encoding]::Latin1.GetString([Text.Encoding]::UTF8.GetBytes($path)) }

    # With the empty line that the install puts before a block.
    $start, $end = '# >>> Strongbox CLI >>>', '# <<< Strongbox CLI <<<' | ForEach-Object { [regex]::Escape($_) }
    $found = [regex]::Matches($text, "(?s)(?:(?<=\n)\r?\n)?$start(?:(?!$start).)*?$end(?:\r?\n)?")
    $rest = $text
    for ($i = $found.Count - 1; $i -ge 0; $i--) {
        if ($found[$i].Value.Contains($path, [StringComparison]::OrdinalIgnoreCase)) { $rest = $rest.Remove($found[$i].Index, $found[$i].Length) }
    }
    if ($rest -cne $text) {
        [IO.File]::WriteAllBytes($ProfilePath, $encoding.GetBytes($rest))
        Write-Host "Removed the command 'strongbox' from $ProfilePath."
    }
    if ($rest.Contains($path, [StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "The profile '$ProfilePath' still names the removed copy, outside a whole Strongbox block. Delete that line by hand." -ForegroundColor Yellow
    }
}

$ModulesPath, $ProfilePath = $ModulesPath, $ProfilePath | ForEach-Object { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($_) }
$version = (Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Strongbox\Strongbox.psd1')).ModuleVersion
$parent = Join-Path $ModulesPath 'Strongbox'
$folder = Join-Path $parent $version

foreach ($each in $Port) {
    & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File (Join-Path $PSScriptRoot 'bin\strongbox.ps1') serve stop --port $each | Out-Host
    if ($LASTEXITCODE) { throw "Nothing was removed: the web page on port $each could not be stopped." }
}

if (Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskPath '\' -TaskName $TaskName -Confirm:$false -ErrorAction Stop
    Write-Host "Removed the daily task '$TaskName'."
}
Remove-UserFolder 'Path' (Join-Path $folder 'bin')
Remove-ProfileBlock (Join-Path $folder 'bin\strongbox.ps1')
if ([IO.Directory]::Exists($folder)) {
    # Of a link, this deletes the link and not what it leads to.
    [IO.Directory]::Delete($folder, $true)
    Write-Host "Removed $folder."
}
if ([IO.Directory]::Exists($parent) -and -not [IO.Directory]::GetFileSystemEntries($parent).Count) { [IO.Directory]::Delete($parent) }
Write-Host 'Done. Every secret and backup is still in the home folder.'
