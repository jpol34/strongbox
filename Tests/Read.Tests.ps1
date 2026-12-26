#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeDiscovery {
    # Each Break makes the read of KEY in a repo of owner/repo fail for a reason other than a missing secret.
    $script:unusable = @(
        @{ Case = 'the store folder is absent'; Id = 'StrongboxStoreUnavailable'; Break = { [IO.Directory]::Delete($script:store, $true) } }
        @{ Case = 'the home folder is not a full path'; Id = 'StrongboxStoreUnavailable'; Break = { $env:STRONGBOX_HOME = 'some\folder' } }
        @{ Case = 'the record is damaged'; Id = 'StrongboxRecordDamaged'; Break = { [IO.File]::WriteAllText((Get-RecordFile 'KEY'), '{"format":1,"na') } }
        @{ Case = 'the record is empty'; Id = 'StrongboxRecordDamaged'; Break = { [IO.File]::WriteAllText((Get-RecordFile 'KEY'), '') } }
        @{ Case = 'the record is held by another program'; Id = 'StrongboxStoreUnavailable'; Break = { $script:held = [IO.File]::Open((Get-RecordFile 'KEY'), 'Open', 'ReadWrite', 'None') } }
        @{ Case = 'the project''s record is damaged beside a good global one'; Id = 'StrongboxRecordDamaged'; Break = { [IO.File]::WriteAllText((Get-RecordFile 'KEY::owner/repo'), '{') } }
        @{ Case = 'the project''s record is held by another program beside a good global one'; Id = 'StrongboxStoreUnavailable'
            Break = { Save @{ Name = 'KEY::owner/repo'; Value = 'made-up-p' }; $script:held = [IO.File]::Open((Get-RecordFile 'KEY::owner/repo'), 'Open', 'ReadWrite', 'None') }
        }
        @{ Case = 'git refuses the repo'; Id = 'StrongboxProjectUnknown'; Break = { Set-Location -LiteralPath (New-BrokenRepo) } }
        @{ Case = 'git refuses the repo and would answer for the one around it'; Id = 'StrongboxProjectUnknown'; Break = { Set-Location -LiteralPath (New-NestedBrokenRepo) } }
        @{ Case = 'a worktree has no main checkout to name its project'; Id = 'StrongboxProjectUnknown'; Break = { Set-Location -LiteralPath (New-BareWorktree) } }
        @{ Case = 'git is not installed'; Id = 'StrongboxProjectUnknown'; Break = { $env:PATH = $script:store } }
    )
    $script:unopened = @(
        @{ Case = 'Windows refuses the value'; Id = 'StrongboxValueLocked'; Break = { Set-SealedValue 'KEY' ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('made-up'))) } }
        @{ Case = 'the read cannot be logged inside Claude Code'; Id = 'StrongboxReadNotLogged'; Break = { $env:CLAUDECODE = '1'; $script:held = [IO.File]::Open($script:log, 'OpenOrCreate', 'ReadWrite', 'None') } }
    )
}

