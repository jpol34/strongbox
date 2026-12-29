#Requires -Version 7.0
<#
.SYNOPSIS
    Strongbox CLI - finds the file of a command in bin/commands and runs it.
.DESCRIPTION
    Pure presentation layer: every command is a thin call into an already-tested module function
    (Strongbox/Public/*.ps1) - no vault/manifest logic lives here.

    bin/commands/<command>.ps1 returns a hashtable: Usage (its lines in the help), Run (a script
    block that takes the words after the command), and Section and Order (its place in the help).

    There is no param block, because PowerShell would take '--' and words such as '-c' for itself.
#>
$ErrorActionPreference = 'Stop'

# An unquoted a,b arrives as a list. The message leaves the word out, because it can be a secret.
foreach ($word in $args) {
    if ($word -is [System.Collections.IList]) {
        throw 'Nothing was done: PowerShell made a list of a word with a comma or parentheses. Put single quotes around that word.'
    }
}

. (Join-Path $PSScriptRoot 'Strongbox.CliTools.ps1')

# get/reveal --stdout are documented as piping-safe ("Print a secret's value to stdout, for
# scripting/piping"), which only holds if stdout carries nothing but the secret. In a
# non-interactive session (no real console - SSH, a shell script), PowerShell's warning stream
# writes ANSI-colored text directly onto stdout instead of staying separate from it, so any
# warning anywhere in this script's execution would corrupt a piped capture. A human at a real
# interactive prompt still sees warnings normally.
if (-not (Test-InteractiveTerminal)) {
    $WarningPreference = 'SilentlyContinue'
}

Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')

function ConvertTo-TypedText {
    # PowerShell gives an unquoted 007 as a number, and its typed text only to a string parameter.
    param([string] $Text)
    $Text
}

function Show-Usage {
    param([System.IO.FileInfo[]] $CommandFiles)
    $sections = $CommandFiles | ForEach-Object { [pscustomobject](& $_.FullName) } |
        Sort-Object { $_.Section ?? [int]::MaxValue }, { $_.Order ?? [int]::MaxValue }, Usage |
        Group-Object Section | ForEach-Object { $_.Group.Usage -join "`n" }
    @(
        'strongbox <command> [args]'
        $sections
        '  help                              Show this text'
    ) -join "`n`n" | Write-Host
}

$words = [string[]]@(foreach ($word in $args) { ConvertTo-TypedText $word })
$command = "$($words | Select-Object -First 1)"
$commandFiles = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'commands') -Filter '*.ps1'

if ($command -in '', 'help', '--help' -or $command -match '\A-[^-]') {
    Show-Usage $commandFiles
    return
}

# Compared with the names of the files, so a command never becomes a path.
$file = $commandFiles | Where-Object BaseName -EQ $command
if (-not $file) {
    Write-Host "Unknown command: $command" -ForegroundColor Red
    Show-Usage $commandFiles
    exit 1
}
& (& $file.FullName).Run ([string[]]@($words | Select-Object -Skip 1))
