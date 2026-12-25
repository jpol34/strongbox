function Get-StrongboxSentPath {
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][string] $StoreHome
    )
    $parts = foreach ($text in $Project, $Target) {
        $lower = $text.ToLowerInvariant()
        $encoded = [Uri]::EscapeDataString($lower)
        # Broken surrogates all encode to the same replacement character, so two such names would share a file.
        if ([Uri]::UnescapeDataString($encoded) -cne $lower) {
            throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Message 'The project or target name is refused: it holds a character that is not valid Unicode.')
        }
        $encoded
    }
    # Encoding leaves no '=' inside either part.
    $name = $parts -join '='
    if ($name.Length -gt 200) {
        throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Name $Target -Message "The target '$Target' of '$Project' is refused: the two names take $($name.Length) characters once encoded, and 200 is the most a file name can carry.")
    }
    [IO.Path]::Combine($StoreHome, 'sent', "t_$name.json")
}

function ConvertFrom-StrongboxSentBytes {
    # Throws when the bytes are not a whole sent record that belongs in the file at Path.
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes, [Parameter(Mandatory)][string] $Path)
    $document = [Text.Json.JsonDocument]::Parse($script:StrongboxUtf8.GetString($Bytes), [Text.Json.JsonDocumentOptions]::new())
    try {
        $root = $document.RootElement
        if ($root.GetProperty('format').GetInt32() -ne 1) { throw 'format' }
        $project = $root.GetProperty('project').GetString()
        $target = $root.GetProperty('target').GetString()
        $entries = @(foreach ($item in $root.GetProperty('secrets').EnumerateArray()) {
                $entry = [pscustomobject]@{
                    Name    = $item.GetProperty('name').GetString()
                    ValueId = $item.GetProperty('valueId').GetString()
                    State   = $item.GetProperty('state').GetString()
                    Time    = [datetime]::ParseExact($item.GetProperty('time').GetString(), 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind').ToUniversalTime()
                }
                if (-not $entry.Name -or -not $entry.ValueId -or $entry.State -cnotin 'may-hold', 'sent') { throw 'entry' }
                $entry
            })
    } finally { $document.Dispose() }
    $storeHome = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($Path))
    if ((Get-StrongboxSentPath -Project $project -Target $target -StoreHome $storeHome) -ne $Path) { throw 'target' }
    [pscustomobject]@{ Project = $project; Target = $target; Entries = $entries; Damaged = $false; Blocked = $false }
}

function New-StrongboxUnusableSent {
    # The file name is all there is to go by, so both names come back in lower case.
    param([Parameter(Mandatory)][string] $Path, [switch] $Damaged, [switch] $Blocked)
    $project, $target = [IO.Path]::GetFileNameWithoutExtension($Path).Substring(2).Split('=', 2) | ForEach-Object { [Uri]::UnescapeDataString($_) }
    [pscustomobject]@{ Project = $project; Target = $target; Entries = @(); Damaged = [bool]$Damaged; Blocked = [bool]$Blocked }
}

function Get-StrongboxSentRecord {
    <#
    .SYNOPSIS
        Returns every sent record as stored: Project, Target, Entries (Name, ValueId, State, Time), Damaged and Blocked.
    .DESCRIPTION
        Damaged marks a file that does not parse, Blocked one that cannot be opened. Both have no entries.
    #>
    param([string] $StoreHome = (Get-StrongboxHome))
    $ErrorActionPreference = 'Stop'
    $folder = [IO.Path]::Combine($StoreHome, 'sent')
    try {
        $paths = [IO.Directory]::GetFiles($folder, 't_*')
    } catch [IO.DirectoryNotFoundException] {
        return
    } catch {
        throw (New-StrongboxError -Id 'StrongboxStoreUnavailable' -Category ResourceUnavailable -Message "The record of what was sent cannot be used: the folder '$folder' cannot be listed ($($_.Exception.GetBaseException().GetType().Name)).")
    }
    foreach ($path in $paths | Where-Object { $_.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase) } | Sort-Object) {
        try {
            $bytes = Read-StrongboxFile -Path $path
            # Removed since the folder was listed.
            if ($null -eq $bytes) { continue }
        } catch {
            New-StrongboxUnusableSent -Path $path -Blocked
            continue
        }
        try {
            $sent = ConvertFrom-StrongboxSentBytes -Bytes $bytes -Path $path
        } catch {
            $sent = New-StrongboxUnusableSent -Path $path -Damaged
        }
        $sent
    }
}

