#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $moduleFile = Join-Path $repoRoot 'Strongbox' 'Strongbox.psd1'
    $savedHome = $env:STRONGBOX_HOME
    $savedManifest = $env:STRONGBOX_MANIFEST
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'strongbox-home'
    Import-Module $moduleFile -Force

    function New-TestScript {
        # The code runs inside the module, with $Folder as the test's folder.
        param([string] $Code)
        $script = Join-Path $folder "$([guid]::NewGuid()).ps1"
        Set-Content -LiteralPath $script -Value @(
            'param($ModuleFile, $Folder, $Id)'
            '$ErrorActionPreference = "Stop"'
            'Import-Module $ModuleFile -DisableNameChecking'
            '& (Get-Module Strongbox) {'
            'param($Folder, $Id)'
            $Code
            '} $Folder $Id'
        )
        $script
    }

    function Invoke-ChildPwsh {
        param([string] $Code, [string] $Module = $moduleFile)
        $output = & (Get-Process -Id $PID).Path -NoProfile -File (New-TestScript $Code) $Module $folder 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | ForEach-Object { "$_" }) -join "`n" }
    }

    function Update-Manifest {
        param([scriptblock] $Edit)
        InModuleScope Strongbox -Parameters @{ Edit = $Edit } {
            param($Edit)
            Update-StrongboxManifest -Edit $Edit
        }
    }

    function Read-Names { @(Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json).newName -join ',' }
    function Get-LeftoverFile { (Get-ChildItem -LiteralPath $folder -Force).Name -like 'manifest.json.*' }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
    $env:STRONGBOX_MANIFEST = $savedManifest
}

Describe 'Get-StrongboxManifestPath' {
    BeforeEach {
        $folder = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $folder | Out-Null
        $env:STRONGBOX_MANIFEST = $null
        # An installed copy: the module folder alone, with a pointer file.
        $installed = Join-Path $folder 'installed' 'Strongbox'
        Copy-Item -LiteralPath (Join-Path $repoRoot 'Strongbox') -Destination $installed -Recurse
        $pointed = Join-Path $folder 'pointed' 'manifest.json'
        Set-Content -LiteralPath (Join-Path $installed 'manifest-path.txt') -Value $pointed
        $installedModule = Join-Path $installed 'Strongbox.psd1'
    }

    It 'takes STRONGBOX_MANIFEST before the pointer file and the local folder' {
        $env:STRONGBOX_MANIFEST = Join-Path $folder 'named' 'manifest.json'
        (Invoke-ChildPwsh 'Get-StrongboxManifestPath' $installedModule).Output | Should -BeExactly $env:STRONGBOX_MANIFEST
        (Invoke-ChildPwsh 'Get-StrongboxManifestPath').Output | Should -BeExactly $env:STRONGBOX_MANIFEST
    }

    It 'takes the pointer file of an installed module next' {
        (Invoke-ChildPwsh 'Get-StrongboxManifestPath' $installedModule).Output | Should -BeExactly $pointed
    }

    It 'takes the local folder next on Linux' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'the manifest is in the local folder on Linux only' }
        (Invoke-ChildPwsh 'Get-StrongboxManifestPath').Output | Should -BeExactly (Join-Path $env:STRONGBOX_HOME 'manifest.json')
    }

    It 'takes the checkout last' {
        if ($IsLinux) { Set-ItResult -Skipped -Because 'the local folder comes before the checkout on Linux' }
        (Invoke-ChildPwsh 'Get-StrongboxManifestPath').Output | Should -BeExactly (Join-Path $repoRoot 'manifest.json')
    }

    It 'throws and names STRONGBOX_MANIFEST when it is the relative path <_>' -ForEach 'manifest.json', './manifest.json', '~/manifest.json', ' ' {
        $env:STRONGBOX_MANIFEST = $_
        { InModuleScope Strongbox { Get-StrongboxManifestPath } } | Should -Throw "*STRONGBOX_MANIFEST*'$_'*"
    }

    It 'throws and names STRONGBOX_MANIFEST when it is a folder' {
        $env:STRONGBOX_MANIFEST = $folder
        { InModuleScope Strongbox { Get-StrongboxManifestPath } } | Should -Throw '*STRONGBOX_MANIFEST*folder*'
    }
}

