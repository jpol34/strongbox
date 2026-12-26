#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:folder = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox')).Path
    $script:manifest = Join-Path $folder 'Strongbox.psd1'
    $script:names = @(
        'Export-StrongboxBackup'
        'Get-StrongboxSecret'
        'Get-StrongboxSecretList'
        'Get-StrongboxSentList'
        'Import-StrongboxBackup'
        'Import-StrongboxSecretEnv'
        'Invoke-StrongboxBackup'
        'Invoke-StrongboxRun'
        'New-StrongboxPageToken'
        'New-StrongboxPassword'
        'New-StrongboxRecoveryKey'
        'Protect-StrongboxText'
        'Receive-StrongboxBackup'
        'Remove-StrongboxSecret'
        'Send-StrongboxSecret'
        'Set-StrongboxBackupHost'
        'Set-StrongboxNote'
        'Set-StrongboxSecret'
        'Show-StrongboxSecret'
        'Test-Strongbox'
        'Test-StrongboxSecret'
    )

    # A process that finds only the modules that come with PowerShell. The path is set inside it, because PowerShell adds
    # the user's folder to the one it is given.
    $script:child = Join-Path $TestDrive 'child.ps1'
    Set-Content -LiteralPath $child -Value @'
param([string] $Manifest)
$ErrorActionPreference = 'Stop'
$env:STRONGBOX_HOME = Join-Path $PSScriptRoot 'home'
$env:PSModulePath = Join-Path $PSHOME 'Modules'
# PowerShell loads these two by itself, at the first use of a command such as Join-Path.
Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility
$before = (Get-Module).Name
$module = Import-Module $Manifest -PassThru
$loaded = @((Get-Module).Name | Where-Object { $_ -notin $before })

$commands = 0
$foreign = foreach ($file in Get-ChildItem -LiteralPath (Split-Path $Manifest) -Recurse -File | Where-Object Extension -In '.ps1', '.psm1') {
    $tree = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $null, [ref] $null)
    foreach ($call in $tree.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true)) {
        $name = $call.GetCommandName()
        if (-not $name) { continue }
        $commands++
        $found = & $module { param($Name) Get-Command -Name $Name -CommandType Alias, Cmdlet, Function -ErrorAction Ignore } $name
        if (-not $found) { "$name in $($file.Name)" }
    }
}
[ordered]@{
    Loaded = $loaded; Version = "$($module.Version)"; Commands = $commands; Foreign = @($foreign)
    Functions = @($module.ExportedFunctions.Keys); Others = @($module.ExportedCmdlets.Keys) + @($module.ExportedAliases.Keys) + @($module.ExportedVariables.Keys)
} | ConvertTo-Json
'@
    $output = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File $child -Manifest $manifest
    if ($LASTEXITCODE) { throw "The process that imports the module failed: $output" }
    $script:seen = $output | Out-String | ConvertFrom-Json
}

Describe 'The module' {
    It 'exports exactly the public functions, and nothing else' {
        $seen.Functions | Sort-Object | Should -Be $names
        $seen.Others | Should -BeNullOrEmpty
    }

    It 'has the list written out, and one file for each name' {
        $data = Import-PowerShellDataFile -LiteralPath $manifest
        $data.FunctionsToExport | Sort-Object | Should -Be $names
        foreach ($key in 'CmdletsToExport', 'VariablesToExport', 'AliasesToExport') { $data[$key] | Should -BeNullOrEmpty -Because $key }
        (Get-ChildItem -LiteralPath (Join-Path $folder 'Public') -File).BaseName | Sort-Object | Should -Be $names
    }

    It 'is version 2.0.0' { $seen.Version | Should -BeExactly '2.0.0' }

    It 'loads no other module' { $seen.Loaded | Should -Be 'Strongbox' }

    It 'calls only its own functions and the commands that come with PowerShell' {
        $seen.Commands | Should -BeGreaterThan 100
        $seen.Foreign | Should -BeNullOrEmpty
    }
}
