#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force

    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedClaude = $env:CLAUDECODE
    $script:pwsh = (Get-Process -Id $PID).Path
    # The words by which callers decide that a secret does not exist.
    $script:missingWords = 'not found|missing|unreadable'

    function Use-NewStore {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        InModuleScope Strongbox { Initialize-StrongboxStore }
    }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Get-Record([string] $Name) { InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecord -Name $N } }
    function Get-StoredValue([string] $Name) {
        InModuleScope Strongbox -Parameters @{ N = $Name } { Read-StrongboxValue -Record (Get-StrongboxRecord -Name $N) -Use code }
    }
    function Get-StoredName { @(InModuleScope Strongbox { Get-StrongboxRecord }).Name | Sort-Object }
    function Get-RecordFile([string] $Name) {
        InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecordPath -Name $N -StoreHome (Get-StrongboxHome) }
    }
    function Set-Damage([string] $Name) { [IO.File]::WriteAllText((Get-RecordFile $Name), '{"format":1,"na') }
    function Send([string] $Name, [string] $Target, [string] $State = 'sent', [string] $Place = 'made/up/place') {
        InModuleScope Strongbox -Parameters @{ N = $Name; T = $Target; S = $State; P = $Place } {
            Save-StrongboxSent -Project 'owner/repo' -Target $T -Place $P -Records @(Get-StrongboxRecord -Name $N) -State $S
        }
    }
    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function New-Repo([string] $Origin = 'https://example.invalid/owner/repo.git') {
        $repo = New-Folder
        git init --quiet $repo
        git -C $repo remote add origin $Origin
        $repo
    }
    function New-BrokenRepo {
        $repo = New-Folder
        [IO.File]::WriteAllText((Join-Path $repo '.git'), 'gitdir: gone')
        $repo
    }
    function Get-ThrownError([scriptblock] $Action) {
        try { $null = & $Action } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Assert-Error($ErrorRecord, [string] $Id) {
        $ErrorRecord.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        if ($Id -eq 'GetSecretNotFound') { $ErrorRecord.Exception.Message | Should -Match 'not found' }
        else { $ErrorRecord.Exception.Message | Should -Not -Match $script:missingWords }
        $ErrorRecord.Exception.ToString() | Should -Not -Match 'made-up'
    }
    function Start-Child([string] $Script) {
        $start = [Diagnostics.ProcessStartInfo]::new($script:pwsh)
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', "Import-Module '$script:modulePath'; $Script") { $start.ArgumentList.Add($argument) }
        $process = [Diagnostics.Process]::Start($start)
        $process.StandardInput.Close()
        [pscustomobject]@{ Process = $process; Output = $process.StandardOutput.ReadToEndAsync(); Errors = $process.StandardError.ReadToEndAsync() }
    }
    function Wait-Child($Child, [int] $Seconds = 60) {
        if (-not $Child.Process.WaitForExit($Seconds * 1000)) { throw "The child process did not end within $Seconds seconds." }
        [pscustomobject]@{ ExitCode = $Child.Process.ExitCode; Output = $Child.Output.Result; Errors = $Child.Errors.Result }
    }
    function Stop-Child($Children) {
        foreach ($child in $Children) {
            if (-not $child.Process.HasExited) { $child.Process.Kill($true); $child.Process.WaitForExit() }
            $child.Process.Dispose()
        }
    }
    function Invoke-Child([string] $Script) {
        $child = Start-Child $Script
        try { Wait-Child $child } finally { Stop-Child $child }
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $script:savedHome
    $env:CLAUDECODE = $script:savedClaude
}

Describe 'Set-StrongboxSecret' {
    BeforeEach { Use-NewStore; Push-Location (New-Folder) }
    AfterEach { Pop-Location }

    It 'stores the value and the notes, and returns nothing' {
        Set-StrongboxSecret -Name 'tools.Example' -Value 'made-up' -Purpose 'why' -Owner 'me' 6>&1 | Should -BeNullOrEmpty
        Get-StoredValue 'tools.Example' | Should -BeExactly 'made-up'
        $record = Get-Record 'tools.Example'
        $record.Purpose | Should -BeExactly 'why'
        $record.Owner | Should -BeExactly 'me'
    }

    It 'takes the name and the value by position' {
        Set-StrongboxSecret 'x' 'made-up'
        Get-StoredValue 'x' | Should -BeExactly 'made-up'
    }

    It 'keeps the notes it is not given, and clears one given empty' {
        Set-StrongboxSecret -Name 'x' -Value 'made-up' -Purpose 'why' -Owner 'me'
        Set-StrongboxSecret -Name 'x' -Value 'made-up-2'
        (Get-Record 'x').Purpose | Should -BeExactly 'why'
        (Get-Record 'x').Owner | Should -BeExactly 'me'
        Set-StrongboxSecret -Name 'x' -Value 'made-up-3' -Owner ''
        (Get-Record 'x').Purpose | Should -BeExactly 'why'
        (Get-Record 'x').Owner | Should -BeNullOrEmpty
    }

    It 'stores a value of <Case> as it is' -ForEach @(
        @{ Case = 'several lines, quotes and accents'; Text = "a `"b`" 'c'`r`n`$d $([char]0xE9)`n" }
        @{ Case = 'one space'; Text = ' ' }
        @{ Case = 'text that looks like a parameter'; Text = '-Owner' }
    ) {
        Set-StrongboxSecret -Name 'x' -Value $Text
        [string]::Equals((Get-StoredValue 'x'), $Text, 'Ordinal') | Should -BeTrue
    }

    It 'refuses <Case> as a value and keeps the old one' -ForEach @(
        @{ Case = 'none'; Arguments = @{} }
        @{ Case = 'an empty text'; Arguments = @{ Value = '' } }
        @{ Case = 'null'; Arguments = @{ Value = $null } }
        @{ Case = 'a secure string'; Arguments = @{ Value = [Security.SecureString]::new() } }
        @{ Case = 'a list of lines'; Arguments = @{ Value = @('made-up-1', 'made-up-2') } }
        @{ Case = 'a list of one line'; Arguments = @{ Value = @('made-up-1') } }
        @{ Case = 'a number, whose text can differ from what was typed,'; Arguments = @{ Value = 0123 } }
        @{ Case = 'a hashtable'; Arguments = @{ Value = @{ a = 'made-up-1' } } }
    ) {
        Save @{ Name = 'x'; Value = 'made-up' }
        Assert-Error (Get-ThrownError { Set-StrongboxSecret -Name 'x' @Arguments }) 'StrongboxValueRefused'
        Assert-Error (Get-ThrownError { Set-StrongboxSecret -Name 'y' @Arguments }) 'StrongboxValueRefused'
        Get-StoredValue 'x' | Should -BeExactly 'made-up'
        Get-StoredName | Should -Be @('x')
    }

    It 'no longer takes -RotationDays, and stores nothing then' {
        Assert-Error (Get-ThrownError { Set-StrongboxSecret -Name 'x' -Value 'made-up' -RotationDays 90 }) 'StrongboxArgumentRefused'
        Get-StoredName | Should -BeNullOrEmpty
    }

    It 'refuses to write over a damaged record' {
        Save @{ Name = 'x'; Value = 'made-up' }
        Set-Damage 'x'
        Assert-Error (Get-ThrownError { Set-StrongboxSecret -Name 'x' -Value 'made-up-2' }) 'StrongboxRecordDamaged'
    }

    It 'leaves no value in the error of a write that fails' {
        $run = Invoke-Child @'
& (Get-Module Strongbox) { function script:Move-StrongboxFile { throw [InvalidOperationException]::new('stopped here') } }
try { Set-StrongboxSecret -Name x -Value ('made-up' + '-value') *>&1 | Out-String } catch { 'failed' }
Get-Error -Newest 10 | Out-String -Width 400
$Error | Format-List * -Force | Out-String -Width 400
'@
        $run.Output | Should -Match 'failed'
        $run.Output | Should -Match 'stopped here'
        # PowerShell quotes the source line in an error, so the script above does not spell the value out.
        "$($run.Output)$($run.Errors)" | Should -Not -Match 'made-up-value'
    }

    Context 'a global write inside a repo' {
        BeforeEach { Set-Location -LiteralPath (New-Repo) }

        It 'says that <Case> hides it, and how to name that one' -ForEach @(
            @{ Case = 'a project secret'; Prepare = { } }
            @{ Case = 'a damaged project record'; Prepare = { Set-Damage 'x::owner/repo' } }
        ) {
            Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
            . $Prepare
            $said = @(Set-StrongboxSecret -Name 'x' -Value 'made-up-2' 6>&1)
            $said | Should -HaveCount 1
            $said[0] | Should -BeOfType [Management.Automation.InformationRecord]
            "$said" | Should -Match "global.*'x::owner/repo'"
            "$said" | Should -Not -Match 'made-up'
            Get-StoredValue 'x' | Should -BeExactly 'made-up-2'
        }

        It 'says nothing when no project secret hides it' {
            Save @{ Name = 'x::owner/other'; Value = 'made-up' }
            Set-StrongboxSecret -Name 'x' -Value 'made-up' 6>&1 | Should -BeNullOrEmpty
            Set-StrongboxSecret -Name ('k' * 195) -Value 'made-up' 6>&1 | Should -BeNullOrEmpty
        }

        It 'says nothing about a write to the project''s secret' {
            Set-StrongboxSecret -Name 'x' -Value 'made-up' -Scope Project 6>&1 | Should -BeNullOrEmpty
            Set-StrongboxSecret -Name 'x::owner/repo' -Value 'made-up' 6>&1 | Should -BeNullOrEmpty
        }

        It 'is finished, and says what it cannot tell, when the project is unknown' {
            Set-Location -LiteralPath (New-BrokenRepo)
            "$(Set-StrongboxSecret -Name 'x' -Value 'made-up' 6>&1)" | Should -Match "'x'.*global.*cannot be told: The project of the current folder is unknown"
            Get-StoredValue 'x' | Should -BeExactly 'made-up'
        }
    }

    Context '-IfAbsent' {
        It 'stores a new secret and leaves an existing one alone' {
            Set-StrongboxSecret -Name 'x' -Value 'made-up' -IfAbsent
            $before = Get-Record 'x'
            Assert-Error (Get-ThrownError { Set-StrongboxSecret -Name 'X' -Value 'other' -Purpose 'new' -IfAbsent }) 'StrongboxSecretExists'
            Get-Record 'x' | ConvertTo-Json | Should -BeExactly ($before | ConvertTo-Json)
        }

        It 'stores exactly one value when two processes race' {
            $rounds = 30
            $go = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).go"
            $children = @()
            try {
                $children = foreach ($who in 'a', 'b') {
                    Start-Child @"
[IO.File]::WriteAllText('$go.$who', '')
while (-not [IO.File]::Exists('$go')) { [Threading.Thread]::Sleep(5) }
`$start = [IO.File]::GetLastWriteTimeUtc('$go').AddMilliseconds(500)
foreach (`$i in 1..$rounds) {
    while ([datetime]::UtcNow -lt `$start.AddMilliseconds(100 * `$i)) { }
    try { Set-StrongboxSecret -Name "race`$i" -Value "made-up-$who-`$i" -IfAbsent; "`$i won" } catch { "`$i `$(`$_.FullyQualifiedErrorId)" }
}
"@
                }
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (-not ([IO.File]::Exists("$go.a") -and [IO.File]::Exists("$go.b"))) {
                    if ($clock.Elapsed.TotalSeconds -gt 60) { throw 'The racing processes did not start.' }
                    Start-Sleep -Milliseconds 20
                }
                [IO.File]::WriteAllText($go, '')
                $a, $b = $children | ForEach-Object { , @((Wait-Child $_).Output -split '\r?\n' -ne '') }
            } finally { Stop-Child $children }

            $a | Should -HaveCount $rounds
            $b | Should -HaveCount $rounds
            foreach ($i in 1..$rounds) {
                $won = @(if ($a[$i - 1] -ceq "$i won") { 'a' }; if ($b[$i - 1] -ceq "$i won") { 'b' })
                $won | Should -HaveCount 1
                $lost = $won[0] -eq 'a' ? $b[$i - 1] : $a[$i - 1]
                $lost | Should -Match "^$i StrongboxSecretExists(,|$)"
                Get-StoredValue "race$i" | Should -BeExactly "made-up-$($won[0])-$i"
            }
        }
    }

    Context 'which project it writes to' {
        It 'is none by default, also inside a repo' {
            Set-Location -LiteralPath (New-Repo)
            Set-StrongboxSecret -Name 'x' -Value 'made-up'
            Set-StrongboxSecret -Name 'y' -Value 'made-up' -Scope global
            Get-StoredName | Should -Be @('x', 'y')
        }

        It 'is the current repo''s with -Scope Project' {
            Save @{ Name = 'x'; Value = 'made-up-global' }
            Set-Location -LiteralPath (New-Repo)
            Set-StrongboxSecret -Name 'x' -Value 'made-up' -Scope Project
            (Get-Record 'x::owner/repo').Project | Should -BeExactly 'owner/repo'
            Get-StoredValue 'x::owner/repo' | Should -BeExactly 'made-up'
            Get-StoredValue 'x' | Should -BeExactly 'made-up-global'
        }

        It 'is the one given with -Project, also inside another repo' {
            Set-Location -LiteralPath (New-Repo 'https://example.invalid/owner/other.git')
            Set-StrongboxSecret -Name 'x' -Value 'made-up' -Scope Project -Project 'owner/repo'
            Get-StoredName | Should -Be @('x::owner/repo')
        }

        It 'is the one in the name, whatever -Scope says: <Case>' -ForEach @(
            @{ Case = 'none'; Arguments = @{} }
            @{ Case = 'Global'; Arguments = @{ Scope = 'Global' } }
            @{ Case = 'Project'; Arguments = @{ Scope = 'Project' } }
            @{ Case = 'the same project'; Arguments = @{ Scope = 'Project'; Project = 'Owner/Repo' } }
        ) {
            foreach ($folder in (New-Repo 'https://example.invalid/owner/other.git'), (New-BrokenRepo)) {
                Set-Location -LiteralPath $folder
                Set-StrongboxSecret -Name 'x::owner/repo' -Value 'made-up' @Arguments
                Get-StoredName | Should -Be @('x::owner/repo')
            }
        }

        It 'fails and stores nothing with <Case>' -ForEach @(
            @{ Case = '-Scope Project outside a repo'; Id = 'StrongboxProjectUnknown'; Go = { New-Folder }; Arguments = @{ Name = 'x'; Scope = 'Project' } }
            @{ Case = '-Scope Project in a repo git refuses'; Id = 'StrongboxProjectUnknown'; Go = { New-BrokenRepo }; Arguments = @{ Name = 'x'; Scope = 'Project' } }
            @{ Case = 'an empty -Project'; Id = 'StrongboxProjectRefused'; Go = { New-Repo }; Arguments = @{ Name = 'x'; Scope = 'Project'; Project = '' } }
            @{ Case = '-Project without -Scope Project'; Id = 'StrongboxProjectRefused'; Go = { New-Repo }; Arguments = @{ Name = 'x'; Project = 'owner/repo' } }
            @{ Case = 'a -Project other than the one in the name'; Id = 'StrongboxProjectRefused'; Go = { New-Repo }; Arguments = @{ Name = 'x::owner/repo'; Scope = 'Project'; Project = 'owner/other' } }
            @{ Case = 'an unknown -Scope'; Id = 'StrongboxScopeRefused'; Go = { New-Repo }; Arguments = @{ Name = 'x'; Scope = 'Projekt' } }
            @{ Case = 'a name whose last colon would move into the project'; Id = 'StrongboxNameRefused'; Go = { New-Repo }; Arguments = @{ Name = 'x:'; Scope = 'Project' } }
        ) {
            Set-Location -LiteralPath (. $Go)
            Assert-Error (Get-ThrownError { Set-StrongboxSecret -Value 'made-up' @Arguments }) $Id
            Get-StoredName | Should -BeNullOrEmpty
        }
    }
}

Describe 'Set-StrongboxNote' {
    BeforeEach { Use-NewStore; Save @{ Name = 'x'; Value = 'made-up'; Purpose = 'why'; Owner = 'me' }; Push-Location (New-Folder) }
    AfterEach { Pop-Location }

    It 'changes the note it is given and nothing else' {
        $before = Get-Record 'x'
        Set-StrongboxNote -Name 'x' -Purpose 'because' 6>&1 | Should -BeNullOrEmpty
        $before.Purpose = 'because'
        Get-Record 'x' | ConvertTo-Json | Should -BeExactly ($before | ConvertTo-Json)
        Set-StrongboxNote -Name 'x' -Owner 'you'
        $before.Owner = 'you'
        Get-Record 'x' | ConvertTo-Json | Should -BeExactly ($before | ConvertTo-Json)
    }

    It 'clears a note given empty' {
        Set-StrongboxNote -Name 'x' -Purpose ''
        (Get-Record 'x').Purpose | Should -BeNullOrEmpty
        (Get-Record 'x').Owner | Should -BeExactly 'me'
    }

    It 'notes the secret that a read here would give' {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Set-Location -LiteralPath (New-Repo)
        Set-StrongboxNote -Name 'x' -Purpose 'project'
        (Get-Record 'x::owner/repo').Purpose | Should -BeExactly 'project'
        (Get-Record 'x').Purpose | Should -BeExactly 'why'
    }

    It 'says which secret a short name stood for inside a repo: <Case>' -ForEach @(
        @{ Case = 'the global one'; Stored = 'x'; Says = "'x'.*global" }
        @{ Case = 'the project''s'; Stored = 'x::owner/repo'; Says = "'x::owner/repo'.*of project 'owner/repo'" }
    ) {
        Save @{ Name = $Stored; Value = 'made-up' }
        Set-Location -LiteralPath (New-Repo)
        $said = @(Set-StrongboxNote -Name 'X' -Purpose 'because' 6>&1)
        $said | Should -HaveCount 1
        $said[0] | Should -BeOfType [Management.Automation.InformationRecord]
        "$said" | Should -MatchExactly $Says
        (Get-Record $Stored).Purpose | Should -BeExactly 'because'
    }

    It 'says nothing when the name holds the project' {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Set-Location -LiteralPath (New-Repo)
        Set-StrongboxNote -Name 'x::owner/repo' -Purpose 'because' 6>&1 | Should -BeNullOrEmpty
    }

    It 'refuses a call without a note' {
        Assert-Error (Get-ThrownError { Set-StrongboxNote -Name 'x' }) 'StrongboxNoteRefused'
    }

    It 'reports a missing secret as not found, and creates nothing' {
        Assert-Error (Get-ThrownError { Set-StrongboxNote -Name 'none' -Purpose 'why' }) 'GetSecretNotFound'
        Assert-Error (Get-ThrownError { Set-StrongboxNote -Name 'x::owner/repo' -Purpose 'why' }) 'GetSecretNotFound'
        Get-StoredName | Should -Be @('x')
    }

    It 'says nothing about sent copies, which stay current' {
        Send 'x' 'api'
        Set-StrongboxNote -Name 'x' -Purpose 'because' 6>&1 | Should -BeNullOrEmpty
        (Get-StrongboxSentList).State | Should -Be 'current'
    }
}

Describe 'New-StrongboxPassword' {
    BeforeEach { Use-NewStore; Push-Location (New-Folder) }
    AfterEach { Pop-Location }

    It 'stores a password of the requested length and returns nothing' {
        New-StrongboxPassword -Name 'tools.Example' -Length 32 -Purpose 'why' -Owner 'me' *>&1 | Should -BeNullOrEmpty
        (Get-StoredValue 'tools.Example').Length | Should -Be 32
        (Get-Record 'tools.Example').Purpose | Should -BeExactly 'why'
        (Get-Record 'tools.Example').Owner | Should -BeExactly 'me'
        New-StrongboxPassword 'other'
        (Get-StoredValue 'other').Length | Should -Be 24
    }

    It 'refuses to replace an existing secret without -Force' {
        Save @{ Name = 'tools.Example'; Value = 'made-up' }
        $thrown = Get-ThrownError { New-StrongboxPassword -Name 'tools.Example' }
        Assert-Error $thrown 'StrongboxSecretExists'
        $thrown.Exception.Message | Should -BeLike '*already exists*-Force*'
        Get-StoredValue 'tools.Example' | Should -BeExactly 'made-up'
    }

    It 'replaces an existing secret with -Force and keeps its notes' {
        Save @{ Name = 'tools.Example'; Value = 'made-up'; Purpose = 'why'; Owner = 'me' }
        New-StrongboxPassword -Name 'tools.Example' -Force
        Get-StoredValue 'tools.Example' | Should -Not -BeExactly 'made-up'
        (Get-Record 'tools.Example').Purpose | Should -BeExactly 'why'
        (Get-Record 'tools.Example').Owner | Should -BeExactly 'me'
    }

    It 'replaces a damaged record only with -Force' {
        Save @{ Name = 'x'; Value = 'made-up' }
        Set-Damage 'x'
        Assert-Error (Get-ThrownError { New-StrongboxPassword -Name 'x' }) 'StrongboxRecordDamaged'
        New-StrongboxPassword -Name 'x' -Force
        (Get-StoredValue 'x').Length | Should -Be 24
    }

    It 'stores a global password inside a repo that has no secret of that name' {
        Set-Location -LiteralPath (New-Repo)
        New-StrongboxPassword -Name 'x'
        Get-StoredName | Should -Be @('x')
    }

    It 'refuses a global password that <Case> would hide, also with -Force' -ForEach @(
        @{ Case = 'a project secret'; Id = 'StrongboxSecretHidden'; Prepare = { } }
        @{ Case = 'a damaged project record'; Id = 'StrongboxRecordDamaged'; Prepare = { Set-Damage 'x::owner/repo' } }
    ) {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        . $Prepare
        Set-Location -LiteralPath (New-Repo)
        foreach ($force in $false, $true) {
            Assert-Error (Get-ThrownError { New-StrongboxPassword -Name 'x' -Force:$force }) $Id
        }
        [IO.File]::Exists((Get-RecordFile 'x')) | Should -BeFalse
    }

    It 'stores nothing when the project is unknown' {
        Set-Location -LiteralPath (New-BrokenRepo)
        Assert-Error (Get-ThrownError { New-StrongboxPassword -Name 'x' }) 'StrongboxProjectUnknown'
        Get-StoredName | Should -BeNullOrEmpty
    }

    It 'stores a password under a name too long to have a project' {
        Set-Location -LiteralPath (New-Repo)
        New-StrongboxPassword -Name ('k' * 195)
        (Get-StoredValue ('k' * 195)).Length | Should -Be 24
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a project name'; Id = 'StrongboxNameRefused'; Arguments = @{ Name = 'x::owner/repo' } }
        @{ Case = 'a length under 12'; Id = 'StrongboxLengthRefused'; Arguments = @{ Name = 'x'; Length = 11 } }
        @{ Case = 'a length over 128'; Id = 'StrongboxLengthRefused'; Arguments = @{ Name = 'x'; Length = 129 } }
    ) {
        Assert-Error (Get-ThrownError { New-StrongboxPassword @Arguments }) $Id
        Get-StoredName | Should -BeNullOrEmpty
    }

    It 'shows the password on no stream when <Case>' -ForEach @(
        @{ Case = 'it is stored'; Break = ''; Expected = 'ended' }
        @{ Case = 'the write fails'; Break = 'function script:Move-StrongboxFile { throw [InvalidOperationException]::new("stopped here") }'; Expected = 'stopped here' }
    ) {
        $run = Invoke-Child @"
`$VerbosePreference = `$DebugPreference = `$InformationPreference = 'Continue'
& (Get-Module Strongbox) { function script:New-StrongboxRandomString { 'made-up' + '-password' }; $Break }
try { New-StrongboxPassword -Name x -Verbose -Debug -InformationAction Continue -OutVariable out -InformationVariable info *>&1 | Out-String } catch { "`$_" }
"out=[`$out] info=[`$info]"
Get-Error -Newest 10 | Out-String -Width 400
`$Error | Format-List * -Force | Out-String -Width 400
'ended'
"@
        $run.Output | Should -Match $Expected
        "$($run.Output)$($run.Errors)" | Should -Not -Match 'made-up-password'
        if (-not $Break) { Get-StoredValue 'x' | Should -BeExactly 'made-up-password' }
    }

    It 'always includes every character class, even at the minimum length' {
        InModuleScope Strongbox {
            $values = 1..200 | ForEach-Object { New-StrongboxRandomString -Length 12 }
            $values | ForEach-Object {
                $_.Length | Should -Be 12
                $_ | Should -MatchExactly '[a-z]'
                $_ | Should -MatchExactly '[A-Z]'
                $_ | Should -MatchExactly '[2-9]'
                $_ | Should -MatchExactly '[^a-zA-Z0-9]'
            }
            ($values | Select-Object -Unique).Count | Should -Be 200
        }
    }
}

Describe 'Remove-StrongboxSecret' {
    BeforeEach { Use-NewStore; Save @{ Name = 'x'; Value = 'made-up' }; Push-Location (New-Folder) }
    AfterEach { Pop-Location }

    It 'removes the secret and returns nothing' {
        Remove-StrongboxSecret -Name 'X' 6>&1 | Should -BeNullOrEmpty
        Get-StoredName | Should -BeNullOrEmpty
    }

    It 'removes the project''s own secret inside its repo, and only that one' {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Save @{ Name = 'x::owner/other'; Value = 'made-up' }
        Set-Location -LiteralPath (New-Repo)
        Remove-StrongboxSecret -Name 'x'
        Get-StoredName | Should -Be @('x', 'x::owner/other')
    }

    It 'says which secret a short name stood for inside a repo, the project''s first and then the global one' {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Set-Location -LiteralPath (New-Repo)
        $said = @(Remove-StrongboxSecret -Name 'X' 6>&1)
        $said | Should -HaveCount 1
        $said[0] | Should -BeOfType [Management.Automation.InformationRecord]
        "$said" | Should -MatchExactly "'x::owner/repo'.*of project 'owner/repo'"
        Get-StoredName | Should -Be @('x')
        $said = @(Remove-StrongboxSecret -Name 'X' 6>&1)
        $said | Should -HaveCount 1
        "$said" | Should -MatchExactly "'x'.*global"
        Get-StoredName | Should -BeNullOrEmpty
    }

    It 'says nothing when the name holds the project' {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Set-Location -LiteralPath (New-Repo)
        Remove-StrongboxSecret -Name 'x::owner/repo' 6>&1 | Should -BeNullOrEmpty
    }

    It 'is finished when the project can no longer be told afterwards' {
        $script:asked = 0
        Mock -ModuleName Strongbox Resolve-StrongboxProjectScope { if ($script:asked++) { throw 'git is gone' }; 'owner/repo' }
        "$(Remove-StrongboxSecret -Name 'x' 6>&1)" | Should -Match "'x'.*global"
        Get-StoredName | Should -BeNullOrEmpty
    }

    It 'removes the project named, and never the global one in its place' {
        Assert-Error (Get-ThrownError { Remove-StrongboxSecret -Name 'x::owner/repo' }) 'GetSecretNotFound'
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Remove-StrongboxSecret -Name 'x::owner/repo'
        Get-StoredName | Should -Be @('x')
    }

    It 'removes a damaged record, <Case>' -ForEach @(
        @{ Case = 'global'; Name = 'x'; Left = 'y' }
        @{ Case = 'of the project, beside a good global one'; Name = 'x::owner/repo'; Left = 'x', 'y' }
    ) {
        Save @{ Name = 'y'; Value = 'made-up' }
        Save @{ Name = $Name; Value = 'made-up' }
        Set-Damage $Name
        Set-Location -LiteralPath (New-Repo)
        Remove-StrongboxSecret -Name 'x'
        Get-StoredName | Should -Be @($Left)
    }

    It 'removes nothing when the project''s record is held by another program' {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Set-Location -LiteralPath (New-Repo)
        $held = [IO.File]::Open((Get-RecordFile 'x::owner/repo'), 'Open', 'ReadWrite', 'None')
        try { Assert-Error (Get-ThrownError { Remove-StrongboxSecret -Name 'x' }) 'StrongboxStoreUnavailable' }
        finally { $held.Dispose() }
        Get-StoredName | Should -Be @('x', 'x::owner/repo')
    }

    It 'removes nothing when the project is unknown' {
        Set-Location -LiteralPath (New-BrokenRepo)
        Assert-Error (Get-ThrownError { Remove-StrongboxSecret -Name 'x' }) 'StrongboxProjectUnknown'
        Get-StoredName | Should -Be @('x')
    }

    It 'reports a missing secret as not found' {
        Assert-Error (Get-ThrownError { Remove-StrongboxSecret -Name 'none' }) 'GetSecretNotFound'
    }
}

Describe 'Sent copies that a write puts out of date' {
    BeforeEach {
        Use-NewStore
        Push-Location (New-Folder)
        Save @{ Name = 'x'; Value = 'made-up' }
        Save @{ Name = 'y'; Value = 'made-up' }
        Send 'x' 'api'
        Send 'x' 'worker' 'may-hold'
        Send 'y' 'unrelated'
    }
    AfterEach { Pop-Location }

    It 'are named on the information stream by <Call>' -ForEach @(
        @{ Call = 'Set-StrongboxSecret'; Write = { Set-StrongboxSecret -Name 'X' -Value 'made-up-2' -InformationVariable said -InformationAction SilentlyContinue; $said } }
        @{ Call = 'New-StrongboxPassword'; Write = { New-StrongboxPassword -Name 'X' -Force -InformationVariable said -InformationAction SilentlyContinue; $said } }
        @{ Call = 'Remove-StrongboxSecret'; Write = { Remove-StrongboxSecret -Name 'X' -InformationVariable said -InformationAction SilentlyContinue; $said } }
    ) {
        $said = @(& $Write)
        $said | Should -HaveCount 2
        $said | ForEach-Object { $_ | Should -BeOfType [Management.Automation.InformationRecord] }
        "$($said[0])" | Should -Match "'api' of 'owner/repo'.*made/up/place"
        "$($said[1])" | Should -Match "'worker' of 'owner/repo'"
        "$said" | Should -Not -Match 'unrelated|made-up'
    }

    It 'are not named by the write of another secret or a new one' {
        Set-StrongboxSecret -Name 'z' -Value 'made-up' 6>&1 | Should -BeNullOrEmpty
        Set-StrongboxSecret -Name 'x::owner/repo' -Value 'made-up' 6>&1 | Should -BeNullOrEmpty
    }

    It 'name a target once at each place' {
        Save @{ Name = 'x'; Value = 'made-up-2' }
        Send 'x' 'api' 'may-hold'
        Send 'x' 'api' 'sent' 'elsewhere'
        $said = @(Set-StrongboxSecret -Name 'x' -Value 'made-up-3' 6>&1) -match "'api'"
        $said | Should -HaveCount 2
        "$said" | Should -Match 'elsewhere'
    }

    It 'include a target whose own record is damaged' {
        $file = InModuleScope Strongbox { Get-StrongboxSentPath -Project 'owner/repo' -Target 'unrelated' -StoreHome (Get-StrongboxHome) }
        [IO.File]::WriteAllText($file, '{')
        "$(Set-StrongboxSecret -Name 'x' -Value 'made-up-2' 6>&1)" | Should -Match "'unrelated' of 'owner/repo' may hold"
    }

    It 'are worded in full for a changed secret, a removed one and a record that cannot be read' {
        $file = InModuleScope Strongbox { Get-StrongboxSentPath -Project 'owner/repo' -Target 'unrelated' -StoreHome (Get-StrongboxHome) }
        [IO.File]::WriteAllText($file, '{')
        $unreadable = "Target 'unrelated' of 'owner/repo' may hold a copy of 'x': the record of what it holds cannot be read."
        @(Set-StrongboxSecret -Name 'x' -Value 'made-up-2' 6>&1 | ForEach-Object { "$_" }) | Should -BeExactly @(
            "Target 'api' of 'owner/repo' at made/up/place holds, or may hold, an out-of-date copy of 'x'."
            $unreadable
            "Target 'worker' of 'owner/repo' at made/up/place holds, or may hold, an out-of-date copy of 'x'."
        )
        @(Remove-StrongboxSecret -Name 'x' 6>&1 | ForEach-Object { "$_" }) | Should -BeExactly @(
            "Target 'api' of 'owner/repo' at made/up/place holds, or may hold, a copy of 'x', which is no longer in the store."
            $unreadable
            "Target 'worker' of 'owner/repo' at made/up/place holds, or may hold, a copy of 'x', which is no longer in the store."
        )
    }

    Context 'after a damaged sent record was replaced from a backup' {
        BeforeAll {
            function Restore-Damaged([string] $Target) {
                InModuleScope Strongbox -Parameters @{ T = $Target } {
                    $made = [datetime]::UtcNow
                    $backup = Get-StrongboxSentRecord | Where-Object Target -EQ $T
                    [IO.File]::WriteAllText((Get-StrongboxSentPath -Project 'owner/repo' -Target $T -StoreHome (Get-StrongboxHome)), '{')
                    $current = Get-StrongboxSentRecord | Where-Object Target -EQ $T
                    Restore-StrongboxSent $backup $current $made (Get-StrongboxHome) $made
                }
            }
            function Send-Whole([string] $Name, [string] $Target, [string] $Place) {
                InModuleScope Strongbox -Parameters @{ N = $Name; T = $Target; P = $Place } {
                    foreach ($state in 'may-hold', 'sent') {
                        Save-StrongboxSent -Project 'owner/repo' -Target $T -Place $P -Records @(Get-StrongboxRecord -Name $N) -State $state -Replace
                    }
                }
            }
            function Get-Notice([string] $Target, [scriptblock] $Write = { Set-StrongboxSecret -Name 'x' -Value 'made-up-2' }) {
                @(& $Write 6>&1 | ForEach-Object { "$_" }) -match "^Target '$Target' "
            }
            $script:because = 'a list of what was sent to it was damaged and restored from a backup, so some sends may be missing from it.'
        }

        It 'a target with unknown sends only is said to have them, by <Call>' -ForEach @(
            @{ Call = 'Set-StrongboxSecret'; Write = { Set-StrongboxSecret -Name 'x' -Value 'made-up-2' } }
            @{ Call = 'Remove-StrongboxSecret'; Write = { Remove-StrongboxSecret -Name 'x' } }
        ) {
            Restore-Damaged 'unrelated'
            Get-Notice 'unrelated' $Write | Should -BeExactly @("Target 'unrelated' of 'owner/repo' may hold an old copy of 'x': $script:because")
        }

        It 'a known place is named beside the unknown sends' {
            Restore-Damaged 'api'
            Get-Notice 'api' | Should -BeExactly @(
                "Target 'api' of 'owner/repo' at made/up/place holds, or may hold, an out-of-date copy of 'x'."
                "Target 'api' of 'owner/repo' may hold an old copy of 'x': $script:because"
            )
        }

        It 'a place that a send has replaced whole since is ruled out, and other places may still hold a copy' {
            Restore-Damaged 'api'
            Send-Whole 'y' 'api' 'made/up/place'
            Get-Notice 'api' | Should -BeExactly @(
                "Target 'api' of 'owner/repo' may hold an old copy of 'x' somewhere other than made/up/place: $script:because"
            )
        }

        It 'every place that a send has replaced whole since is ruled out' {
            Restore-Damaged 'api'
            Send-Whole 'y' 'api' 'made/up/place'
            Send-Whole 'y' 'api' 'elsewhere'
            Get-Notice 'api' | Should -BeExactly @(
                "Target 'api' of 'owner/repo' may hold an old copy of 'x' somewhere other than elsewhere or made/up/place: $script:because"
            )
        }

        It 'a place that got the secret in such a send is named for that copy only' {
            Restore-Damaged 'api'
            Send-Whole 'x' 'api' 'made/up/place'
            Get-Notice 'api' | Should -BeExactly @(
                "Target 'api' of 'owner/repo' at made/up/place holds, or may hold, an out-of-date copy of 'x'."
                "Target 'api' of 'owner/repo' may hold an old copy of 'x' somewhere other than made/up/place: $script:because"
            )
        }
    }

    It 'do not make a finished write fail when they cannot be listed' {
        Mock -ModuleName Strongbox Get-StrongboxSentRecord { throw 'cannot be listed' }
        "$(Set-StrongboxSecret -Name 'x' -Value 'made-up-2' 6>&1)" | Should -Match "'x'.*cannot be listed"
        Get-StoredValue 'x' | Should -BeExactly 'made-up-2'
        Remove-StrongboxSecret -Name 'x'
        Get-StoredName | Should -Be @('y')
    }

    It 'do not make a finished write fail or ask with -InformationAction <Action>' -ForEach @(@{ Action = 'Stop' }, @{ Action = 'Inquire' }) {
        $run = Invoke-Child "Set-StrongboxSecret -Name x -Value made-up-2 -InformationAction $Action 6>&1 | Out-String; 'ended'"
        $run.Output | Should -Match "'api'"
        $run.Output | Should -Match 'ended'
        $run.Errors | Should -BeExactly ''
        Get-StoredValue 'x' | Should -BeExactly 'made-up-2'
    }
}

Describe 'The writing commands' {
    BeforeDiscovery {
        $script:commands = @(
            @{ Command = 'Set-StrongboxSecret'; More = @{ Value = 'made-up' } }
            @{ Command = 'Set-StrongboxNote'; More = @{ Purpose = 'why' } }
            @{ Command = 'New-StrongboxPassword'; More = @{} }
            @{ Command = 'Remove-StrongboxSecret'; More = @{} }
        )
    }
    BeforeEach { Use-NewStore; Push-Location (New-Folder) }
    AfterEach { Pop-Location }

    It 'have no parameter that sets created, changed or valueId' {
        foreach ($command in Get-Command -Module Strongbox -Verb Set, New, Remove, Send) {
            $command.Parameters.Keys | Should -Not -Match '^(Created|Changed|ValueId|StoreHome|NoBackup)$'
        }
    }

    It '<Command> has no mandatory parameter and no confirmation' -ForEach $script:commands {
        $parameters = (Get-Command $Command).Parameters
        $parameters.Values.Attributes | Where-Object { $_ -is [Parameter] -and $_.Mandatory } | Should -BeNullOrEmpty
        $parameters.Keys | Should -Not -Contain 'Confirm'
    }

    It '<Command> refuses a call without a usable name' -ForEach $script:commands {
        foreach ($arguments in @{}, @{ Name = '' }, @{ Name = $null }, @{ Name = 'x::' }, @{ Name = '::owner/repo' }, @{ Name = 'k' * 201 }) {
            Assert-Error (Get-ThrownError { & $Command @arguments @More }) 'StrongboxNameRefused'
        }
        Get-StoredName | Should -BeNullOrEmpty
    }

    It '<Command> refuses an argument it has no place for, and shows no part of it' -ForEach $script:commands {
        Save @{ Name = 'x'; Value = 'old'; Purpose = 'before' }
        $before = Get-Record 'x' | ConvertTo-Json
        $given = ($More.GetEnumerator() | ForEach-Object { "$($_.Key) = '$($_.Value)'" }) -join '; '
        # PowerShell quotes the source line in an error, so the script does not spell the value out.
        $run = Invoke-Child @"
`$secret = 'made-up' + '-value'; `$words = `$secret, `$secret; `$given = @{ $given }
`$ErrorActionPreference = 'SilentlyContinue'
foreach (`$call in { $Command -Name x @given `$secret }, { $Command -Name x @given @words }, { $Command -Name x @given -Vaule `$secret },
    { $Command -Name x @given -Vaule:`$secret }, { $Command -Name x @given -Forse }, { $Command -Nmae `$secret @given }) {
    try { & `$call *>&1 | Out-String; 'went on' } catch { "id=`$(`$_.FullyQualifiedErrorId)"; "`$_" }
}
Get-Error -Newest 10 | Out-String -Width 400
`$Error | Format-List * -Force | Out-String -Width 400
"@
        [regex]::Matches($run.Output, '(?m)^id=StrongboxArgumentRefused') | Should -HaveCount 6
        $run.Output | Should -Not -Match 'went on'
        "$($run.Output)$($run.Errors)" | Should -Not -Match 'made-up-value'
        Get-Record 'x' | ConvertTo-Json | Should -BeExactly $before
        Get-StoredName | Should -Be @('x')
    }

    It '<Command> throws without a store folder, and creates nothing' -ForEach $script:commands {
        [IO.Directory]::Delete($script:store, $true)
        Assert-Error (Get-ThrownError { & $Command -Name 'x' @More }) 'StrongboxStoreUnavailable'
        [IO.Directory]::Exists($script:store) | Should -BeFalse
    }

    It 'stop a caller that silences errors: <Call>' -ForEach @(
        @{ Call = 'Set-StrongboxSecret -Name x -Value $null'; Message = '*is refused*' }
        @{ Call = 'Set-StrongboxSecret -Name x -Value one, two'; Message = '*is refused*' }
        @{ Call = 'Set-StrongboxSecret x one two'; Message = '*refused*' }
        @{ Call = 'Set-StrongboxSecret -Name x -Value made-up -Scope Projekt -ErrorAction SilentlyContinue'; Message = '*is refused*' }
        @{ Call = 'Set-StrongboxSecret -Name x -Value made-up -Scope Project'; Message = '*project*' }
        @{ Call = 'Set-StrongboxNote -Name none -Purpose why'; Message = '*not found*' }
        @{ Call = 'New-StrongboxPassword -Name x -Length 1'; Message = '*is refused*' }
        @{ Call = 'Remove-StrongboxSecret -Name none -ErrorAction Ignore'; Message = '*not found*' }
    ) {
        # A runspace of its own: a try anywhere up the stack, such as Pester's, makes every throw stop the function.
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript("Set-Location -LiteralPath '$TestDrive'; Import-Module '$script:modulePath'; `$ErrorActionPreference = 'SilentlyContinue'; $Call")
            { $shell.Invoke() } | Should -Throw $Message
        } finally { $shell.Dispose() }
        Get-StoredName | Should -BeNullOrEmpty
    }
}