Describe 'Update-StrongboxManifest' {
    BeforeEach {
        $folder = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $folder | Out-Null
        $manifest = Join-Path $folder 'manifest.json'
        $env:STRONGBOX_MANIFEST = $manifest
        InModuleScope Strongbox {
            $script:StrongboxManifestLockSeconds = 60
            $script:StrongboxManifestFileSeconds = 10
        }
    }

    It 'loses no entry when two processes add 50 each' {
        $script = New-TestScript @'
[System.IO.File]::WriteAllText((Join-Path $Folder "ready-$Id"), '')
while (-not (Test-Path -LiteralPath (Join-Path $Folder 'go'))) { Start-Sleep -Milliseconds 5 }
foreach ($n in 1..50) {
    Update-StrongboxManifest -Edit { param($entries) $entries; [pscustomobject]@{ newName = "$Id-$n"; status = 'keep' } }
}
'@
        $processes = foreach ($id in 'a', 'b') {
            $start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            '-NoProfile', '-File', $script, $moduleFile, $folder, $id | ForEach-Object { $start.ArgumentList.Add($_) }
            $start.RedirectStandardError = $true
            [System.Diagnostics.Process]::Start($start)
        }
        try {
            while (@(Get-ChildItem -LiteralPath $folder -Filter 'ready-*').Count -lt 2) {
                if ($processes.HasExited -contains $true) { throw "A process ended early: $($processes.Where({ $_.HasExited })[0].StandardError.ReadToEnd())" }
                Start-Sleep -Milliseconds 20
            }
            Set-Content -LiteralPath (Join-Path $folder 'go') -Value ''
            foreach ($process in $processes) {
                $errorText = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                $process.ExitCode | Should -Be 0 -Because $errorText
            }
        } finally {
            $processes | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Kill() }
        }
        $names = @(Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json).newName
        $expected = foreach ($id in 'a', 'b') { 1..50 | ForEach-Object { "$id-$_" } }
        ($names | Sort-Object) -join ',' | Should -BeExactly (($expected | Sort-Object) -join ',')
    }

    It 'keeps the entry that another program adds without the lock during a change' {
        Set-Content -LiteralPath $manifest -Value '[{"newName":"a"}]'
        $runs = @{ Count = 0 }
        Update-Manifest ({
            param($entries)
            if ($runs.Count++ -eq 0) {
                $other = "$manifest.other"
                Set-Content -LiteralPath $other -Value '[{"newName":"a"},{"newName":"other"}]'
                [System.IO.File]::Move($other, $manifest, $true)
            }
            $entries
            [pscustomobject]@{ newName = 'b' }
        }.GetNewClosure())
        Read-Names | Should -BeExactly 'a,other,b'
        $runs.Count | Should -Be 2
    }

    It 'keeps a manifest that another program makes during the first change' {
        Update-Manifest ({
            param($entries)
            if (-not (Test-Path -LiteralPath $manifest)) { Set-Content -LiteralPath $manifest -Value '[{"newName":"other"}]' }
            $entries
            [pscustomobject]@{ newName = 'b' }
        }.GetNewClosure())
        Read-Names | Should -BeExactly 'other,b'
    }

    It 'keeps an entry that comes between the last look and the first move' {
        Mock -ModuleName Strongbox Move-StrongboxManifestFile {
            if (-not (Test-Path -LiteralPath $To)) { Set-Content -LiteralPath $To -Value '[{"newName":"other"}]' }
            [System.IO.File]::Move($From, $To, $Overwrite)
        }
        Update-Manifest { param($entries) $entries; [pscustomobject]@{ newName = 'b' } }
        Read-Names | Should -BeExactly 'other,b'
    }

    It 'leaves the old file whole when the process dies <Case>' -ForEach @(
        @{ Case = 'half way through the new file'; Cut = $true }
        @{ Case = 'before the new file is moved'; Cut = $false }
    ) {
        Set-Content -LiteralPath $manifest -Value '[{"newName":"a"}]'
        $before = [System.IO.File]::ReadAllBytes($manifest)
        $run = Invoke-ChildPwsh (@'
function Move-StrongboxManifestFile {
    param($From, $To, $Overwrite)
    if ($CUT) {
        $bytes = [System.IO.File]::ReadAllBytes($From)
        [System.IO.File]::WriteAllBytes($From, $bytes[0..[int]($bytes.Count / 2)])
    }
    (Get-Process -Id $PID).Kill()
    Start-Sleep -Seconds 60
}
Update-StrongboxManifest -Edit { param($entries) $entries; [pscustomobject]@{ newName = 'b' } }
'@ -replace 'CUT', "$Cut")
        $run.ExitCode | Should -Not -Be 0
        Get-LeftoverFile | Should -Contain 'manifest.json.tmp' -Because $run.Output
        [System.IO.File]::ReadAllBytes($manifest) | Should -BeExactly $before

        Update-Manifest { param($entries) $entries; [pscustomobject]@{ newName = 'c' } }
        Read-Names | Should -BeExactly 'a,c'
        Get-LeftoverFile | Should -BeExactly 'manifest.json.lock'
    }

    It 'leaves the old file whole when the new one cannot be written' {
        Set-Content -LiteralPath $manifest -Value '[{"newName":"a"}]'
        $before = [System.IO.File]::ReadAllBytes($manifest)
        Mock -ModuleName Strongbox Write-StrongboxManifestFile { [System.IO.File]::WriteAllText($Path, '[{'); throw 'disk full' }
        { Update-Manifest { param($entries) $entries; [pscustomobject]@{ newName = 'b' } } } | Should -Throw '*disk full*'
        [System.IO.File]::ReadAllBytes($manifest) | Should -BeExactly $before
        Get-LeftoverFile | Should -BeExactly 'manifest.json.lock'
    }

    It 'throws and changes nothing when the manifest is <Case>' -ForEach @(
        @{ Case = 'cut off'; Text = '[{"newName":"a"},{"newNa' }
        @{ Case = 'empty'; Text = '' }
        @{ Case = 'a text'; Text = '"a"' }
        @{ Case = 'null'; Text = 'null' }
        @{ Case = 'an object that is no entry'; Text = '{"entries":[]}' }
        @{ Case = 'a list with a number'; Text = '[{"newName":"a"},1]' }
        @{ Case = 'a list with a null'; Text = '[null]' }
    ) {
        [System.IO.File]::WriteAllText($manifest, $Text)
        $runs = @{ Count = 0 }
        { Update-Manifest ({ $runs.Count++ }.GetNewClosure()) } | Should -Throw "*$manifest*"
        [System.IO.File]::ReadAllText($manifest) | Should -BeExactly $Text
        $runs.Count | Should -Be 0
    }

    It 'throws and changes nothing when the manifest is not UTF-8' {
        $bytes = [byte[]](@([System.Text.Encoding]::ASCII.GetBytes('[{"newName":"')) + 0xE9 + @([System.Text.Encoding]::ASCII.GetBytes('"}]')))
        [System.IO.File]::WriteAllBytes($manifest, $bytes)
        { Update-Manifest { param($entries) $entries } } | Should -Throw '*UTF-8*'
        [System.IO.File]::ReadAllBytes($manifest) | Should -BeExactly $bytes
    }

    It 'changes nothing when the block <Case>' -ForEach @(
        @{ Case = 'throws'; Block = { throw 'no' } }
        @{ Case = 'returns a text'; Block = { param($entries) $entries; 'x' } }
        @{ Case = 'returns a null'; Block = { param($entries) $entries; $null } }
    ) {
        Set-Content -LiteralPath $manifest -Value '[{"newName":"a"}]'
        $before = [System.IO.File]::ReadAllBytes($manifest)
        { Update-Manifest $Block } | Should -Throw
        [System.IO.File]::ReadAllBytes($manifest) | Should -BeExactly $before
    }

    It 'throws and changes nothing when the block <Case>' -ForEach @(
        @{ Case = 'returns nothing'; Block = { }; Lost = 3 }
        @{ Case = 'drops two entries'; Block = { param($entries) $entries[0] }; Lost = 2 }
    ) {
        Set-Content -LiteralPath $manifest -Value '[{"newName":"first"},{"newName":"second"},{"newName":"third"}]'
        $before = [System.IO.File]::ReadAllBytes($manifest)
        $thrown = { Update-Manifest $Block } | Should -Throw "*$Lost entries*" -PassThru
        $thrown.Exception.Message | Should -Not -Match 'first|second|third'
        [System.IO.File]::ReadAllBytes($manifest) | Should -BeExactly $before
        Get-LeftoverFile | Should -BeExactly 'manifest.json.lock'
    }

    It 'lets the block drop one entry, also the last one' {
        Set-Content -LiteralPath $manifest -Value '[{"newName":"a"},{"newName":"b"}]'
        Update-Manifest { param($entries) $entries | Where-Object newName -ne 'a' }
        Read-Names | Should -BeExactly 'b'
        Update-Manifest { param($entries) $entries | Where-Object newName -ne 'b' }
        (Get-Content -LiteralPath $manifest -Raw).Trim() | Should -BeExactly '[]'
    }

    It 'keeps unknown fields, dates and letters outside ASCII as they are' {
        $accent = [char]0xE9
        $text = '[{"newName":"a","zzz":{"deep":[{"x":[1.50,null,true]}]},"syncedAt":"2026-01-02T03:04:05.1000000+02:00","note":"caf' + $accent + '"}]'
        [System.IO.File]::WriteAllText($manifest, $text)
        Update-Manifest { param($entries) $entries; [pscustomobject]@{ newName = 'b' } }
        $saved = [System.IO.File]::ReadAllText($manifest)
        $first = [System.Text.Json.Nodes.JsonNode]::Parse($saved)[0]
        if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
            $first['syncedAt'].ToString() | Should -BeExactly '2026-01-02T03:04:05.1000000+02:00'
        }
        $first['zzz'].ToJsonString() | Should -Match '^\{"deep":\[\{"x":\[1\.50?,null,true\]\}\]\}$'
        $first['note'].ToString() | Should -BeExactly "caf$accent"
    }

    It 'reads one entry without a list and always saves a list' {
        Set-Content -LiteralPath $manifest -Value '{"newName":"a"}'
        Update-Manifest { param($entries) $entries }
        (Get-Content -LiteralPath $manifest -Raw).Trim() | Should -Match '^\['
        Read-Names | Should -BeExactly 'a'
        Update-Manifest { }
        (Get-Content -LiteralPath $manifest -Raw).Trim() | Should -BeExactly '[]'
    }

    It 'gives the block one array, also for a missing manifest' {
        $seen = @{}
        Update-Manifest ({ param($entries) $seen.IsArray = $entries -is [array]; $seen.Count = $entries.Count }.GetNewClosure())
        $seen.IsArray | Should -BeTrue
        $seen.Count | Should -Be 0
    }

    It 'waits for a program that has the manifest open' {
        if (-not $IsWindows) { Set-ItResult -Skipped -Because 'an open file stops a move on Windows only' }
        Set-Content -LiteralPath $manifest -Value '[{"newName":"a"}]'
        $tries = @{ Count = 0; Open = $null }
        Mock -ModuleName Strongbox Move-StrongboxManifestFile {
            if ($tries.Count++ -eq 0) { $tries.Open = [System.IO.FileStream]::new($To, 'Open', 'Read', 'Read') }
            try { [System.IO.File]::Move($From, $To, $Overwrite) } finally { $tries.Open.Dispose() }
        }
        Update-Manifest { param($entries) $entries; [pscustomobject]@{ newName = 'b' } }
        Read-Names | Should -BeExactly 'a,b'
        $tries.Count | Should -Be 2
    }

    It 'throws and names the wait when the lock is not free' {
        Set-Content -LiteralPath $manifest -Value '[{"newName":"a"}]'
        InModuleScope Strongbox { $script:StrongboxManifestLockSeconds = 0.3 }
        $held = [System.IO.FileStream]::new("$manifest.lock", 'OpenOrCreate', 'ReadWrite', 'None')
        try {
            { Update-Manifest { } } | Should -Throw '*manifest.json.lock*0.3 seconds*'
        } finally {
            $held.Dispose()
        }
        Read-Names | Should -BeExactly 'a'
    }

    It 'changes the file behind a link and leaves the link' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'making a link needs extra rights on Windows' }
        $target = Join-Path $folder 'real.json'
        Set-Content -LiteralPath $target -Value '[{"newName":"a"}]'
        New-Item -ItemType SymbolicLink -Path $manifest -Target $target | Out-Null
        Update-Manifest { param($entries) $entries; [pscustomobject]@{ newName = 'b' } }
        [System.IO.FileInfo]::new($manifest).LinkTarget | Should -BeExactly $target
        @(Get-Content -LiteralPath $target -Raw | ConvertFrom-Json).newName -join ',' | Should -BeExactly 'a,b'
    }

    It 'keeps the mode of the manifest and gives a new one 0600 on Linux' {
        if (-not $IsLinux) { Set-ItResult -Skipped -Because 'file modes are there on Linux only' }
        Update-Manifest { [pscustomobject]@{ newName = 'a' } }
        & stat -c '%a' $manifest | Should -BeExactly '600'
        & chmod 640 $manifest
        Update-Manifest { param($entries) $entries }
        & stat -c '%a' $manifest | Should -BeExactly '640'
    }
}

