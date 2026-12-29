# How long a change waits for the lock, and how long one read or move waits for a file that
# another program holds open.
$script:StrongboxManifestLockSeconds = 60
$script:StrongboxManifestFileSeconds = 10

function Update-StrongboxManifest {
    <#
    .SYNOPSIS
        Gives the block the manifest's entries and saves what it returns.
    .DESCRIPTION
        The block gets the entries as one array argument and returns every entry to keep. It may
        drop one entry; a result that is shorter by more throws and changes nothing, because a
        block that forgets to return the entries looks the same. It runs again with fresh entries
        when a program that does not take the lock changed the file meanwhile, so it has no effects
        of its own. The file is replaced as a whole or not at all.
    .EXAMPLE
        Update-StrongboxManifest -Edit { param($entries) $entries; $newEntry }
    #>
    param([Parameter(Mandatory)] [scriptblock] $Edit)
    $ErrorActionPreference = 'Stop'

    # One variable holds everything, because the block sees this function's variables before its caller's.
    $manifestUpdate = @{ Path = Get-StrongboxManifestPath }
    # Replacing a link would cut it off from the file that other programs change.
    if ([System.IO.FileInfo]::new($manifestUpdate.Path).LinkTarget) {
        $manifestUpdate.Path = [System.IO.File]::ResolveLinkTarget($manifestUpdate.Path, $true).FullName
    }
    $manifestUpdate.Lock = Open-StrongboxManifestLock -Path $manifestUpdate.Path
    try {
        do {
            $manifestUpdate.Before = Get-StrongboxManifestText -Path $manifestUpdate.Path
            $manifestUpdate.Entries = @(ConvertFrom-StrongboxManifestText -Text $manifestUpdate.Before -Path $manifestUpdate.Path)
            $manifestUpdate.Had = $manifestUpdate.Entries.Count
            $manifestUpdate.Result = @(& $Edit $manifestUpdate.Entries)
            $manifestUpdate.Lost = $manifestUpdate.Had - $manifestUpdate.Result.Count
            if ($manifestUpdate.Lost -gt 1) {
                throw "The edit would lose $($manifestUpdate.Lost) entries of the manifest, and one change may drop one, so the manifest was not changed."
            }
            $manifestUpdate.After = ConvertTo-StrongboxManifestText -Entries $manifestUpdate.Result
        } until (Save-StrongboxManifestText -Path $manifestUpdate.Path -Before $manifestUpdate.Before -Text $manifestUpdate.After)
    } finally {
        $manifestUpdate.Lock.Dispose()
    }
}

function Read-StrongboxManifest {
    # Returns the entries, none when there is no manifest, and throws for one that does not parse.
    $path = Get-StrongboxManifestPath
    ConvertFrom-StrongboxManifestText -Text (Get-StrongboxManifestText -Path $path) -Path $path
}

function Open-StrongboxManifestLock {
    # The lock file stays after use: deleting it would let two processes lock two different files.
    param([Parameter(Mandatory)] [string] $Path)
    $lockFile = "$Path.lock"
    Invoke-StrongboxFileRetry -Seconds $script:StrongboxManifestLockSeconds -What "The manifest's lock '$lockFile'" -Do {
        [System.IO.FileStream]::new($lockFile, 'OpenOrCreate', 'ReadWrite', 'None')
    }
}

function Invoke-StrongboxFileRetry {
    # Windows refuses a file that another process has open with either of the two exceptions.
    param(
        [Parameter(Mandatory)] [scriptblock] $Do,
        [Parameter(Mandatory)] [string] $What,
        [double] $Seconds = $script:StrongboxManifestFileSeconds
    )
    $waited = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            return & $Do
        } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
            throw
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            if ($waited.Elapsed.TotalSeconds -ge $Seconds) {
                throw "$What was not free within $Seconds seconds: $($_.Exception.GetBaseException().Message)"
            }
        }
        Start-Sleep -Milliseconds (Get-Random -Minimum 10 -Maximum 50)
    }
}