BeforeAll {
    $script:modulePath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1')).Path
    Import-Module $script:modulePath -Force

    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedClaude = $env:CLAUDECODE
    $script:savedPath = $env:PATH
    $script:pwsh = (Get-Process -Id $PID).Path

    # The patterns by which two callers decide that a secret does not exist, copied from their sources.
    $script:kurrentMissing = '^(GetSecretNotFound|empty)(,|$)'
    $script:harnessMissing = 'not found|missing|unreadable'

    function Use-NewStore {
        $env:STRONGBOX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CLAUDECODE = $null
        $script:store = Join-Path $env:STRONGBOX_HOME 'store'
        $script:log = Join-Path $env:STRONGBOX_HOME 'reads.log'
        InModuleScope Strongbox { Initialize-StrongboxStore }
    }
    function Save { $p = $args[0]; InModuleScope Strongbox -Parameters @{ P = $p } { Save-StrongboxRecord @P } }
    function Get-RecordFile([string] $Name) {
        InModuleScope Strongbox -Parameters @{ N = $Name } { Get-StrongboxRecordPath -Name $N -StoreHome (Get-StrongboxHome) }
    }
    function Set-SealedValue([string] $Name, [string] $Sealed) {
        $path = Get-RecordFile $Name
        $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json -DateKind String
        $record.value = $Sealed
        [IO.File]::WriteAllText($path, ($record | ConvertTo-Json))
    }
    function Set-EmptyValue([string] $Name) {
        Set-SealedValue $Name ([Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([byte[]]::new(0), $null, 'CurrentUser')))
    }
    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function New-Repo([string] $Origin) {
        $repo = New-Folder
        git init --quiet $repo
        if ($Origin) { git -C $repo remote add origin $Origin }
        $repo
    }
    function New-Worktree([string] $Repo) {
        # A linked worktree, which has another folder name than its main checkout.
        $tree = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        git -C $Repo -c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false -c core.hooksPath=none commit --quiet --allow-empty -m first
        git -C $Repo worktree add --quiet --detach $tree 2>$null
        $tree
    }
    function New-BareWorktree {
        # A worktree of a bare repo without an origin: there is no main checkout to take a name from.
        $main = New-Repo
        $null = New-Worktree $main
        $bare = "$main.git"
        git clone --quiet --bare $main $bare 2>$null
        git -C $bare remote remove origin
        $tree = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        git -C $bare worktree add --quiet --detach $tree 2>$null
        $tree
    }
    function New-NestedBrokenRepo {
        # A damaged repo inside a healthy one.
        $repo = Join-Path (New-Repo 'https://example.invalid/owner/outer.git') 'inner'
        git init --quiet $repo
        git -C $repo remote add origin 'https://example.invalid/owner/repo.git'
        [IO.File]::Delete((Join-Path $repo '.git/HEAD'))
        $repo
    }
    function New-BrokenRepo {
        # A worktree whose main repo has gone.
        $repo = New-Folder
        [IO.File]::WriteAllText((Join-Path $repo '.git'), 'gitdir: gone')
        $repo
    }
    function Set-Terminal([bool] $Present) {
        if ($Present) { Mock -ModuleName Strongbox Test-StrongboxInteractive { $true } }
        else { Mock -ModuleName Strongbox Test-StrongboxInteractive { $false } }
    }
    function Get-LogLine {
        if (-not [IO.File]::Exists($script:log)) { return }
        [IO.File]::ReadAllLines($script:log) | ForEach-Object { $_ | ConvertFrom-Json -DateKind String }
    }
    function Get-ThrownError([scriptblock] $Action) {
        try { $null = & $Action } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Assert-Missing($ErrorRecord, [string] $Name) {
        $ErrorRecord | Should -BeOfType [Management.Automation.ErrorRecord]
        $ErrorRecord.FullyQualifiedErrorId | Should -Match $script:kurrentMissing
        $ErrorRecord.FullyQualifiedErrorId | Should -Match '^GetSecretNotFound(,|$)'
        $ErrorRecord.Exception.Message | Should -Match $script:harnessMissing
        $ErrorRecord.Exception.Message | Should -Match 'not found'
        $ErrorRecord.Exception.Message | Should -Match ([regex]::Escape($Name))
    }
    function Assert-Unusable($ErrorRecord, [string] $Id) {
        $ErrorRecord.FullyQualifiedErrorId | Should -Match "^$Id(,|$)"
        $ErrorRecord.FullyQualifiedErrorId | Should -Not -Match $script:kurrentMissing
        $ErrorRecord.Exception.Message | Should -Not -Match $script:harnessMissing
        "$ErrorRecord" | Should -Not -Match $script:harnessMissing
        $ErrorRecord.Exception.ToString() | Should -Not -Match 'made-up'
    }
    function Invoke-Child([string] $Script, [hashtable] $Variables = @{}) {
        # Runs a script the way callers do, and returns what each stream held.
        $start = [Diagnostics.ProcessStartInfo]::new($script:pwsh)
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
        foreach ($name in $Variables.Keys) { $start.Environment[$name] = $Variables[$name] }
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', "Import-Module '$script:modulePath'; $Script") { $start.ArgumentList.Add($argument) }
        $process = [Diagnostics.Process]::Start($start)
        try {
            $process.StandardInput.Close()
            $errors = $process.StandardError.ReadToEndAsync()
            $output = $process.StandardOutput.ReadToEnd()
            $process.WaitForExit()
            [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output; Errors = $errors.Result }
        } finally { $process.Dispose() }
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $script:savedHome
    $env:CLAUDECODE = $script:savedClaude
    $env:PATH = $script:savedPath
}

Describe 'Which secret a name stands for' {
    BeforeEach {
        Use-NewStore
        Save @{ Name = 'KEY'; Value = 'made-up-global' }
        Save @{ Name = 'KEY::owner/repo'; Value = 'made-up-project' }
        Push-Location
    }
    AfterEach { Pop-Location }

    It 'reads the global secret outside a repo' {
        Set-Location -LiteralPath (New-Folder)
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-global'
    }

    It 'reads the project''s secret inside its repo, also from a subfolder' {
        $repo = New-Repo 'https://example.invalid/Owner/Repo.git'
        Set-Location -LiteralPath $repo
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-project'
        Set-Location -LiteralPath (New-Item -ItemType Directory -Path (Join-Path $repo 'a/b')).FullName
        Get-StrongboxSecret 'key' | Should -BeExactly 'made-up-project'
    }

    It 'reads the global secret inside another repo' {
        Set-Location -LiteralPath (New-Repo 'https://example.invalid/owner/other.git')
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-global'
    }

    It 'takes the folder name as the project of a repo without an origin' {
        $repo = New-Repo
        Save @{ Name = "KEY::$(Split-Path -Leaf $repo)"; Value = 'made-up-local' }
        Set-Location -LiteralPath $repo
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-local'
    }

    It 'takes the main checkout''s folder name in a linked worktree without an origin' {
        # The accent shows that git's answer is read as UTF-8.
        $repo = Join-Path (New-Folder) "caf$([char]0xE9) [main]"
        git init --quiet $repo
        Save @{ Name = "KEY::$(Split-Path -Leaf $repo)"; Value = 'made-up-local' }
        $tree = New-Worktree $repo
        foreach ($folder in $repo, $tree) {
            Set-Location -LiteralPath $folder
            Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-local'
        }
        git -C $repo remote add origin 'https://example.invalid/owner/repo.git'
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-project'
    }

    It 'takes the folder name when the main checkout keeps its git data elsewhere' {
        $repo = Join-Path (New-Folder) 'apart'
        git init --quiet --separate-git-dir (Join-Path (New-Folder) 'data') $repo
        Save @{ Name = 'KEY::apart'; Value = 'made-up-local' }
        Set-Location -LiteralPath $repo
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-local'
    }

    It 'takes the folder name when the git data kept elsewhere is in a folder called .git' {
        $repo = Join-Path (New-Folder) 'apart'
        git init --quiet --separate-git-dir (Join-Path (New-Folder) '.git') $repo
        Save @{ Name = 'KEY::apart'; Value = 'made-up-local' }
        Set-Location -LiteralPath $repo
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-local'
    }

    It 'finds the repo that a junction leads into, from <Case>' -ForEach @(
        @{ Case = 'outside any repo'; Around = { New-Folder } }
        @{ Case = 'inside another repo'; Around = { New-Repo 'https://example.invalid/owner/other.git' } }
    ) {
        $deep = (New-Item -ItemType Directory -Path (Join-Path (New-Repo 'https://example.invalid/owner/repo.git') 'deep' 'er')).FullName
        $link = Join-Path (. $Around) 'link'
        $null = New-Item -ItemType Junction -Path $link -Target (Split-Path $deep)
        try {
            foreach ($folder in $link, (Join-Path $link 'er')) {
                Set-Location -LiteralPath $folder
                Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-project'
            }
        } finally {
            Set-Location -LiteralPath $TestDrive
            # Removes the junction alone, never what it leads to.
            [IO.Directory]::Delete($link)
        }
    }

    It 'finds the repo behind a drive letter made with subst, at <Case>' -ForEach @(
        @{ Case = 'its root, without an origin'; Origin = $null; Below = '' }
        @{ Case = 'one of its folders'; Origin = 'https://example.invalid/owner/repo.git'; Below = 'deep' }
    ) {
        $repo = New-Repo $Origin
        $folder = Join-Path $repo $Below
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $folder 'er')
        if (-not $Origin) { Save @{ Name = "KEY::$(Split-Path -Leaf $repo)"; Value = 'made-up-project' } }
        $used = [IO.DriveInfo]::GetDrives().Name
        $drive = 'Z', 'Y', 'X', 'W', 'V', 'U', 'T' | Where-Object { "${_}:\" -notin $used } | Select-Object -First 1
        subst "${drive}:" $folder
        try {
            foreach ($place in "${drive}:\", "${drive}:\er") {
                Set-Location -LiteralPath $place
                Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-project'
            }
        } finally {
            Set-Location -LiteralPath $TestDrive
            subst "${drive}:" /D
        }
    }

    It 'asks this folder''s own repo when the environment has <Case>' -ForEach @(
        @{ Case = 'GIT_DIR'; Set = { @{ GIT_DIR = "$other/.git" } } }
        @{ Case = 'GIT_COMMON_DIR'; Set = { @{ GIT_COMMON_DIR = "$other/.git" } } }
        @{ Case = 'GIT_CONFIG_COUNT'; Set = { @{ GIT_CONFIG_COUNT = '1'; GIT_CONFIG_KEY_0 = 'url.https://example.invalid/owner/other.insteadOf'; GIT_CONFIG_VALUE_0 = 'https://example.invalid/owner/repo' } } }
        @{ Case = 'GIT_CONFIG_PARAMETERS'; Set = { @{ GIT_CONFIG_PARAMETERS = "'url.https://example.invalid/owner/other.insteadof'='https://example.invalid/owner/repo'" } } }
        @{ Case = 'GIT_CONFIG_GLOBAL'; Set = {
                $file = Join-Path (New-Folder) 'config'
                [IO.File]::WriteAllText($file, "[url `"https://example.invalid/owner/other`"]`n  insteadOf = https://example.invalid/owner/repo`n")
                @{ GIT_CONFIG_GLOBAL = $file }
            }
        }
    ) {
        $other = New-Repo 'https://example.invalid/owner/other.git'
        $repo = New-Repo 'https://example.invalid/owner/repo.git'
        $plain = New-Repo
        Save @{ Name = "KEY::$(Split-Path -Leaf $plain)"; Value = 'made-up-local' }
        $variables = . $Set
        $saved = @{}
        foreach ($name in $variables.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
        try {
            foreach ($name in $variables.Keys) { [Environment]::SetEnvironmentVariable($name, $variables[$name]) }
            Set-Location -LiteralPath $repo
            Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-project'
            Set-Location -LiteralPath $plain
            Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-local'
            foreach ($name in $variables.Keys) { [Environment]::GetEnvironmentVariable($name) | Should -BeExactly $variables[$name] }
        } finally {
            # Set-Item removes a variable whose value is null. The .NET call would leave an empty one.
            foreach ($name in $saved.Keys) { Set-Item -LiteralPath "Env:$name" -Value $saved[$name] }
        }
    }

    It 'follows the folder when it becomes a repo and when its origin changes' {
        $folder = New-Folder
        Set-Location -LiteralPath $folder
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-global'
        git init --quiet $folder
        git -C $folder remote add origin 'https://example.invalid/owner/repo.git'
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-project'
        git -C $folder remote set-url origin 'https://example.invalid/owner/other.git'
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-global'
    }

    It 'reads in a folder whose path is over 260 characters, <Case>' -ForEach @(
        @{ Case = 'in a repo'; Around = { New-Repo 'https://example.invalid/owner/repo.git' }; Expected = 'made-up-project' }
        @{ Case = 'outside any repo'; Around = { New-Folder }; Expected = 'made-up-global' }
    ) {
        $folder = Join-Path (. $Around) ('a' * 100) ('b' * 100) ('c' * 100)
        $null = [IO.Directory]::CreateDirectory($folder)
        Set-Location -LiteralPath $folder
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly $Expected
    }

    It 'reads in a hidden folder' {
        $folder = New-Folder
        [IO.File]::SetAttributes($folder, 'Directory, Hidden')
        Set-Location -LiteralPath $folder
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-global'
    }

    It 'reads an explicit project name from <Case>'-ForEach @(
        @{ Case = 'outside a repo'; Go = { New-Folder } }
        @{ Case = 'another repo'; Go = { New-Repo 'https://example.invalid/owner/other.git' } }
        @{ Case = 'its own repo'; Go = { New-Repo 'https://example.invalid/owner/repo.git' } }
        @{ Case = 'a repo git refuses'; Go = { New-BrokenRepo } }
        @{ Case = 'a place that is no folder'; Go = { 'HKCU:\' } }
    ) {
        Set-Location -LiteralPath (& $Go)
        Get-StrongboxSecret -Name 'KEY::owner/repo' | Should -BeExactly 'made-up-project'
        Test-StrongboxSecret -Name 'KEY::owner/repo' | Should -BeTrue
    }

    It 'does not fall back to the global secret for an explicit project name' {
        Assert-Missing (Get-ThrownError { Get-StrongboxSecret -Name 'KEY::owner/other' }) 'KEY::owner/other'
        Test-StrongboxSecret -Name 'KEY::owner/other' | Should -BeFalse
    }

    It 'reads the global secret from a place that is no folder' {
        Set-Location -LiteralPath 'HKCU:\'
        Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-global'
    }

    It 'reads a global secret whose name is too long to have a project' {
        $name = 'k' * 195
        Save @{ Name = $name; Value = 'made-up-long' }
        Set-Location -LiteralPath (New-Repo 'https://example.invalid/owner/repo.git')
        Get-StrongboxSecret -Name $name | Should -BeExactly 'made-up-long'
    }

    It 'reads in a repo without an origin when the caller lets native commands throw' {
        $repo = New-Repo
        Set-Location -LiteralPath $repo
        $saved = $global:PSNativeCommandUseErrorActionPreference
        $global:PSNativeCommandUseErrorActionPreference = $true
        try { Get-StrongboxSecret -Name 'KEY' | Should -BeExactly 'made-up-global' }
        finally { $global:PSNativeCommandUseErrorActionPreference = $saved }
    }

    It 'logs a project secret read by its short name under its stored name' {
        Set-Location -LiteralPath (New-Repo 'https://example.invalid/owner/repo.git')
        $null = Get-StrongboxSecret -Name 'key'
        $lines = @(Get-LogLine)
        $lines | Should -HaveCount 1
        $lines[0].name | Should -BeExactly 'KEY::owner/repo'
        $lines[0].use | Should -BeExactly 'code'
        $lines[0].process | Should -Match "\($PID\)$"
        [IO.File]::ReadAllText($script:log) | Should -Not -Match 'made-up'
    }
}

Describe 'A missing secret' {
    BeforeEach { Use-NewStore; Set-Terminal $true; Push-Location (New-Folder) }
    AfterEach { Pop-Location }

    It 'is reported with the id and the words callers look for' {
        Assert-Missing (Get-ThrownError { Get-StrongboxSecret -Name 'tools.Example' -ErrorAction Stop }) 'tools.Example'
    }

    It 'is reported the same way inside a repo' {
        Set-Location -LiteralPath (New-Repo 'https://example.invalid/owner/repo.git')
        Assert-Missing (Get-ThrownError { Get-StrongboxSecret -Name 'tools.Example' }) 'tools.Example'
    }

    It 'includes one that holds an empty value' {
        Save @{ Name = 'tools.Example'; Value = 'made-up' }
        Set-EmptyValue 'tools.Example'
        Assert-Missing (Get-ThrownError { Get-StrongboxSecret -Name 'tools.Example' }) 'tools.Example'
        Assert-Missing (Get-ThrownError { Show-StrongboxSecret -Name 'tools.Example' -To print }) 'tools.Example'
        Get-StrongboxSecret -Name 'tools.Example' -Optional | Should -Be $null
    }

    It 'does not include a value of one invisible character: <Code>' -ForEach @(@{ Code = 0 }, @{ Code = 0xFEFF }) {
        Save @{ Name = 'x'; Value = 'made-up' }
        $bytes = [Text.Encoding]::UTF8.GetBytes([string][char]$Code)
        Set-SealedValue 'x' ([Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($bytes, $null, 'CurrentUser')))
        [string]::Equals((Get-StrongboxSecret -Name 'x'), [string][char]$Code, 'Ordinal') | Should -BeTrue
    }

    It 'is null with -Optional' {
        Get-StrongboxSecret -Name 'tools.Example' -Optional | Should -Be $null
    }

    It 'gives Kurrent''s own script its exit code for a missing secret, and another for an unusable store' {
        $script = '$WarningPreference = ''SilentlyContinue''; [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); ' +
            'try { $value = Get-StrongboxSecret -Name $env:KURRENT_SECRET_NAME -ErrorAction Stop } ' +
            "catch { if (`$_.FullyQualifiedErrorId -match '$script:kurrentMissing') { exit 44 }; exit 1 }; [Console]::Out.WriteLine(`$value)"
        $name = @{ KURRENT_SECRET_NAME = 'tools.Example' }
        (Invoke-Child $script $name).ExitCode | Should -Be 44
        Save @{ Name = 'tools.Example'; Value = 'made-up' }
        $good = Invoke-Child $script $name
        $good.ExitCode | Should -Be 0
        $good.Output | Should -BeExactly "made-up$([Environment]::NewLine)"
        [IO.Directory]::Delete($script:store, $true)
        (Invoke-Child $script $name).ExitCode | Should -Be 1
    }
}

Describe 'A failure that is not a missing secret' {
    BeforeEach {
        Use-NewStore
        Set-Terminal $true
        $script:held = $null
        Save @{ Name = 'KEY'; Value = 'made-up' }
        Push-Location (New-Repo 'https://example.invalid/owner/repo.git')
    }
    AfterEach {
        if ($script:held) { $script:held.Dispose() }
        $env:PATH = $script:savedPath
        Pop-Location
    }

    It 'has its own id and wording when <Case>' -ForEach ($script:unusable + $script:unopened) {
        . $Break
        Assert-Unusable (Get-ThrownError { Get-StrongboxSecret -Name 'KEY' }) $Id
        Assert-Unusable (Get-ThrownError { Get-StrongboxSecret -Name 'KEY' -Optional }) $Id
        Assert-Unusable (Get-ThrownError { Show-StrongboxSecret -Name 'KEY' -To print }) $Id
    }

    It 'makes Test-StrongboxSecret throw when <Case>' -ForEach $script:unusable {
        . $Break
        Assert-Unusable (Get-ThrownError { Test-StrongboxSecret -Name 'KEY' }) $Id
    }

    It 'has its own id and wording for <Case>, and asks for nothing' -ForEach @(
        @{ Case = 'no name'; Arguments = @{} }
        @{ Case = 'an empty name'; Arguments = @{ Name = '' } }
        @{ Case = 'a null name'; Arguments = @{ Name = $null } }
        @{ Case = 'an empty project'; Arguments = @{ Name = 'KEY::' } }
        @{ Case = 'a name that is too long'; Arguments = @{ Name = 'k' * 201 } }
    ) {
        Assert-Unusable (Get-ThrownError { Get-StrongboxSecret @Arguments }) 'StrongboxNameRefused'
        Assert-Unusable (Get-ThrownError { Get-StrongboxSecret @Arguments -Optional }) 'StrongboxNameRefused'
        Assert-Unusable (Get-ThrownError { Test-StrongboxSecret @Arguments }) 'StrongboxNameRefused'
        Assert-Unusable (Get-ThrownError { Show-StrongboxSecret @Arguments -To print }) 'StrongboxNameRefused'
    }

    It 'stops a caller that silences errors: <Call>, <Case>' -ForEach @(
        @{ Case = 'missing'; Call = 'Get-StrongboxSecret -Name none'; Message = '*not found*' }
        @{ Case = 'missing, silenced on the call'; Call = 'Get-StrongboxSecret -Name none -ErrorAction SilentlyContinue'; Message = '*not found*' }
        @{ Case = 'missing'; Call = 'Show-StrongboxSecret -Name none -To print -Real'; Message = '*not found*' }
        @{ Case = 'no name'; Call = 'Get-StrongboxSecret -Name $null'; Message = '*is refused*' }
        @{ Case = 'no name'; Call = 'Test-StrongboxSecret -Name $null'; Message = '*is refused*' }
        @{ Case = 'damaged'; Call = 'Get-StrongboxSecret -Name BAD -Optional'; Message = '*is damaged*' }
        @{ Case = 'damaged'; Call = 'Test-StrongboxSecret -Name BAD -ErrorAction SilentlyContinue'; Message = '*is damaged*' }
        @{ Case = 'no store'; Call = '$env:STRONGBOX_HOME += "-gone"; Get-StrongboxSecret -Name KEY -Optional'; Message = '*does not exist*' }
        @{ Case = 'no store'; Call = '$env:STRONGBOX_HOME += "-gone"; Test-StrongboxSecret -Name KEY'; Message = '*does not exist*' }
        @{ Case = 'a repo git refuses'; Call = 'Set-Location -LiteralPath $broken; Get-StrongboxSecret -Name KEY -Optional'; Message = '*git*' }
        @{ Case = 'a repo git refuses'; Call = 'Set-Location -LiteralPath $broken; Test-StrongboxSecret -Name KEY'; Message = '*git*' }
        @{ Case = 'no terminal'; Call = '& (Get-Module Strongbox) { function script:Test-StrongboxInteractive { $false } }; Show-StrongboxSecret -Name KEY -To print'; Message = '*strongbox run*' }
        @{ Case = 'another destination'; Call = 'Show-StrongboxSecret -Name KEY -To mask'; Message = '*print or clipboard*' }
        @{ Case = 'missing'; Call = 'Import-StrongboxSecretEnv -Map @{ SB_READ_TEST = "none" }'; Message = '*not found*' }
        @{ Case = 'missing'; Call = 'Get-StrongboxSecretHeaders -Name none -Header X'; Message = '*not found*' }
    ) {
        # A runspace of its own: a try anywhere up the stack, such as Pester's, makes every throw stop the function.
        [IO.File]::WriteAllText((Get-RecordFile 'BAD'), '{')
        $broken = New-BrokenRepo
        $savedStore = $env:STRONGBOX_HOME
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript("Set-Location -LiteralPath '$TestDrive'; Import-Module '$script:modulePath'; `$broken = '$broken'; `$ErrorActionPreference = 'SilentlyContinue'; $Call")
            { $shell.Invoke() } | Should -Throw $Message
        } finally {
            $shell.Dispose()
            $env:STRONGBOX_HOME = $savedStore
        }
    }
}

Describe 'Test-StrongboxSecret' {
    BeforeEach { Use-NewStore; Push-Location (New-Folder) }
    AfterEach { Pop-Location }

    It 'says whether the store holds the secret' {
        Test-StrongboxSecret -Name 'x' | Should -BeExactly $false
        Save @{ Name = 'x'; Value = 'made-up' }
        Test-StrongboxSecret -Name 'X' | Should -BeExactly $true
    }

    It 'sees the project''s own secret only from its repo' {
        Save @{ Name = 'x::owner/repo'; Value = 'made-up' }
        Test-StrongboxSecret -Name 'x' | Should -BeFalse
        Set-Location -LiteralPath (New-Repo 'https://example.invalid/owner/repo.git')
        Test-StrongboxSecret -Name 'x' | Should -BeTrue
    }

    It 'reads no value and logs nothing' {
        Save @{ Name = 'x'; Value = 'made-up' }
        Mock -ModuleName Strongbox Read-StrongboxValue { }
        Test-StrongboxSecret -Name 'x' | Should -BeTrue
        Should -Invoke -ModuleName Strongbox Read-StrongboxValue -Times 0 -Exactly
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }
}

Describe 'Show-StrongboxSecret' {
    BeforeEach {
        Use-NewStore
        Save @{ Name = 'x'; Value = 'made-up' }
        Mock -ModuleName Strongbox Copy-StrongboxValue { }
        Push-Location (New-Folder)
    }
    AfterEach { Pop-Location }

    It 'returns the value and logs use print' {
        Set-Terminal $true
        Show-StrongboxSecret -Name 'x' -To print | Should -BeExactly 'made-up'
        (Get-LogLine).use | Should -BeExactly 'print'
        Should -Invoke -ModuleName Strongbox Copy-StrongboxValue -Times 0 -Exactly
    }

    It 'copies the value, returns nothing and logs use clipboard' {
        Set-Terminal $true
        Show-StrongboxSecret -Name 'x' -To clipboard | Should -BeNullOrEmpty
        (Get-LogLine).use | Should -BeExactly 'clipboard'
        Should -Invoke -ModuleName Strongbox Copy-StrongboxValue -Times 1 -Exactly -ParameterFilter { $Value -ceq 'made-up' }
    }

    It 'is refused without a terminal for <To>, and works with -Real' -ForEach @(@{ To = 'print' }, @{ To = 'clipboard' }) {
        Set-Terminal $false
        $thrown = Get-ThrownError { Show-StrongboxSecret -Name 'x' -To $To }
        Assert-Unusable $thrown 'StrongboxShowRefused'
        $thrown.Exception.Message | Should -Match 'strongbox run'
        Should -Invoke -ModuleName Strongbox Copy-StrongboxValue -Times 0 -Exactly
        Test-Path -LiteralPath $script:log | Should -BeFalse
        $null = Show-StrongboxSecret -Name 'x' -To $To -Real
        (Get-LogLine).use | Should -BeExactly $To
    }

    It 'refuses <Case> as a destination and reads nothing' -ForEach @(
        @{ Case = 'none'; Arguments = @{} }
        @{ Case = 'the unlogged use mask'; Arguments = @{ To = 'mask' } }
        @{ Case = 'the use code'; Arguments = @{ To = 'code' } }
    ) {
        Set-Terminal $true
        Assert-Unusable (Get-ThrownError { Show-StrongboxSecret -Name 'x' @Arguments }) 'StrongboxUseRefused'
        Test-Path -LiteralPath $script:log | Should -BeFalse
    }
}

Describe 'What reaches stdout' {
    BeforeEach { Use-NewStore; Save @{ Name = 'x'; Value = 'made-up' }; Push-Location (New-Repo) }
    AfterEach { Pop-Location }

    It 'is the value alone for <Call>' -ForEach @(
        @{ Call = 'Get-StrongboxSecret -Name x' }
        @{ Call = 'Show-StrongboxSecret -Name x -To print -Real' }
    ) {
        $result = Invoke-Child $Call
        $result.Output | Should -BeExactly "made-up$([Environment]::NewLine)"
        $result.Errors | Should -BeExactly ''
        $result.ExitCode | Should -Be 0
    }

    It 'is the value alone when the read cannot be logged' {
        $held = [IO.File]::Open($script:log, 'OpenOrCreate', 'ReadWrite', 'None')
        try { $result = Invoke-Child 'Get-StrongboxSecret -Name x' } finally { $held.Dispose() }
        $result.Output | Should -BeExactly "made-up$([Environment]::NewLine)"
        $result.Errors | Should -Match 'reads\.log'
    }

    It 'is nothing for <Call>' -ForEach @(
        @{ Call = 'Get-StrongboxSecret -Name none' }
        @{ Call = 'Get-StrongboxSecret -Name none -Optional' }
        @{ Call = 'Show-StrongboxSecret -Name x -To print' }
    ) {
        (Invoke-Child $Call).Output | Should -BeExactly ''
    }
}

Describe 'The callers of the getter in this module' {
    BeforeEach { Use-NewStore; Save @{ Name = 'x'; Value = 'made-up' }; Push-Location (New-Folder) }
    AfterEach { Pop-Location; $env:SB_READ_TEST = $null }

    It 'sets one variable of this process per map entry' {
        Import-StrongboxSecretEnv -Map @{ SB_READ_TEST = 'x' }
        [Environment]::GetEnvironmentVariable('SB_READ_TEST', 'Process') | Should -BeExactly 'made-up'
    }

    It 'returns the prefixed value as a JSON header' {
        (Get-StrongboxSecretHeaders -Name 'x' -Header 'Authorization' -Prefix 'Bearer ' | ConvertFrom-Json).Authorization | Should -BeExactly 'Bearer made-up'
    }
}

Describe 'The clipboard' {
    BeforeAll {
        # Runs in a process of its own, where this class takes the place of the Windows calls and no real clipboard is touched.
        $script:fakeWindows = @'
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class StrongboxWin32Clipboard {
    public static int Refusals, Opened, Closed, Emptied, Live; public static string Fail = "";
    public static Dictionary<uint, byte[]> Data = new Dictionary<uint, byte[]>();
    public static List<string> Formats = new List<string>();
    static Dictionary<IntPtr, int> sizes = new Dictionary<IntPtr, int>();
    public static bool OpenClipboard(IntPtr h) { if (Refusals > 0) { Refusals--; return false; } Opened++; return true; }
    public static bool CloseClipboard() { Closed++; return true; }
    public static bool EmptyClipboard() { Emptied++; Data.Clear(); return true; }
    public static uint RegisterClipboardFormat(string n) { Formats.Add(n); return (uint)(50000 + Formats.Count); }
    public static IntPtr GlobalAlloc(uint f, UIntPtr n) { if (Fail == "alloc" || (Fail == "marks" && (int)n == 4)) return IntPtr.Zero; var p = Marshal.AllocHGlobal((int)n); sizes[p] = (int)n; Live++; return p; }
    public static IntPtr GlobalLock(IntPtr p) { return Fail == "lock" ? IntPtr.Zero : p; }
    public static bool GlobalUnlock(IntPtr p) { return true; }
    public static IntPtr GlobalFree(IntPtr p) { Live--; Marshal.FreeHGlobal(p); return IntPtr.Zero; }
    public static IntPtr SetClipboardData(uint f, IntPtr p) {
        if (Fail == "set" || (Fail == "flags" && f != 13)) return IntPtr.Zero;
        var b = new byte[sizes[p]]; Marshal.Copy(p, b, 0, b.Length); Data[f] = b; Live--; return p;
    }
}
"@
'@
        function Invoke-Clipboard([string] $Setup, [string] $Options = '') {
            $run = Invoke-Child ($script:fakeWindows + @"

$Setup
`$problem = `$null
try { & (Get-Module Strongbox) { Set-StrongboxClipboard -Value 'made-up' $Options } } catch { `$problem = `$_ }
`$seen = `$global:Error | ForEach-Object { `$_ | Format-List * -Force | Out-String -Width 4000; `$_.InvocationInfo.BoundParameters.Values }
`$c = [StrongboxWin32Clipboard]
[Console]::Out.Write((@{
    id = "`$(`$problem.FullyQualifiedErrorId)"; message = "`$(`$problem.Exception.Message)"; seen = "`$seen"; formats = `$c::Formats; live = `$c::Live
    opened = `$c::Opened; closed = `$c::Closed; text = `$c::Data.ContainsKey(13) ? [Text.Encoding]::Unicode.GetString(`$c::Data[13]) : `$null
    flags = @(`$c::Data.Keys | Where-Object { `$_ -ne 13 } | Sort-Object | ForEach-Object { `$c::Data[`$_] -join ',' })
} | ConvertTo-Json))
"@)
            $run.Output | Should -Match '^\{'
            $result = $run.Output | ConvertFrom-Json
            $result | Add-Member errors $run.Errors
            $result
        }
    }

    It 'takes the text, and marks it to stay out of the history and the cloud' {
        $result = Invoke-Clipboard ''
        $result.id | Should -BeExactly ''
        $result.text | Should -BeExactly "made-up`0"
        $result.formats | Should -Be @('CanIncludeInClipboardHistory', 'CanUploadToCloudClipboard')
        $result.flags | Should -Be @('0,0,0,0', '0,0,0,0')
        $result.closed | Should -Be 1
        $result.live | Should -Be 0
    }

    It 'tries again while another program holds the clipboard' {
        (Invoke-Clipboard '[StrongboxWin32Clipboard]::Refusals = 4').text | Should -BeExactly "made-up`0"
    }

    It 'fails without the value in the error when <Case>' -ForEach @(
        @{ Case = 'the clipboard stays held'; Setup = '[StrongboxWin32Clipboard]::Refusals = 99'; Closed = 0 }
        @{ Case = 'no memory is given'; Setup = '[StrongboxWin32Clipboard]::Fail = "alloc"'; Closed = 1 }
        @{ Case = 'the memory cannot be locked'; Setup = '[StrongboxWin32Clipboard]::Fail = "lock"'; Closed = 1 }
        @{ Case = 'Windows refuses the text'; Setup = '[StrongboxWin32Clipboard]::Fail = "set"'; Closed = 1 }
    ) {
        $result = Invoke-Clipboard $Setup
        $result.id | Should -Match '^StrongboxClipboardFailed(,|$)'
        $result.message | Should -Not -Match $script:harnessMissing
        $result.seen | Should -Match 'StrongboxClipboardFailed'
        # 109 0 97 0 100 0 is 'mad' in UTF-16.
        $result.seen | Should -Not -Match 'made-up|109\s+0\s+97\s+0\s+100'
        $result.closed | Should -Be $Closed
        $result.live | Should -Be 0
    }

    It 'keeps the text and says so on stderr when <Case>' -ForEach @(
        @{ Case = 'a mark is refused'; Fail = 'flags' }
        @{ Case = 'there is no memory for a mark'; Fail = 'marks' }
    ) {
        $result = Invoke-Clipboard "[StrongboxWin32Clipboard]::Fail = '$Fail'"
        $result.id | Should -BeExactly ''
        $result.text | Should -BeExactly "made-up`0"
        $result.errors | Should -Match 'CanUploadToCloudClipboard'
        $result.live | Should -Be 0
    }

    It 'takes the text away again and fails when the marks are required and <Case>' -ForEach @(
        @{ Case = 'one is refused'; Fail = 'flags' }
        @{ Case = 'there is no memory for one'; Fail = 'marks' }
    ) {
        $result = Invoke-Clipboard "[StrongboxWin32Clipboard]::Fail = '$Fail'" '-MarksRequired'
        $result.id | Should -Match '^StrongboxClipboardFailed(,|$)'
        $result.message | Should -Match 'Nothing was copied'
        $result.text | Should -BeNullOrEmpty
        $result.seen | Should -Not -Match 'made-up|109\s+0\s+97\s+0\s+100'
        $result.closed | Should -Be 1
        $result.live | Should -Be 0
    }

    It 'copies as usual when the marks are required and accepted' {
        $result = Invoke-Clipboard '' '-MarksRequired'
        $result.id | Should -BeExactly ''
        $result.text | Should -BeExactly "made-up`0"
        $result.flags | Should -Be @('0,0,0,0', '0,0,0,0')
    }

    It 'has Windows calls that compile' {
        $run = Invoke-Child '& (Get-Module Strongbox) { Install-StrongboxWin32ClipboardType }; [StrongboxWin32Clipboard].GetMethods().Name -join " "'
        $run.Errors | Should -BeExactly ''
        foreach ($name in 'OpenClipboard', 'CloseClipboard', 'EmptyClipboard', 'SetClipboardData', 'RegisterClipboardFormat', 'GlobalAlloc', 'GlobalLock', 'GlobalUnlock', 'GlobalFree') {
            $run.Output | Should -Match "\b$name\b"
        }
    }

    It 'is cleared and read through the PowerShell cmdlets' {
        Mock -ModuleName Strongbox Set-Clipboard { }
        Mock -ModuleName Strongbox Get-Clipboard { 'made-up' }
        Mock -ModuleName Strongbox Set-StrongboxClipboardWindows { }
        InModuleScope Strongbox { Set-StrongboxClipboard -Value '' }
        Should -Invoke -ModuleName Strongbox Set-Clipboard -Times 1 -Exactly -ParameterFilter { "$Value" -ceq '' }
        Should -Invoke -ModuleName Strongbox Set-StrongboxClipboardWindows -Times 0 -Exactly
        InModuleScope Strongbox { Get-StrongboxClipboard } | Should -BeExactly 'made-up'
        Should -Invoke -ModuleName Strongbox Get-Clipboard -Times 1 -Exactly -ParameterFilter { $Raw }
    }

    It 'is not taken for empty while another program holds it' {
        $run = Invoke-Child ($script:fakeWindows + @'

& (Get-Module Strongbox) { function script:Get-Clipboard { '' } }
$read = { & (Get-Module Strongbox) { Get-StrongboxClipboard } }
[StrongboxWin32Clipboard]::Refusals = 1
try { $null = & $read; $held = 'no error' } catch { $held = "$_" }
$null = & $read
[Console]::Out.Write("$held opened=$([StrongboxWin32Clipboard]::Opened) closed=$([StrongboxWin32Clipboard]::Closed)")
'@)
        $run.Output | Should -Match 'holding the clipboard.* opened=1 closed=1$'
    }

    Context 'after a copy' {
        BeforeAll {
            # A file takes the place of the clipboard, in the clearing as well: it gets the functions as they are in the module.
            $script:fakeFile = @'
& (Get-Module Strongbox) {
    function script:Set-StrongboxClipboard { param([string] $Value) [IO.File]::WriteAllText($env:FAKE_CLIPBOARD, $Value) }
    function script:Get-StrongboxClipboard { [IO.File]::ReadAllText($env:FAKE_CLIPBOARD) }
    $script:StrongboxClipboardSeconds = 1
}
function Wait-Clearing {
    $clearing = & (Get-Module Strongbox) { $script:StrongboxClipboardClearing }
    for ($i = 0; $i -lt 300 -and $clearing.InvocationStateInfo.State -eq 'Running'; $i++) { Start-Sleep -Milliseconds 100 }
    $kept = $clearing.Commands.Commands[0].Parameters[0].Value.Value
    [Console]::Error.WriteLine("state=$($clearing.InvocationStateInfo.State) kept=[$kept] jobs=$(@(Get-Job).Count)")
}

'@
            function Invoke-Copy([string] $Script, [string] $Then) {
                Use-NewStore
                Save @{ Name = 'x'; Value = 'made-up' }
                $script:clipboardFile = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).txt"
                [IO.File]::WriteAllText($script:clipboardFile, 'before')
                Invoke-Child ($script:fakeFile + $Script) @{ FAKE_CLIPBOARD = $script:clipboardFile; FAKE_THEN = $Then }
            }
        }

        It 'is cleared after a delay, and nothing keeps the value, when it <Case>' -ForEach @(
            @{ Case = 'still holds the value'; Then = ''; Expected = '' }
            @{ Case = 'holds the value in other letter case'; Then = 'MADE-UP'; Expected = 'MADE-UP' }
            @{ Case = 'holds something else'; Then = 'other'; Expected = 'other' }
        ) {
            $run = Invoke-Copy -Then $Then -Script @'
Show-StrongboxSecret -Name x -To clipboard -Real
[Console]::Error.WriteLine("copied=$([IO.File]::ReadAllText($env:FAKE_CLIPBOARD))")
if ($env:FAKE_THEN) { [IO.File]::WriteAllText($env:FAKE_CLIPBOARD, $env:FAKE_THEN) }
Wait-Clearing
'@
            $run.Errors | Should -Match 'clears in 1 s'
            $run.Errors | Should -Match 'copied=made-up\r?\n'
            $run.Errors | Should -Match 'state=Completed kept=\[\] jobs=0'
            $run.Output | Should -BeExactly ''
            [IO.File]::ReadAllText($script:clipboardFile) | Should -BeExactly $Expected
        }

        It 'is cleared on time while the session''s own thread jobs take every place' {
            $run = Invoke-Copy @'
$jobs = 1..5 | ForEach-Object { Start-ThreadJob { Start-Sleep -Seconds 60 } }
Show-StrongboxSecret -Name x -To clipboard -Real
$watch = [Diagnostics.Stopwatch]::StartNew()
while ([IO.File]::ReadAllText($env:FAKE_CLIPBOARD) -and $watch.Elapsed.TotalSeconds -lt 20) { Start-Sleep -Milliseconds 100 }
[Console]::Error.WriteLine("cleared=$($watch.Elapsed.TotalSeconds -lt 20) running=$(@($jobs | Where-Object State -eq Running).Count)")
'@
            $run.Errors | Should -Match 'cleared=True running=5'
        }

        It 'counts the delay from the last copy' {
            $run = Invoke-Copy @'
& (Get-Module Strongbox) { $script:StrongboxClipboardSeconds = 5 }
Show-StrongboxSecret -Name x -To clipboard -Real
Start-Sleep -Seconds 3
Show-StrongboxSecret -Name x -To clipboard -Real
Start-Sleep -Seconds 3
[Console]::Error.WriteLine("then=$([IO.File]::ReadAllText($env:FAKE_CLIPBOARD)).")
Wait-Clearing
'@
            $run.Errors | Should -Match 'then=made-up\.'
            $run.Errors | Should -Match 'state=Completed kept=\[\]'
            [IO.File]::ReadAllText($script:clipboardFile) | Should -BeExactly ''
        }

        It 'is cleared once another program lets go of it' {
            $run = Invoke-Copy @'
$env:FAKE_REFUSALS = '3'
& (Get-Module Strongbox) {
    function script:Get-StrongboxClipboard {
        if ([int]$env:FAKE_REFUSALS -gt 0) { $env:FAKE_REFUSALS = [int]$env:FAKE_REFUSALS - 1; throw 'held' }
        [IO.File]::ReadAllText($env:FAKE_CLIPBOARD)
    }
}
Show-StrongboxSecret -Name x -To clipboard -Real
Wait-Clearing
'@
            $run.Errors | Should -Match 'state=Completed kept=\[\]'
            $run.Errors | Should -Not -Match 'could not be cleared'
            [IO.File]::ReadAllText($script:clipboardFile) | Should -BeExactly ''
        }

        It 'says so on stderr when it cannot be cleared, and nothing keeps the value' {
            $run = Invoke-Copy @'
& (Get-Module Strongbox) { function script:Get-StrongboxClipboard { throw 'held' } }
Show-StrongboxSecret -Name x -To clipboard -Real
Wait-Clearing
'@
            $run.Errors | Should -Match 'could not be cleared'
            $run.Errors | Should -Match 'state=Completed kept=\[\]'
        }

        It 'gets nothing, and no notice is printed, when the clearing does not start' {
            $run = Invoke-Copy @'
& (Get-Module Strongbox) { function script:Start-StrongboxClipboardClearing { }; $script:StrongboxClipboardStartSeconds = 1 }
try { Show-StrongboxSecret -Name x -To clipboard -Real } catch { [Console]::Error.WriteLine("id=$($_.FullyQualifiedErrorId)") }
'@
            $run.Errors | Should -Match 'id=StrongboxClipboardFailed'
            $run.Errors | Should -Not -Match 'clears in'
            [IO.File]::ReadAllText($script:clipboardFile) | Should -BeExactly 'before'
        }

        It 'is cleared at once when the copy fails after the value is there' {
            $run = Invoke-Copy @'
& (Get-Module Strongbox) { function script:Set-StrongboxClipboard { param([string] $Value) [IO.File]::WriteAllText($env:FAKE_CLIPBOARD, $Value); if ($Value) { throw (New-StrongboxClipboardError 'No room.') } } }
try { Show-StrongboxSecret -Name x -To clipboard -Real } catch { [Console]::Error.WriteLine("id=$($_.FullyQualifiedErrorId)") }
Start-Sleep -Seconds 2
'@
            $run.Errors | Should -Match 'id=StrongboxClipboardFailed'
            $run.Errors | Should -Not -Match 'clears in|could not be cleared'
            [IO.File]::ReadAllText($script:clipboardFile) | Should -BeExactly ''
        }

        It 'gives no warning when a held clipboard refused the copy' {
            $run = Invoke-Copy @'
& (Get-Module Strongbox) {
    function script:Set-StrongboxClipboard { throw (New-StrongboxClipboardError 'Nothing was copied.') }
    function script:Get-StrongboxClipboard { throw 'held' }
}
try { Show-StrongboxSecret -Name x -To clipboard -Real } catch { [Console]::Error.WriteLine("id=$($_.FullyQualifiedErrorId)") }
Start-Sleep -Seconds 12
'@
            $run.Errors | Should -Match 'id=StrongboxClipboardFailed'
            $run.Errors | Should -Not -Match 'could not be cleared'
        }

        It 'prints no notice when the copy fails' {
            $run = Invoke-Copy @'
& (Get-Module Strongbox) { function script:Set-StrongboxClipboard { throw (New-StrongboxClipboardError 'Nothing was copied.') } }
try { Show-StrongboxSecret -Name x -To clipboard -Real } catch { [Console]::Error.WriteLine("id=$($_.FullyQualifiedErrorId)") }
Start-Sleep -Seconds 2
'@
            $run.Errors | Should -Match 'id=StrongboxClipboardFailed'
            $run.Errors | Should -Not -Match 'clears in|could not be cleared'
        }
    }
}