Describe 'Get-StrongboxEntry' {
    BeforeEach {
        $folder = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory -Path $folder | Out-Null
        $manifest = Join-Path $folder 'manifest.json'
        $env:STRONGBOX_MANIFEST = $manifest
        Mock -ModuleName Strongbox Get-SecretInfo {
            [pscustomobject]@{ Name = 'a'; Metadata = @{} }
            [pscustomobject]@{ Name = 'b::project'; Metadata = @{ RotationDays = 30 } }
        }
    }

    It 'returns every secret of the vault without a manifest' {
        $entries = @(InModuleScope Strongbox { Get-StrongboxEntry })
        $entries.InternalName -join ',' | Should -BeExactly 'a,b::project'
        $entries[1].Project | Should -BeExactly 'project'
        $entries[1].Entry.rotationDays | Should -Be 30
        $manifest | Should -Not -Exist
    }

    It 'throws when the manifest does not parse' {
        Set-Content -LiteralPath $manifest -Value '[{"newName":'
        { InModuleScope Strongbox { Get-StrongboxEntry } } | Should -Throw '*does not parse*'
    }
}

Describe 'The files beside the manifest' {
    It 'are ignored by git: <_>' -ForEach 'manifest.json', 'manifest.json.lock', 'manifest.json.tmp' {
        & git -C $repoRoot check-ignore --quiet --no-index $_
        $LASTEXITCODE | Should -Be 0
    }

    It 'do not hide the example' {
        & git -C $repoRoot check-ignore --quiet --no-index manifest.example.json
        $LASTEXITCODE | Should -Be 1
    }
}