function Get-StrongboxManifestText {
    # Returns $null when there is no file. The share mode keeps out a program that is writing the
    # file in place, whose half-written text would be read otherwise.
    param([Parameter(Mandatory)] [string] $Path)
    try {
        Invoke-StrongboxFileRetry -What "The manifest '$Path'" -Do {
            $stream = [System.IO.FileStream]::new($Path, 'Open', 'Read', 'Read, Delete')
            try {
                $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
                [System.IO.StreamReader]::new($stream, $strictUtf8, $true).ReadToEnd()
            } finally {
                $stream.Dispose()
            }
        }
    } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        $null
    } catch [System.Text.DecoderFallbackException] {
        throw "The manifest '$Path' is not UTF-8 text."
    }
}

function ConvertFrom-StrongboxManifestText {
    # Text has no type, because [string] would turn a missing file's $null into an empty file.
    param($Text, [Parameter(Mandatory)] [string] $Path)
    if ($null -eq $Text) { return }

    # Without DateKind (PowerShell 7.5) a date in an unknown field could be saved in another form.
    $asWritten = (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind') ? @{ DateKind = 'String' } : @{}
    try {
        if ([string]::IsNullOrWhiteSpace($Text)) { throw 'the file is empty.' }
        $parsed = ConvertFrom-Json -InputObject $Text -NoEnumerate -Depth 99 @asWritten -ErrorAction Stop
    } catch {
        throw "The manifest '$Path' does not parse: $($_.Exception.Message)"
    }

    # A manifest with one entry may be a bare object.
    if ($parsed -is [System.Management.Automation.PSCustomObject] -and $parsed.newName) { return $parsed }
    if ($parsed -isnot [array] -or $parsed.Where({ $_ -isnot [System.Management.Automation.PSCustomObject] }).Count) {
        throw "The manifest '$Path' is not a list of entries."
    }
    $parsed
}

function ConvertTo-StrongboxManifestText {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]] $Entries)
    foreach ($entry in $Entries) {
        if ($entry -isnot [System.Management.Automation.PSCustomObject] -and $entry -isnot [System.Collections.IDictionary]) {
            throw 'The edit returned something that is not a manifest entry, so the manifest was not changed.'
        }
    }
    (ConvertTo-Json -InputObject $Entries -Depth 100) + [Environment]::NewLine
}

function Save-StrongboxManifestText {
    # Returns $false, and changes nothing, when the file no longer holds the text in Before.
    param([Parameter(Mandatory)] [string] $Path, $Before, [Parameter(Mandatory)] [string] $Text)

    # Only the holder of the lock uses this name, so what a killed process left is overwritten.
    $newFile = "$Path.tmp"
    try {
        Write-StrongboxManifestFile -Path $newFile -Text $Text -ModeOf $Path
        Invoke-StrongboxFileRetry -What "The manifest '$Path'" -Do {
            if (-not [object]::Equals((Get-StrongboxManifestText -Path $Path), $Before)) { return $false }
            Move-StrongboxManifestFile -From $newFile -To $Path -Overwrite ($null -ne $Before)
            $true
        }
    } finally {
        [System.IO.File]::Delete($newFile)
    }
}

function Write-StrongboxManifestFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Text,
        [Parameter(Mandatory)] [string] $ModeOf
    )
    [System.IO.File]::Delete($Path)
    $options = [System.IO.FileStreamOptions]@{ Mode = 'CreateNew'; Access = 'Write'; Share = 'None' }
    if (-not $IsWindows) { $options.UnixCreateMode = 'UserRead, UserWrite' }
    $stream = [System.IO.FileStream]::new($Path, $options)
    try {
        $stream.Write([System.Text.UTF8Encoding]::new($false).GetBytes($Text))
        $stream.Flush($true)
    } finally {
        $stream.Dispose()
    }
    if (-not $IsWindows -and [System.IO.File]::Exists($ModeOf)) {
        [System.IO.File]::SetUnixFileMode($Path, [System.IO.File]::GetUnixFileMode($ModeOf))
    }
}

function Move-StrongboxManifestFile {
    param([string] $From, [string] $To, [bool] $Overwrite)
    [System.IO.File]::Move($From, $To, $Overwrite)
}