function Save-StrongboxSent {
    <#
    .SYNOPSIS
        Records which secrets a target may hold (before sending) or holds (after sending).
    .DESCRIPTION
        -Records takes records from the store; only their Name and ValueId are kept.
        New entries join the old ones. -Replace, for a target replaced whole, drops the others. It acts with
        -State sent only, because until the send has ended the target may still hold them.
        Where another send overlapped this one, an entry stays may-hold when the outcome is open.
        Throws when the earlier entries cannot be read, so a sender must stop when the first call fails.
    #>
    param(
        [Parameter(Mandatory)][string] $Project,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Records,
        [Parameter(Mandatory)][ValidateSet('may-hold', 'sent')][string] $State,
        [switch] $Replace
    )
    $ErrorActionPreference = 'Stop'
    $storeHome = Get-StrongboxHome
    $path = Get-StrongboxSentPath -Project $Project -Target $Target -StoreHome $storeHome
    $State = $State.ToLowerInvariant()

    $given = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($record in $Records) {
        if (-not $record.Name -or -not $record.ValueId) {
            throw (New-StrongboxError -Id 'StrongboxSentRefused' -Category InvalidArgument -Name $record.Name -Message "Secret '$($record.Name)' cannot be recorded for target '$Target' of '$Project': its record has no name or no valueId.")
        }
        $key = $record.Name.ToLowerInvariant()
        if ($given.ContainsKey($key) -and $given[$key].ValueId -cne $record.ValueId) {
            throw (New-StrongboxError -Id 'StrongboxSentRefused' -Category InvalidArgument -Name $record.Name -Message "Secret '$($record.Name)' is listed twice for target '$Target' of '$Project', with two different values.")
        }
        $given[$key] = $record
    }

    $lock = $null
    try {
        $lock = Enter-StrongboxLock -StoreHome $storeHome
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        $bytes = Read-StrongboxFile -Path $path
        $old = @()
        if ($null -ne $bytes) {
            $file = try { ConvertFrom-StrongboxSentBytes -Bytes $bytes -Path $path } catch { $null }
            if (-not $file) {
                throw (New-StrongboxError -Id 'StrongboxRecordDamaged' -Category InvalidData -Name $Target -Message "The record of what target '$Target' of '$Project' holds is damaged, so nothing was added to it. Restore '$path' from a backup, or delete it once you know which secrets the target holds.")
            }
            $old = $file.Entries
        }

        $entries = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($entry in $old) { $entries[$entry.Name.ToLowerInvariant()] = $entry }

        if ($Replace -and $State -eq 'sent') {
            # What was recorded after this send began belongs to another sender, whose file may be the one that stayed.
            $began = foreach ($key in $given.Keys) {
                $entry = $entries[$key]
                if ($entry -and $entry.State -eq 'may-hold' -and $entry.ValueId -ceq $given[$key].ValueId) { $entry.Time }
            }
            $began = $began | Sort-Object | Select-Object -First 1
            foreach ($key in @($entries.Keys)) {
                if ($given.ContainsKey($key)) { continue }
                if ($began -and $entries[$key].Time -gt $began) { $entries[$key].State = 'may-hold' } else { $null = $entries.Remove($key) }
            }
        }

        $now = [datetime]::UtcNow
        foreach ($key in $given.Keys) {
            $entry = $entries[$key]
            # Another sender recorded a different value after this one began, and either may have landed last.
            $overlapped = $State -eq 'sent' -and $entry -and $entry.State -eq 'may-hold' -and $entry.ValueId -cne $given[$key].ValueId
            $entries[$key] = [pscustomobject]@{
                Name = $given[$key].Name; ValueId = $given[$key].ValueId; State = $overlapped ? 'may-hold' : $State; Time = $now
            }
        }

        $json = [ordered]@{
            format  = 1
            project = $Project
            target  = $Target
            secrets = @(foreach ($key in $entries.Keys | Sort-Object) {
                    $entry = $entries[$key]
                    [ordered]@{
                        name    = $entry.Name
                        valueId = $entry.ValueId
                        state   = $entry.State
                        time    = $entry.Time.ToString('o', [cultureinfo]::InvariantCulture)
                    }
                })
        } | ConvertTo-Json -Depth 4
        Write-StrongboxFile -Path $path -Bytes $script:StrongboxUtf8.GetBytes($json)
    } catch {
        $fault = $_.Exception.GetBaseException()
        if ($fault -isnot [IO.IOException] -and $fault -isnot [UnauthorizedAccessException]) { throw }
        throw (New-StrongboxError -Id 'StrongboxWriteFailed' -Category WriteError -Name $Target -Message "What target '$Target' of '$Project' holds was not saved, and any earlier record of it is unchanged: its file could not be opened, written or replaced ($($fault.GetType().Name)).")
    } finally {
        if ($lock) { Exit-StrongboxLock -Lock $lock }
    }
}
