#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:tool = Join-Path $PSScriptRoot '..' 'tools' 'Move-FromSecretStore.ps1'
    $script:saved = @{}
    foreach ($name in 'STRONGBOX_HOME', 'CLAUDECODE') { $script:saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'unused'
    Import-Module (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path -Force

    # Every run of the tool is a process of its own that starts with this. It takes away PowerShell's way to the real
    # vault modules before anything else happens, and then puts a vault in one JSON file in their place.
    # Each entry of that file is name, kind (text, secure, half, bytes), value and metadata.
    # It refuses a write to a read-only file as SecretStore does: with an error that does not end the script. It refuses
    # the same kinds of notes, and hands notes out as SecretStore does: whole numbers as long, texts that look like a date
    # as a date.
    $script:driver = Join-Path $TestDrive 'driver.ps1'
    [IO.File]::WriteAllText($script:driver, @'
param([string] $Tool, [string] $Settings)
$global:PSModuleAutoLoadingPreference = 'None'
$env:PSModulePath = "$PSHOME\Modules"
foreach ($name in 'Microsoft.PowerShell.Management', 'Microsoft.PowerShell.Utility', 'CimCmdlets') { Import-Module "$PSHOME\Modules\$name\$name.psd1" }
$global:StandIn = [IO.File]::ReadAllText($Settings) | ConvertFrom-Json -AsHashtable -DateKind String
$global:StandIn.writes = 0

function global:Read-StandIn {
    if ($args[0] -ne $StandIn.vault) { throw "There is no vault '$($args[0])'." }
    [IO.File]::ReadAllText($StandIn.file) | ConvertFrom-Json -AsHashtable -DateKind String
}
function global:Get-SecretInfo {
    [CmdletBinding()] param([string] $Name = '*', [string] $Vault)
    foreach ($entry in Read-StandIn $Vault) {
        if ($entry.name -notlike $Name) { continue }
        $metadata = [Collections.Generic.Dictionary[string, object]]::new()
        $notes = ConvertTo-Json -InputObject $entry.metadata -Depth 5 | ConvertFrom-Json -AsHashtable
        foreach ($key in $notes.Keys) { $metadata[$key] = $notes[$key] }
        [pscustomobject]@{ Name = $entry.name; VaultName = $Vault; Metadata = [Collections.ObjectModel.ReadOnlyDictionary[string, object]]::new($metadata) }
    }
}
function global:Get-Secret {
    [CmdletBinding()] param([string] $Name, [string] $Vault, [switch] $AsPlainText)
    $entry = @(Read-StandIn $Vault | Where-Object { $_.name -eq $Name })[0]
    if (-not $entry) { Write-Error "The secret $Name was not found." -ErrorId GetSecretNotFound; return }
    if (-not $AsPlainText) { throw 'Asked for a secure string.' }
    if ($entry.kind -eq 'bytes') { return , [byte[]](1, 2, 3) }
    # A JSON file cannot carry half a character.
    $entry.kind -eq 'half' ? "$($entry.value)$([char]0xD83D)" : $entry.value
}
function global:Set-Secret {
    [CmdletBinding()] param([string] $Name, [object] $Secret, [string] $Vault, [hashtable] $Metadata = @{})
    $entries = [Collections.Generic.List[object]]@(Read-StandIn $Vault)
    $old = $entries.Where({ $_.name -eq $Name })[0]
    if ($Name -eq $StandIn.failOn) { Write-Error "Set-Secret error in vault: $Secret" -ErrorId StandInFailed; return }
    foreach ($note in $Metadata.Values) {
        if ($note -isnot [string] -and $note -isnot [int] -and $note -isnot [datetime]) {
            Write-Error 'Microsoft.PowerShell.SecretStore accepts secret metadata only of types: string, int, DateTime' -ErrorId SecretStoreSetSecretFailed
            return
        }
    }
    if ($old) { $null = $entries.Remove($old) }
    $entries.Add([ordered]@{ name = $Name; kind = 'text'; value = $Secret; metadata = $Metadata })
    try { [IO.File]::WriteAllText($StandIn.file, (ConvertTo-Json -InputObject $entries -Depth 5)) }
    catch { Write-Error 'The store file cannot be written.' -ErrorId SecretStoreSetSecretFailed; return }
    [IO.File]::AppendAllText("$($StandIn.file).writes", "$Name`n")
    if (++$StandIn.writes -eq $StandIn.killAfter) { [Diagnostics.Process]::GetCurrentProcess().Kill() }
}
foreach ($name in 'Remove-Secret', 'Set-SecretInfo', 'Get-SecretVault', 'Register-SecretVault', 'Unregister-SecretVault', 'Unlock-SecretVault',
    'Test-SecretVault', 'Unlock-SecretStore', 'Get-SecretStoreConfiguration', 'Set-SecretStoreConfiguration', 'Reset-SecretStore', 'Set-SecretStorePassword') {
    Set-Item "function:global:$name" { throw "The tool called $($MyInvocation.MyCommand.Name)." }
}
foreach ($name in 'Get-SecretInfo', 'Get-Secret', 'Set-Secret') {
    if ((Get-Command $name).CommandType -ne 'Function') { throw 'The stand-in vault is not in place.' }
}
if (Get-Module Microsoft.PowerShell.Secret*) { throw 'A real vault module is loaded.' }

$parameters = $StandIn.parameters
if ($parameters.WindowsStarted) { $parameters.WindowsStarted = [datetime]::Parse($parameters.WindowsStarted, $null, 'RoundtripKind') }
if (-not $parameters.StoreFile) { throw 'Every test names its own file to freeze.' }
if ($StandIn.killAtLine) { $null = Set-PSBreakpoint -Script $Tool -Line $StandIn.killAtLine -Action { [Diagnostics.Process]::GetCurrentProcess().Kill() } }
if ($StandIn.saveAtLine) {
    $null = Set-PSBreakpoint -Script $Tool -Line $StandIn.saveAtLine -Action {
        # Without the attribute this stands for a program that had the file open for writing before it was set.
        if ($StandIn.saveAnyway) { [IO.File]::SetAttributes($StandIn.file, 'Normal') }
        $start = [Diagnostics.ProcessStartInfo]::new($env:ComSpec, "/d /c echo.>>`"$($StandIn.file)`"")
        $start.RedirectStandardError = $true
        $other = [Diagnostics.Process]::Start($start)
        $null = $other.StandardError.ReadToEnd()
        $other.WaitForExit()
        [IO.File]::WriteAllText("$($StandIn.file).save", $other.ExitCode -eq 0 ? 'saved' : 'refused')
        if ($StandIn.saveAnyway) { [IO.File]::SetAttributes($StandIn.file, 'ReadOnly') }
    }
}
& $Tool @parameters
exit $LASTEXITCODE
'@)

    function Use-NewCase {
        $script:folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:folder
        $env:STRONGBOX_HOME = Join-Path $script:folder 'home'
        $env:CLAUDECODE = '1'
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        $script:log = Join-Path $env:STRONGBOX_HOME 'reads.log'
        $script:freeze = Join-Path $env:STRONGBOX_HOME 'freeze.json'
        $script:vaultFile = Join-Path $script:folder 'storefile'
        $script:manifest = Join-Path $script:folder 'manifest.json'
        Set-Manifest @()
    }
    function New-Entry([string] $Name, [string] $Value, [hashtable] $Metadata = @{}, [string] $Kind = 'text') {
        @{ name = $Name; kind = $Kind; value = $Value; metadata = $Metadata }
    }
    function Set-Vault([object[]] $Entries) { [IO.File]::WriteAllText($script:vaultFile, (ConvertTo-Json -InputObject @($Entries) -Depth 5)) }
    function Get-Vault {
        $all = [ordered]@{}
        foreach ($entry in [IO.File]::ReadAllText($script:vaultFile) | ConvertFrom-Json -AsHashtable -DateKind String) { $all[$entry.name] = $entry }
        $all
    }
    function Set-Manifest([object[]] $Rows) { [IO.File]::WriteAllText($script:manifest, (ConvertTo-Json -InputObject @($Rows) -Depth 5)) }
    function Invoke-Tool([hashtable] $Parameters = @{}, [hashtable] $StandIn = @{}) {
        # Returns the exit code and everything the tool printed.
        $given = $Parameters.Clone()
        if (-not $given.StoreFile) { $given.StoreFile = $script:vaultFile }
        if (-not ('CompareOnly', 'Freeze', 'Unfreeze' | Where-Object { $given[$_] }) -and -not $given.ContainsKey('ManifestPath')) { $given.ManifestPath = $script:manifest }
        $all = @{ vault = 'Strongbox'; file = $script:vaultFile; parameters = $given }
        foreach ($key in $StandIn.Keys) { $all[$key] = $StandIn[$key] }
        $settings = Join-Path $script:folder 'settings.json'
        [IO.File]::WriteAllText($settings, ($all | ConvertTo-Json -Depth 5))
        $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $script:driver, '-Tool', $script:tool, '-Settings', $settings) { $start.ArgumentList.Add($argument) }
        $start.Environment['LOCALAPPDATA'] = $script:folder
        $start.Environment['NO_COLOR'] = '1'
        $start.RedirectStandardOutput = $start.RedirectStandardError = $start.RedirectStandardInput = $true
        $process = [Diagnostics.Process]::Start($start)
        try {
            $process.StandardInput.Close()
            $errors = $process.StandardError.ReadToEndAsync()
            $output = $process.StandardOutput.ReadToEnd()
            $process.WaitForExit()
            $text = "$output`n$($errors.Result)"
            $text | Should -Not -Match 'made-up' -Because 'no output holds a value'
            [pscustomobject]@{ Code = $process.ExitCode; Text = $text }
        } finally { $process.Dispose() }
    }
    function Assert-Code($Result, [int] $Code) { $Result.Code | Should -Be $Code -Because $Result.Text }
    function Get-NewRecord {
        $all = [ordered]@{}
        foreach ($record in InModuleScope Strongbox { Get-StrongboxRecord }) { $all[$record.Name] = $record }
        $all
    }
    function Get-NewValue([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Read-StrongboxValue -Record (Get-StrongboxRecord -Name $N) -Use mask } }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Remove([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Remove-StrongboxRecord -Name $N } }
    function Get-Print([string] $Folder) {
        # Names, contents and write times, so that a rewrite with the same bytes shows too.
        if (-not [IO.Directory]::Exists($Folder)) { return '' }
        @(Get-ChildItem -LiteralPath $Folder -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.FullName) $($_.LastWriteTimeUtc.Ticks) $((Get-FileHash -LiteralPath $_.FullName).Hash)" }) -join "`n"
    }
    function Get-WriteCount { [IO.File]::Exists("$script:vaultFile.writes") ? [IO.File]::ReadAllLines("$script:vaultFile.writes").Count : 0 }
    function Test-ReadOnly { [IO.File]::GetAttributes($script:vaultFile).HasFlag([IO.FileAttributes]::ReadOnly) }
    function Get-FreezeTime { ([IO.File]::ReadAllText($script:freeze) | ConvertFrom-Json -DateKind String).frozenAt }
    function Get-Mark { ([IO.File]::ReadAllText($script:freeze) | ConvertFrom-Json -DateKind String).reverseBegun }
    function Get-Copy { @(Get-ChildItem -LiteralPath $env:STRONGBOX_HOME -Filter 'storefile-*' | Sort-Object Name) }
    function Get-ToolLine([string] $Function, [string] $Statement) {
        # The line of the one statement with this text in a function of the tool, to act just before it runs.
        $source = [Management.Automation.Language.Parser]::ParseFile($script:tool, [ref] $null, [ref] $null)
        $body = $source.Find({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $Function }, $true)
        $found = @($body.FindAll({ $args[0] -is [Management.Automation.Language.StatementAst] -and $args[0] -isnot [Management.Automation.Language.CommandBaseAst] -and $args[0].Extent.Text -eq $Statement }, $true))
        $found | Should -HaveCount 1
        $found[0].Extent.StartLineNumber
    }
    function Get-LaterStart { [datetime]::UtcNow.AddMinutes(1).ToString('o') }
    function Assert-NoNameLogged {
        if (-not [IO.File]::Exists($script:log)) { return }
        foreach ($line in [IO.File]::ReadAllLines($script:log)) { ($line | ConvertFrom-Json).name | Should -Be $null }
    }
    function Complete-Case {
        Assert-NoNameLogged
        # Pester cannot clear away a read-only file.
        if ([IO.File]::Exists($script:vaultFile)) { [IO.File]::SetAttributes($script:vaultFile, 'Normal') }
    }
    function Use-MovedCase([object[]] $Entries) {
        Use-NewCase
        Set-Vault $Entries
        Assert-Code (Invoke-Tool) 0
    }
}

AfterAll {
    foreach ($name in $script:saved.Keys) { [Environment]::SetEnvironmentVariable($name, $script:saved[$name]) }
}

Describe 'The move' {
    AfterEach { Complete-Case }
    It 'moves 60 secrets with their notes, and a second run writes nothing' {
        Use-NewCase
        $entries = @(
            foreach ($n in 1..40) { New-Entry "tools.Example$n" "made-up-$n" }
            foreach ($n in 41..50) { New-Entry "KEY$n::owner/repo$($n % 3)" "made-up-$n" @{ LastRotated = '2026-01-02T03:04:05.6789012Z' } }
            foreach ($n in 51..56) { New-Entry "plain-$n" "made-up-$n" @{ Owner = 'someone'; RotationDays = 90 } -Kind secure }
            New-Entry 'lines' " made-up`r`nline two`n"
            New-Entry 'signs' "made-up $([char]0x20AC) $([char]::ConvertFromUtf32(0x1F511)) `"q`" $([char]0x200D)"
            New-Entry 'relay.Own' 'made-up' @{ Owner = 'other' }
            New-Entry 'wild[1]*' 'made-up-wild'
        )
        Set-Vault $entries
        Set-Manifest @(
            foreach ($n in 1..20) { @{ newName = "tools.Example$n"; purpose = "Purpose $n"; status = 'keep' } }
            @{ newName = 'key41'; scope = 'project'; project = 'owner/repo2'; purpose = 'Of a project'; status = 'keep-unverified' }
            @{ newName = 'plain-51'; status = 'keep' }
            @{ oldName = 'GoneKey'; newName = $null; purpose = 'x'; status = 'remove' }
            @{ newName = 'tools.Retired'; status = 'remove' }
        )
        $vault = (Get-FileHash $script:vaultFile).Hash

        $first = Invoke-Tool
        Assert-Code $first 0
        $first.Text | Should -Match 'Old vault: 60 secrets\. New store: 60 secrets\. Matches: 60\. Mismatches: 0\.'
        $first.Text | Should -Match 'GoneKey'
        $first.Text | Should -Match 'tools\.Retired'
        @([IO.File]::ReadAllLines($script:log)) | Should -HaveCount 1

        $records = Get-NewRecord
        $records.Count | Should -Be 60
        foreach ($entry in $entries) { [string]::Equals((Get-NewValue $entry.name), $entry.value, 'Ordinal') | Should -BeTrue -Because $entry.name }
        $records['tools.Example7'].Purpose | Should -BeExactly 'Purpose 7'
        $records['tools.Example7'].Owner | Should -BeExactly 'tools'
        $records['tools.Example30'].Purpose | Should -BeNullOrEmpty
        $records['KEY41::owner/repo2'].Project | Should -BeExactly 'owner/repo2'
        $records['KEY41::owner/repo2'].Purpose | Should -BeExactly 'Of a project'
        $records['KEY41::owner/repo2'].Owner | Should -BeNullOrEmpty
        $records['KEY41::owner/repo2'].Changed.ToString('o') | Should -Be '2026-01-02T03:04:05.6789012Z'
        $records['KEY41::owner/repo2'].Created | Should -Be $records['KEY41::owner/repo2'].Changed
        $records['plain-51'].Owner | Should -BeExactly 'someone'
        $records['relay.Own'].Owner | Should -BeExactly 'other'

        $print = Get-Print $script:store
        Assert-Code (Invoke-Tool) 0
        Get-Print $script:store | Should -Be $print
        (Get-FileHash $script:vaultFile).Hash | Should -Be $vault
        Get-WriteCount | Should -Be 0
    }

    It 'moves a value that ends in <Case> whole, and lists its name without failing' -ForEach @(
        @{ Case = 'a line feed'; End = "`n" }
        @{ Case = 'a Windows line break'; End = "`r`n" }
    ) {
        Use-NewCase
        Set-Vault @((New-Entry 'ends' "made-up$End"), (New-Entry 'inside' "made-up${End}more"))
        foreach ($mode in @{}, @{ CompareOnly = $true }) {
            $result = Invoke-Tool $mode
            Assert-Code $result 0
            $result.Text | Should -Match 'ends in a line break: ends'
            $result.Text | Should -Not -Match 'line break: inside'
        }
        [string]::Equals((Get-NewValue 'ends'), "made-up$End", 'Ordinal') | Should -BeTrue
    }

    It 'asks for one backup, for the whole move' {
        Use-NewCase
        Set-Vault @((New-Entry 'one' 'made-up-1'), (New-Entry 'two' 'made-up-2'))
        # With a run at work, a request only marks a backup as owed.
        $null = New-Item -ItemType Directory -Path $env:STRONGBOX_HOME
        [IO.File]::WriteAllText((Join-Path $env:STRONGBOX_HOME 'backup-keys.json'), '')
        $lock = InModuleScope Strongbox { Enter-StrongboxLock -StoreHome (Get-StrongboxHome) -Suffix backup }
        try { Assert-Code (Invoke-Tool) 0 } finally { InModuleScope Strongbox -Parameters @{ L = $lock } { Exit-StrongboxLock -Lock $L } }
        Join-Path $env:STRONGBOX_HOME 'backup-due' | Should -Exist
        $source = [Management.Automation.Language.Parser]::ParseFile($script:tool, [ref] $null, [ref] $null)
        $calls = $source.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true)
        @($calls | Where-Object { $_.GetCommandName() -eq 'Request-StrongboxBackup' }) | Should -HaveCount 1
        foreach ($call in $calls | Where-Object { $_.GetCommandName() -eq 'Save-StrongboxRecord' }) { $call.Extent.Text | Should -Match '-NoBackup' }
    }

    It 'reports a new record with another value, and does not overwrite it' {
        Use-NewCase
        Set-Vault @((New-Entry 'one' 'made-up-1'), (New-Entry 'two' 'made-up-2'))
        InModuleScope Strongbox { Initialize-StrongboxStore }
        Save @{ Name = 'ONE'; Value = 'made-up-newer' }
        $result = Invoke-Tool
        Assert-Code $result 1
        $result.Text | Should -Match 'Value differs: one'
        Get-NewValue 'one' | Should -BeExactly 'made-up-newer'
        Get-NewValue 'two' | Should -BeExactly 'made-up-2'
    }

    It 'stops on <Case>, and writes nothing' -ForEach @(
        @{ Case = 'two names that differ only in case'; Bad = { New-Entry 'Tools.a' 'made-up-1' }, { New-Entry 'tools.A' 'made-up-2' }; Named = 'Tools\.a[\s\S]*tools\.A' }
        @{ Case = 'a value that is not text'; Bad = { New-Entry 'blob' '' -Kind bytes }; Named = 'blob.*not text' }
        @{ Case = 'a value that is not valid Unicode'; Bad = { New-Entry 'half' 'made-up' -Kind half }; Named = 'half.*Unicode' }
        @{ Case = 'an empty value'; Bad = { New-Entry 'void' '' }; Named = 'void.*empty' }
        @{ Case = 'a name the new store refuses'; Bad = { New-Entry 'odd::' 'made-up' }; Named = 'odd::' }
        @{ Case = 'a kept manifest entry without a value'; Row = @{ newName = 'tools.Lost'; status = 'keep' }; Named = 'tools\.Lost' }
        @{ Case = 'a kept project entry without a value'; Row = @{ newName = 'good'; scope = 'project'; project = 'owner/repo'; status = 'keep-unverified' }; Named = 'good::owner/repo' }
    ) {
        Use-NewCase
        Set-Vault @((New-Entry 'good' 'made-up-good'); foreach ($make in $Bad) { & $make })
        if ($Row) { Set-Manifest @($Row) }
        $result = Invoke-Tool
        Assert-Code $result 1
        $result.Text | Should -Match $Named
        Get-Print $script:store | Should -Be ''
        Get-WriteCount | Should -Be 0
    }

    It 'lists every problem at once' {
        Use-NewCase
        Set-Vault @((New-Entry 'void' ''), (New-Entry 'blob' '' -Kind bytes))
        Set-Manifest @(@{ newName = 'tools.Lost'; status = 'keep' })
        $result = Invoke-Tool
        Assert-Code $result 1
        foreach ($name in 'void', 'blob', 'tools\.Lost') { $result.Text | Should -Match $name }
    }

    It 'stops when the manifest is <Case>' -ForEach @(
        @{ Case = 'not given'; Path = { $null } }
        @{ Case = 'not there'; Path = { Join-Path $script:folder 'nothing.json' } }
        @{ Case = 'damaged'; Path = { [IO.File]::WriteAllText($script:manifest, '[{"newName'); $script:manifest } }
        @{ Case = 'something else'; Path = { [IO.File]::WriteAllText($script:manifest, '["a"]'); $script:manifest } }
    ) {
        Use-NewCase
        Set-Vault @(New-Entry 'good' 'made-up-good')
        $result = Invoke-Tool @{ ManifestPath = (& $Path) }
        Assert-Code $result 1
        $result.Text | Should -Match 'manifest'
        Get-Print $script:store | Should -Be ''
    }

    It 'fails on a vault that lists nothing, and so does the comparison' {
        Use-NewCase
        Set-Vault @()
        InModuleScope Strongbox { Initialize-StrongboxStore }
        foreach ($mode in @{}, @{ CompareOnly = $true }) {
            $result = Invoke-Tool $mode
            Assert-Code $result 1
            $result.Text | Should -Match "vault 'Strongbox' lists no secret"
        }
        Get-Print $script:store | Should -Be ''
    }

    It 'stops when there is no such vault' {
        Use-NewCase
        Set-Vault @(New-Entry 'good' 'made-up-good')
        $result = Invoke-Tool @{ VaultName = 'Other' }
        Assert-Code $result 1
        $result.Text | Should -Match "vault 'Other'"
        Get-Print $script:store | Should -Be ''
    }
}

Describe 'The comparison' {
    AfterEach { Complete-Case }
    BeforeEach { Use-MovedCase @((New-Entry 'one' 'made-up-1'), (New-Entry 'two' 'made-up-2'), (New-Entry 'KEY::owner/repo' 'made-up-3')) }

    It 'passes on equal stores without writing' {
        $print = Get-Print $script:store
        $result = Invoke-Tool @{ CompareOnly = $true }
        Assert-Code $result 0
        $result.Text | Should -Match 'Matches: 3\. Mismatches: 0\.'
        Get-Print $script:store | Should -Be $print
    }

    It 'reports <Case> by name' -ForEach @(
        @{ Case = 'one changed character'; Change = { Save @{ Name = 'two'; Value = 'made-up-Z' } }; Said = 'Value differs: two' }
        @{ Case = 'a character that comparisons often ignore'; Change = { Save @{ Name = 'two'; Value = "made-up-2$([char]0x200D)" } }; Said = 'Value differs: two' }
        @{ Case = 'another case of one letter'; Change = { Save @{ Name = 'two'; Value = 'Made-up-2' } }; Said = 'Value differs: two' }
        @{ Case = 'one extra name'; Change = { Save @{ Name = 'extra'; Value = 'made-up' } }; Said = 'Only in the new store: extra' }
        @{ Case = 'an extra name whose value ends in a line break'; Change = { Save @{ Name = 'extra'; Value = "made-up`n" } }; Said = 'ends in a line break: extra' }
        @{ Case = 'one absent name'; Change = { Remove 'KEY::owner/repo' }; Said = 'Only in the old vault: KEY::owner/repo' }
        @{ Case = 'a damaged record'; Change = { [IO.File]::WriteAllText((Join-Path $script:store 's_two.json'), '{"format":1,"na') }; Said = 'Cannot be read in the new store: two' }
        @{ Case = 'a value Windows cannot open'; Said = 'Cannot be read in the new store: one'; Change = {
                $path = Join-Path $script:store 's_one.json'
                $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json -DateKind String
                $record.value = 'AAAA'
                [IO.File]::WriteAllText($path, ($record | ConvertTo-Json))
            }
        }
    ) {
        & $Change
        $print = Get-Print $script:store
        $result = Invoke-Tool @{ CompareOnly = $true }
        Assert-Code $result 1
        $result.Text | Should -Match ([regex]::Escape($Said))
        $result.Text | Should -Match 'Mismatches: 1\.'
        Get-Print $script:store | Should -Be $print
    }

    It 'works on a vault of another name' {
        Assert-Code (Invoke-Tool @{ CompareOnly = $true; VaultName = 'StrongboxOld' } @{ vault = 'StrongboxOld' }) 0
        Assert-Code (Invoke-Tool @{ CompareOnly = $true } @{ vault = 'StrongboxOld' }) 1
    }

    It 'makes no store where there is none' {
        $env:STRONGBOX_HOME = Join-Path $script:folder 'empty'
        Assert-Code (Invoke-Tool @{ CompareOnly = $true }) 1
        $env:STRONGBOX_HOME | Should -Not -Exist
    }
}

Describe 'Freezing' {
    AfterEach { Complete-Case }
    BeforeEach { Use-NewCase; Set-Vault @(New-Entry 'one' 'made-up-1') }

    It 'refuses a write open, allows a read, and notes the time' {
        $before = [datetime]::UtcNow
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        { [IO.File]::OpenWrite($script:vaultFile).Dispose() } | Should -Throw
        [IO.File]::ReadAllText($script:vaultFile) | Should -Match 'one'
        $time = [datetime]::ParseExact((Get-FreezeTime), 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind')
        $time | Should -BeGreaterOrEqual $before
        $time | Should -BeLessOrEqual ([datetime]::UtcNow)
    }

    It 'keeps the time of a frozen file, and gives a new one to a file that was writable' {
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        $time = Get-FreezeTime
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        Get-FreezeTime | Should -Be $time
        [IO.File]::SetAttributes($script:vaultFile, 'Normal')
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        Get-FreezeTime | Should -BeGreaterThan $time
        Test-ReadOnly | Should -BeTrue
    }

    It 'warns about values saved until now before it makes the file read-only' {
        $killed = Invoke-Tool @{ Freeze = $true } @{ killAtLine = Get-ToolLine 'Invoke-Freeze' 'Set-StoreFileFrozen $true' }
        $killed.Code | Should -Not -Be 0
        Test-ReadOnly | Should -BeFalse
        $killed.Text | Should -Match 'could be written until now.*-CompareOnly'
    }

    It 'gives a time to a frozen file whose time is <Case>' -ForEach @(@{ Case = 'absent'; Text = $null }, @{ Case = 'damaged'; Text = '{"fro' }, @{ Case = 'no time'; Text = '{"frozenAt":"soon"}' }) {
        [IO.File]::SetAttributes($script:vaultFile, 'ReadOnly')
        if ($Text) {
            $null = New-Item -ItemType Directory -Path $env:STRONGBOX_HOME
            [IO.File]::WriteAllText($script:freeze, $Text)
            Assert-Code (Invoke-Tool @{ Unfreeze = $true; WindowsStarted = Get-LaterStart }) 1
            Test-ReadOnly | Should -BeTrue
        }
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        Get-FreezeTime | Should -Match '^\d{4}-.*Z$'
    }

    It 'leaves no time behind when there is no such file' {
        Assert-Code (Invoke-Tool @{ Freeze = $true; StoreFile = (Join-Path $script:folder 'nothing') }) 1
        $script:freeze | Should -Not -Exist
    }

    It 'thaws when Windows started after the freeze, and marks the file as changed' {
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        [IO.File]::SetAttributes($script:vaultFile, 'Normal')
        [IO.File]::SetLastWriteTimeUtc($script:vaultFile, [datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
        [IO.File]::SetAttributes($script:vaultFile, 'ReadOnly')
        $before = [datetime]::UtcNow
        Assert-Code (Invoke-Tool @{ Unfreeze = $true; WindowsStarted = Get-LaterStart }) 0
        Test-ReadOnly | Should -BeFalse
        [IO.File]::GetLastWriteTimeUtc($script:vaultFile) | Should -BeGreaterOrEqual $before
        $script:freeze | Should -Not -Exist
    }

    It 'does not thaw when Windows started before the freeze, and says to choose Restart' {
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        foreach ($start in @{ WindowsStarted = [datetime]::UtcNow.AddHours(-1).ToString('o') }, @{}) {
            $result = Invoke-Tool (@{ Unfreeze = $true } + $start)
            Assert-Code $result 1
            $result.Text | Should -Match 'Restart.*Shut down may not count'
            Test-ReadOnly | Should -BeTrue
            $script:freeze | Should -Exist
        }
    }

    It 'leaves the file <Case> when the note cannot be deleted' -ForEach @(@{ Case = 'frozen'; Frozen = $true }, @{ Case = 'writable'; Frozen = $false }) {
        # A file that was writable already stays so: frozen, it would look untouched to -Reverse.
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        if (-not $Frozen) { [IO.File]::SetAttributes($script:vaultFile, 'Normal') }
        $reader = [IO.File]::Open($script:freeze, 'Open', 'Read', 'Read')
        try { Assert-Code (Invoke-Tool @{ Unfreeze = $true; WindowsStarted = Get-LaterStart }) 1 } finally { $reader.Dispose() }
        Test-ReadOnly | Should -Be $Frozen
        $script:freeze | Should -Exist
    }

    It 'asks Windows when it started, when it is not told' {
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        [IO.File]::WriteAllText($script:freeze, '{"frozenAt":"2001-01-01T00:00:00.0000000Z"}')
        Assert-Code (Invoke-Tool @{ Unfreeze = $true }) 0
        Test-ReadOnly | Should -BeFalse
    }

    It 'does not thaw without a time' {
        [IO.File]::SetAttributes($script:vaultFile, 'ReadOnly')
        Assert-Code (Invoke-Tool @{ Unfreeze = $true; WindowsStarted = Get-LaterStart }) 1
        Test-ReadOnly | Should -BeTrue
    }

    It 'freezes the file of SecretStore by default' {
        # Only the text of the default is run, so this freezes nothing.
        $source = [Management.Automation.Language.Parser]::ParseFile($script:tool, [ref] $null, [ref] $null)
        $default = ($source.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'StoreFile' }).DefaultValue.Extent.Text
        & ([scriptblock]::Create($default)) | Should -Be "$env:LOCALAPPDATA\Microsoft\PowerShell\secretmanagement\localstore\storefile"
    }
}

Describe 'The way back' {
    AfterEach { Complete-Case }
    BeforeEach {
        Use-NewCase
        Set-Manifest @(foreach ($name in 'same', 'changed', 'removed') { @{ newName = $name; purpose = 'Old purpose'; status = 'keep' } })
        Set-Vault @(
            New-Entry 'same' 'made-up-same' @{ Owner = 'me'; RotationDays = 30 }
            New-Entry 'changed' 'made-up-old' @{ Owner = 'me'; RotationDays = 90; LastRotated = '2026-01-01T00:00:00.0000000Z' }
            New-Entry 'removed' 'made-up-removed'
        )
        Assert-Code (Invoke-Tool) 0
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        $script:print = (Get-FileHash $script:vaultFile).Hash
        Save @{ Name = 'changed'; Value = 'made-up-newer'; Owner = 'you'; Purpose = 'New purpose' }
        Save @{ Name = 'tools.Added'; Value = 'made-up-added'; Owner = 'tools' }
        Remove 'removed'
        $script:back = @{ Reverse = $true; WindowsStarted = Get-LaterStart }
        function Add-Note([string] $Name, [hashtable] $Notes) {
            [IO.File]::SetAttributes($script:vaultFile, 'Normal')
            $vault = Get-Vault
            foreach ($key in $Notes.Keys) { $vault[$Name].metadata[$key] = $Notes[$key] }
            Set-Vault @($vault.Values)
            [IO.File]::SetAttributes($script:vaultFile, 'ReadOnly')
            $script:print = (Get-FileHash $script:vaultFile).Hash
        }
    }

    It 'brings new and changed secrets back, and names what is left to do' {
        Save @{ Name = 'same'; Owner = 'another' }
        $result = Invoke-Tool $script:back
        Assert-Code $result 0
        $vault = Get-Vault
        $vault.Count | Should -Be 4
        $vault['changed'].value | Should -BeExactly 'made-up-newer'
        $vault['changed'].metadata.Owner | Should -BeExactly 'you'
        $vault['changed'].metadata.RotationDays | Should -Be 90
        $vault['changed'].metadata.LastRotated | Should -Be (Get-NewRecord)['changed'].Changed.ToString('o')
        $vault['tools.Added'].value | Should -BeExactly 'made-up-added'
        $vault['tools.Added'].metadata.Owner | Should -BeExactly 'tools'
        $vault['removed'].value | Should -BeExactly 'made-up-removed'
        $vault['same'].metadata.Owner | Should -BeExactly 'me'
        Get-WriteCount | Should -Be 2
        $result.Text | Should -Match 'Only in the old vault: removed'
        $result.Text | Should -Match 'Not in the manifest: tools\.Added'
        $result.Text | Should -Match 'Purpose differs from the manifest: changed'
        $result.Text | Should -Match 'Owner differs from the old vault: same'
        $result.Text | Should -Not -Match 'Not in the manifest: (same|changed)|Owner differs from the old vault: (changed|tools)'
        Test-ReadOnly | Should -BeFalse
        $script:freeze | Should -Not -Exist
        @([IO.File]::ReadAllLines($script:log)) | Should -HaveCount 2 -Because 'the move and the way back each leave one line'
    }

    It 'gives text, whole numbers and dates back, and leaves the notes of other secrets alone' {
        Add-Note 'changed' @{ Contact = 'someone'; Blank = ''; Least = [int]::MinValue; Checked = '2026-03-04T05:06:07Z' }
        Add-Note 'same' @{ Odd = 1.5 }
        Assert-Code (Invoke-Tool $script:back) 0
        $notes = (Get-Vault)['changed'].metadata
        $notes.Contact | Should -BeExactly 'someone'
        $notes.Blank | Should -BeExactly ''
        $notes.Least | Should -Be ([int]::MinValue)
        $notes.RotationDays | Should -Be 90
        $notes.Checked | Should -BeExactly '2026-03-04T05:06:07Z'
        (Get-Vault)['same'].metadata.Odd | Should -Be 1.5
    }

    It 'writes nothing when a note to give back is <Case>, and names it' -ForEach @(
        @{ Case = 'a fraction'; Note = 1.5 }
        @{ Case = 'a number too large'; Note = 3000000000 }
        @{ Case = 'true'; Note = $true }
        @{ Case = 'null'; Note = $null }
        @{ Case = 'a list'; Note = @(1, 2) }
    ) {
        Add-Note 'changed' @{ Odd = $Note }
        $result = Invoke-Tool $script:back
        Assert-Code $result 1
        $result.Text | Should -Match "'changed'.*'Odd'"
        (Get-FileHash $script:vaultFile).Hash | Should -Be $script:print
        Get-WriteCount | Should -Be 0
        Test-ReadOnly | Should -BeTrue
        Get-Mark | Should -BeNullOrEmpty
    }

    It 'writes nothing to a file that was opened for writing since the freeze, and names each difference' {
        [IO.File]::SetAttributes($script:vaultFile, 'Normal')
        $result = Invoke-Tool $script:back
        Assert-Code $result 1
        foreach ($said in 'Value differs: changed', 'Only in the new store: tools\.Added', 'Only in the old vault: removed', 'not read-only') { $result.Text | Should -Match $said }
        (Get-FileHash $script:vaultFile).Hash | Should -Be $script:print
        Get-WriteCount | Should -Be 0
        $script:freeze | Should -Exist
        Get-Mark | Should -BeNullOrEmpty
    }

    It 'names the first copy when a killed run left a file that cannot be read' {
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        [IO.File]::WriteAllText($script:vaultFile, '[{"na')
        $result = Invoke-Tool $script:back
        Assert-Code $result 1
        $copy = Get-Copy
        $copy | Should -HaveCount 1
        (Get-FileHash $copy[0].FullName).Hash | Should -Be $script:print
        $result.Text | Should -Match ([regex]::Escape($copy[0].FullName))

        [IO.File]::Copy($copy[0].FullName, $script:vaultFile, $true)
        Assert-Code (Invoke-Tool $script:back) 0
    }

    It 'counts a retired manifest row as none' {
        Set-Manifest @(foreach ($name in 'same', 'changed') { @{ newName = $name; status = 'keep' } }; @{ newName = 'tools.Added'; status = 'remove' })
        (Invoke-Tool $script:back).Text | Should -Match 'Not in the manifest: tools\.Added'
    }

    It 'writes nothing without a freeze, and names each difference' {
        [IO.File]::Delete($script:freeze)
        $result = Invoke-Tool $script:back
        Assert-Code $result 1
        foreach ($said in 'Value differs: changed', 'Only in the new store: tools\.Added', 'Only in the old vault: removed') { $result.Text | Should -Match $said }
        (Get-FileHash $script:vaultFile).Hash | Should -Be $script:print
        Test-ReadOnly | Should -BeTrue
    }

    It 'refuses when Windows started before the freeze' {
        $result = Invoke-Tool @{ Reverse = $true; WindowsStarted = [datetime]::UtcNow.AddHours(-1).ToString('o') }
        Assert-Code $result 1
        $result.Text | Should -Match 'Restart'
        (Get-FileHash $script:vaultFile).Hash | Should -Be $script:print
        Test-ReadOnly | Should -BeTrue
        $script:freeze | Should -Exist
    }

    It 'completes on a second run after it was killed halfway' {
        foreach ($n in 1..8) { Save @{ Name = "more$n"; Value = "made-up-more-$n" } }
        (Invoke-Tool $script:back @{ killAfter = 5 }).Code | Should -Not -Be 0
        Get-WriteCount | Should -Be 5
        $script:freeze | Should -Exist
        Get-Mark | Should -Not -BeNullOrEmpty
        Test-ReadOnly | Should -BeFalse
        $second = Invoke-Tool $script:back
        Assert-Code $second 0
        $copy = Get-Copy
        $copy | Should -HaveCount 2
        (Get-FileHash $copy[0].FullName).Hash | Should -Be $script:print -Because 'the copy is from before the first write'
        $second.Text | Should -Match ([regex]::Escape($copy[0].FullName))
        Get-WriteCount | Should -Be 10
        $vault = Get-Vault
        foreach ($name in (Get-NewRecord).Keys) { $vault[$name].value | Should -BeExactly (Get-NewValue $name) }
        $script:freeze | Should -Not -Exist
    }

    It 'keeps what was saved after -Reverse and then -Unfreeze were killed' {
        $line = Get-ToolLine 'Invoke-Reverse' 'Set-StoreFileFrozen $false'
        (Invoke-Tool $script:back @{ killAtLine = $line }).Code | Should -Not -Be 0
        Test-ReadOnly | Should -BeTrue
        Get-Mark | Should -Not -BeNullOrEmpty
        $line = Get-ToolLine 'Invoke-Unfreeze' '[IO.File]::Delete($freezePath)'
        (Invoke-Tool @{ Unfreeze = $true; WindowsStarted = Get-LaterStart } @{ killAtLine = $line }).Code | Should -Not -Be 0
        Test-ReadOnly | Should -BeFalse
        $script:freeze | Should -Exist

        $vault = Get-Vault
        $vault['changed'].value = 'made-up-newest'
        Set-Vault @($vault.Values)
        $result = Invoke-Tool $script:back
        Assert-Code $result 1
        $result.Text | Should -Match 'not read-only'
        (Get-Vault)['changed'].value | Should -BeExactly 'made-up-newest'
        Get-WriteCount | Should -Be 0
    }

    It 'keeps what was saved after -Reverse was killed during its writes and then -Unfreeze was killed' {
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        Test-ReadOnly | Should -BeFalse
        Get-Mark | Should -Not -BeNullOrEmpty
        $thaw = @{ Unfreeze = $true; WindowsStarted = Get-LaterStart }
        $killed = Invoke-Tool $thaw @{ killAtLine = Get-ToolLine 'Invoke-Unfreeze' '[IO.File]::Delete($freezePath)' }
        $killed.Code | Should -Not -Be 0
        $script:freeze | Should -Exist

        $vault = Get-Vault
        $vault['changed'].value = 'made-up-newest'
        Set-Vault @($vault.Values)
        $result = Invoke-Tool $script:back
        Assert-Code $result 1
        $result.Text | Should -Match 'not read-only'
        (Get-Vault)['changed'].value | Should -BeExactly 'made-up-newest'
        Get-WriteCount | Should -Be 1

        Assert-Code (Invoke-Tool $thaw) 0
        (Get-Vault)['changed'].value | Should -BeExactly 'made-up-newest'
        $script:freeze | Should -Not -Exist
        $killed.Text | Should -Match "-Reverse was cut off.*$([regex]::Escape((Get-Copy)[0].FullName))"
    }

    It 'names a value saved since a killed run before it replaces it, and holds it in a copy of its own' {
        $first = Invoke-Tool $script:back @{ killAfter = 2 }
        $first.Code | Should -Not -Be 0
        $first.Text | Should -Match 'Save nothing in the old vault until'
        $first.Text | Should -Not -Match 'about to be replaced'
        $vault = Get-Vault
        $vault['changed'].value = 'made-up-newest'
        Set-Vault @($vault.Values)
        $between = (Get-FileHash $script:vaultFile).Hash
        $mark = Get-Mark
        $mark | Should -Not -BeNullOrEmpty

        $second = Invoke-Tool $script:back @{ killAtLine = Get-ToolLine 'Invoke-Reverse' 'Write-FreezeNote $note.FrozenAt -ReverseBegun' }
        $second.Code | Should -Not -Be 0
        (Get-FileHash $script:vaultFile).Hash | Should -Be $between -Because 'the run was killed before its first write'
        Test-ReadOnly | Should -BeTrue -Because 'nothing may be saved between the copy and the first write'
        Get-Mark | Should -Be $mark
        $second.Text | Should -Match 'about to be replaced.*: changed\r?\n'
        $second.Text | Should -Not -Match 'about to be replaced.*: (same|removed|tools\.Added)\r?\n'
        $copy = Get-Copy
        $copy | Should -HaveCount 2
        $second.Text | Should -Match "before this run writes to it: $([regex]::Escape($copy[1].FullName))\r?\n"

        $third = Invoke-Tool $script:back
        Assert-Code $third 0
        (Get-Vault)['changed'].value | Should -BeExactly 'made-up-newer'
        $all = Get-Copy
        $all | Should -HaveCount 3
        foreach ($path in $all.FullName) { $third.Text | Should -Match "$([regex]::Escape($path))\r?\n" }
        (Get-FileHash $all[0].FullName).Hash | Should -Be $script:print
        foreach ($later in $all[1..2]) {
            (Get-FileHash $later.FullName).Hash | Should -Be $between
            (Get-Acl $later.FullName).Sddl | Should -Be (Get-Acl $all[0].FullName).Sddl
        }
        ([IO.File]::ReadAllText($all[1].FullName) | ConvertFrom-Json -AsHashtable).Where({ $_.name -eq 'changed' })[0].value | Should -BeExactly 'made-up-newest'
        (Invoke-Tool @{ CompareOnly = $true } @{ file = $all[1].FullName }).Text | Should -Match 'Value differs: changed'
    }

    It 'has a save by another program refused <Case> of a repeat' -ForEach @(
        @{ Case = 'during the copy'; In = 'New-VaultCopy'; At = '$now = & $module { Read-StrongboxFile -Path $args[0] } $StoreFile' }
        @{ Case = 'between the copy and the mark'; In = 'Invoke-Reverse'; At = 'Write-FreezeNote $note.FrozenAt -ReverseBegun' }
    ) {
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        Test-ReadOnly | Should -BeFalse
        $result = Invoke-Tool $script:back @{ saveAtLine = Get-ToolLine $In $At }
        [IO.File]::ReadAllText("$script:vaultFile.save") | Should -Be 'refused'
        Assert-Code $result 0
        Test-ReadOnly | Should -BeFalse
    }

    It 'writes nothing on a repeat when <Case>' -ForEach @(
        @{ Case = 'the copy cannot be made'; Said = 'Stopped: '; Break = { $null = New-Item -ItemType Directory -Path "$($args[0])-2"; @{} } }
        @{ Case = 'the copy does not match the file'; Said = 'does not match'; Break = { @{ saveAnyway = $true; saveAtLine = Get-ToolLine 'New-VaultCopy' '$now = & $module { Read-StrongboxFile -Path $args[0] } $StoreFile' } } }
    ) {
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        $first = (Get-Copy)[0].FullName
        $mark = Get-Mark
        $vault = [IO.File]::ReadAllText($script:vaultFile)
        $result = Invoke-Tool $script:back (& $Break $first)
        Assert-Code $result 1
        $result.Text | Should -Match $Said
        Test-ReadOnly | Should -BeTrue
        [IO.File]::ReadAllText($script:vaultFile).TrimEnd() | Should -BeExactly $vault
        Get-WriteCount | Should -Be 1
        Get-Mark | Should -Be $mark
        @(Get-Copy | Where-Object { $_ -is [IO.FileInfo] }).FullName | Should -Be $first
        (Get-FileHash $first).Hash | Should -Be $script:print
    }

    It 'does not call a copy the first one when the first is gone' {
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        $first = (Get-Copy)[0].FullName
        [IO.File]::Delete($first)
        $result = Invoke-Tool $script:back
        Assert-Code $result 0
        (Get-Copy).FullName | Should -Be "$first-2"
        $result.Text | Should -Not -Match 'as it was before the first write'
    }

    It 'says of the copy after a new freeze that it is from before the first write since then' {
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        $older = (Get-Copy)[0].FullName
        Assert-Code (Invoke-Tool @{ Freeze = $true }) 0
        $script:back.WindowsStarted = Get-LaterStart
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        $newer = @((Get-Copy).FullName -ne $older)
        $newer | Should -HaveCount 1
        $result = Invoke-Tool $script:back
        Assert-Code $result 0
        $result.Text | Should -Match "as it was before the first write since it was last frozen: $([regex]::Escape($newer[0]))\r?\n"
    }

    It 'says at -Freeze that a -Reverse was cut off, and names its copies' {
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        (Invoke-Tool $script:back @{ killAfter = 1 }).Code | Should -Not -Be 0
        $copy = Get-Copy
        $copy | Should -HaveCount 2
        $result = Invoke-Tool @{ Freeze = $true }
        Assert-Code $result 0
        $result.Text | Should -Match "-Reverse was cut off.*$([regex]::Escape($copy[0].FullName)).*$([regex]::Escape($copy[1].FullName)).*-CompareOnly"
        $result.Text | Should -Match 'could be written until now.*-CompareOnly'
        Test-ReadOnly | Should -BeTrue
        Get-Mark | Should -BeNullOrEmpty

        $again = Invoke-Tool @{ Freeze = $true }
        Assert-Code $again 0
        $again.Text | Should -Not -Match 'cut off|until now'
        Assert-Code (Invoke-Tool $script:back) 0
        (Get-FileHash $copy[0].FullName).Hash | Should -Be $script:print
    }

    It 'does not say that a new secret has old notes in the copy' {
        $line = Get-ToolLine 'Invoke-Reverse' 'Set-StoreFileFrozen $false'
        (Invoke-Tool $script:back @{ killAtLine = $line }).Code | Should -Not -Be 0
        $result = Invoke-Tool $script:back
        Assert-Code $result 0
        $result.Text | Should -Match 'Absent from the old vault.*: tools\.Added\r?\n'
        $result.Text | Should -Not -Match 'Their old notes'
        $result.Text | Should -Match 'Any of these that the old vault held before.*Do not put a copy back'
    }

    It 'does not touch the file when the mark cannot be written' {
        $time = [IO.File]::GetLastWriteTimeUtc($script:vaultFile)
        $reader = [IO.File]::Open($script:freeze, 'Open', 'Read', 'Read')
        try { Assert-Code (Invoke-Tool $script:back) 1 } finally { $reader.Dispose() }
        Get-Copy | Should -HaveCount 1 -Because 'the run got as far as the mark'
        Get-WriteCount | Should -Be 0
        (Get-FileHash $script:vaultFile).Hash | Should -Be $script:print
        Test-ReadOnly | Should -BeTrue
        [IO.File]::GetLastWriteTimeUtc($script:vaultFile) | Should -Be $time
    }

    It 'names each secret that a killed run may have cost its old notes' {
        $first = Invoke-Tool $script:back @{ killAfter = 1 }
        $first.Code | Should -Not -Be 0
        $first.Text | Should -Not -Match 'Absent from the old vault'
        $vault = Get-Vault
        $vault.Remove('changed')
        Set-Vault @($vault.Values)
        $second = Invoke-Tool $script:back
        Assert-Code $second 0
        $second.Text | Should -Match 'Absent from the old vault.*: changed\r?\n'
        $second.Text | Should -Not -Match 'Absent from the old vault.*: (same|removed)\r?\n'
        $second.Text | Should -Match "old notes only in a copy from an earlier run: \S*$([regex]::Escape((Get-Copy)[0].Name))\. Do not put a copy back"
        (Get-Vault)['changed'].metadata.Keys | Should -Not -Contain 'RotationDays'
    }

    It 'names no secret as absent when the run before it ended by itself' {
        Assert-Code (Invoke-Tool $script:back @{ failOn = 'changed' }) 1
        $result = Invoke-Tool $script:back
        Assert-Code $result 0
        $result.Text | Should -Not -Match 'Absent from the old vault'
    }

    It 'writes nothing when a new record is <Case>, and names it' -ForEach @(
        @{ Case = 'damaged'; Break = { [IO.File]::WriteAllText($args[0], '{"format":1,"na') } }
        @{ Case = 'sealed by another account'; Break = {
                $record = [IO.File]::ReadAllText($args[0]) | ConvertFrom-Json -DateKind String
                $record.value = 'AAAA'
                [IO.File]::WriteAllText($args[0], ($record | ConvertTo-Json))
            }
        }
    ) {
        & $Break (Join-Path $script:store 's_same.json')
        $result = Invoke-Tool $script:back
        Assert-Code $result 1
        $result.Text | Should -Match 'Cannot be read in the new store: same'
        (Get-FileHash $script:vaultFile).Hash | Should -Be $script:print
        Get-WriteCount | Should -Be 0
        Test-ReadOnly | Should -BeTrue
        $script:freeze | Should -Exist
    }

    It 'freezes the file again when a write fails, without the value in what it says' {
        $result = Invoke-Tool $script:back @{ failOn = 'tools.Added' }
        Assert-Code $result 1
        $result.Text | Should -Match 'tools\.Added.*StandInFailed'
        Test-ReadOnly | Should -BeTrue
        $script:freeze | Should -Exist
        Get-Mark | Should -BeNullOrEmpty -Because 'a file made writable from here on is no longer known to be the older one'
        $copy = Get-Copy
        $result.Text | Should -Match ([regex]::Escape($copy[0].FullName))
        Assert-Code (Invoke-Tool $script:back) 0
        Get-Copy | Should -HaveCount 2
        (Get-FileHash $copy[0].FullName).Hash | Should -Be $script:print
    }

    It 'leaves the file as it is when it cannot be copied first' {
        $time = [datetime]::ParseExact((Get-FreezeTime), 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind')
        $null = New-Item -ItemType Directory -Path (Join-Path $env:STRONGBOX_HOME "storefile-$($time.ToString('yyyyMMdd-HHmmssfffffff', [cultureinfo]::InvariantCulture))")
        Assert-Code (Invoke-Tool $script:back) 1
        (Get-FileHash $script:vaultFile).Hash | Should -Be $script:print
        Test-ReadOnly | Should -BeTrue
        Get-Mark | Should -BeNullOrEmpty
    }

    It 'leaves a store of the same content alone, and thaws the file' {
        Remove 'tools.Added'
        Save @{ Name = 'changed'; Value = 'made-up-old' }
        Assert-Code (Invoke-Tool $script:back) 0
        Get-WriteCount | Should -Be 0
        Test-ReadOnly | Should -BeFalse
        $script:freeze | Should -Not -Exist
    }
}
