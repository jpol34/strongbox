$script:StrongboxBackupFields = 'oldName', 'newName', 'scope', 'project', 'value', 'usedBy', 'purpose', 'rotationDays', 'status', 'owner', 'lastRotated'
$script:StrongboxBackupConfigLockSeconds = 60

function Write-StrongboxBackupFile {
    <#
    .SYNOPSIS
        Writes the entries to an encrypted file that the private key of each recipient opens.
    .DESCRIPTION
        An entry has the fields of $script:StrongboxBackupFields; one it lacks is saved as null.
        Every entry is in the file, or there is no file. The plain text goes to age's stdin only.
        A file that is there already is never replaced.
    #>
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string[]] $Recipients,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries
    )
    $ErrorActionPreference = 'Stop'
    # .NET does not follow PowerShell's current folder.
    $full = [System.IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
    $exists = New-StrongboxError -Id 'StrongboxBackupRefused' -Category ResourceExists -Message "No backup was written: '$full' exists already, and a backup never replaces a file."
    if ([System.IO.Path]::Exists($full)) { throw $exists }
    $folder = [System.IO.Path]::GetDirectoryName($full)
    if (-not [System.IO.Directory]::Exists($folder)) {
        throw (New-StrongboxError -Id 'StrongboxBackupRefused' -Category ObjectNotFound -Message "No backup was written: there is no folder '$folder'.")
    }
    foreach ($recipient in $Recipients) {
        if ($recipient -cnotmatch '\Aage1[0-9a-z]+\z') {
            throw (New-StrongboxError -Id 'StrongboxKeyRefused' -Category InvalidArgument -Message 'No backup was written: one of the keys to encrypt to is not an age public key. One starts with age1.')
        }
    }

    $bytes = ConvertTo-StrongboxBackupPayload -Entries $Entries
    $arguments = @('-e') + @($Recipients | ForEach-Object { '-r', $_ })
    $result = Invoke-StrongboxTool -Tool age -Arguments $arguments -InputBytes $bytes
    if ($result.ExitCode -ne 0 -or -not $result.Output.Length) {
        throw (New-StrongboxError -Id 'StrongboxBackupFailed' -Message "No backup was written: age ended with exit code $($result.ExitCode). $($result.ErrorText)".Trim())
    }

    $newFile = "$full.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        Write-StrongboxPrivateFile -Path $newFile -Bytes $result.Output
        Invoke-StrongboxFileRetry -What "The new backup '$newFile'" -Do {
            if ([System.IO.Path]::Exists($full)) { throw $exists }
            Move-StrongboxManifestFile -From $newFile -To $full -Overwrite $false
        }
    } finally {
        [System.IO.File]::Delete($newFile)
    }
}

function Read-StrongboxBackupFile {
    <#
    .SYNOPSIS
        Opens a backup with a private key and returns MadeAt (UTC), Device and Entries.
    .DESCRIPTION
        Throws for a key that does not fit and for a file that is not whole, and returns nothing of it.
    #>
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [securestring] $Key
    )
    $ErrorActionPreference = 'Stop'
    $full = [System.IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
    $refuse = {
        param($Why)
        New-StrongboxError -Id 'StrongboxBackupUnusable' -Category InvalidData -Message "The backup '$full' cannot be opened: $Why".Trim()
    }
    if (-not [System.IO.File]::Exists($full)) { throw (& $refuse 'there is no such file.') }

    $keyText = [System.Net.NetworkCredential]::new('', $Key).Password.Trim()
    # What age says about a malformed key can hold parts of it.
    if ($keyText -cnotmatch '\AAGE-SECRET-KEY-(PQ-)?1[0-9A-Z]+\z') {
        throw (& $refuse 'what was given is not an age private key. One starts with AGE-SECRET-KEY- and has no blanks in it.')
    }
    $result = Invoke-StrongboxTool -Tool age -Arguments '-d', '-i', '-', $full -InputBytes ([System.Text.Encoding]::UTF8.GetBytes("$keyText`n"))
    if ($result.ExitCode -ne 0) {
        $why = $result.ErrorText -match 'no identity matched' ? 'this key does not fit it.' : "the file is damaged, or the key is mistyped. $($result.ErrorText)"
        throw (& $refuse $why)
    }
    $backup = try { ConvertFrom-StrongboxBackupPayload -Bytes $result.Output } catch { $null }
    if (-not $backup) { throw (& $refuse 'the key fits, but what the file holds is not a whole Strongbox backup.') }
    $backup
}

function ConvertTo-StrongboxBackupPayload {
    # Returns the JSON bytes of a backup, values in plain text. Throws and names every entry that cannot be in it.
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries)
    $problems = [System.Collections.Generic.List[string]]::new()
    $saved = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Entries.Count; $i++) {
        $entry = $Entries[$i]
        if ($entry -is [System.Collections.IDictionary]) { $entry = [pscustomobject]$entry }
        $name = $entry.newName -is [string] -and $entry.newName ? "'$($entry.newName)$($entry.project ? "::$($entry.project)" : '')'" : $null
        if (-not $name) { $problems.Add("entry $($i + 1) (no name)"); continue }
        if ($null -eq $entry.value) { $problems.Add("$name (no readable value)"); continue }
        if ($entry.value -isnot [string]) { $problems.Add("$name (a $($entry.value.GetType().Name), not text)"); continue }
        $unknown = @($entry.PSObject.Properties.Name | Where-Object { $_ -notin $script:StrongboxBackupFields })
        if ($unknown) { $problems.Add("$name (a backup has no field '$($unknown -join "', '")')"); continue }

        $fields = [ordered]@{}
        foreach ($field in $script:StrongboxBackupFields) { $fields[$field] = $entry.$field }
        # Without the properties that PowerShell attaches to a line read from a file.
        $fields.value = $entry.value.ToString()
        $text = ConvertTo-Json -InputObject $fields -Depth 100 -Compress
        # Half of a surrogate pair becomes another character in UTF-8.
        $back = [System.Text.Encoding]::UTF8.GetString([System.Text.Encoding]::UTF8.GetBytes($text))
        if (-not [string]::Equals($text, $back, [StringComparison]::Ordinal)) { $problems.Add("$name (text that is not valid Unicode)"); continue }
        $saved.Add($fields)
    }
    if ($problems.Count) {
        throw (New-StrongboxError -Id 'StrongboxBackupRefused' -Category InvalidData -Message "No backup was written, because it cannot hold: $($problems -join ', ').")
    }

    $json = [ordered]@{
        format  = 3
        madeAt  = [datetime]::UtcNow.ToString('o', [cultureinfo]::InvariantCulture)
        device  = [Environment]::MachineName
        entries = $saved.ToArray()
    } | ConvertTo-Json -Depth 100 -Compress
    , [System.Text.Encoding]::UTF8.GetBytes($json)
}

function ConvertFrom-StrongboxBackupPayload {
    # Throws for anything but a whole backup.
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [byte[]] $Bytes)
    $backup = ConvertFrom-StrongboxJson -Text ([System.Text.Encoding]::UTF8.GetString($Bytes))
    if ($backup.format -ne 3 -or $backup.entries -isnot [array]) { throw 'This is not a backup of format 3.' }
    foreach ($entry in $backup.entries) {
        if (-not $entry.newName -or $entry.value -isnot [string]) { throw 'An entry lacks its name or its value.' }
    }
    [pscustomobject]@{
        MadeAt  = [datetime]::ParseExact($backup.madeAt, 'o', [cultureinfo]::InvariantCulture, 'RoundtripKind')
        Device  = $backup.device
        Entries = $backup.entries
    }
}

function ConvertFrom-StrongboxJson {
    # ConvertFrom-Json turns a text that looks like a date into a date, so a value would come back changed.
    param([Parameter(Mandatory)] [string] $Text)
    $document = [System.Text.Json.JsonDocument]::Parse($Text, [System.Text.Json.JsonDocumentOptions]@{ MaxDepth = 200 })
    try { ConvertFrom-StrongboxJsonElement $document.RootElement } finally { $document.Dispose() }
}

function ConvertFrom-StrongboxJsonElement {
    param([System.Text.Json.JsonElement] $Element)
    switch ($Element.ValueKind) {
        'Object' {
            $fields = [ordered]@{}
            foreach ($property in $Element.EnumerateObject()) { $fields[$property.Name] = ConvertFrom-StrongboxJsonElement $property.Value }
            [pscustomobject]$fields
        }
        'Array' { , @(foreach ($item in $Element.EnumerateArray()) { ConvertFrom-StrongboxJsonElement $item }) }
        'String' { $Element.GetString() }
        'Number' {
            $whole = [long]0
            if ($Element.TryGetInt64([ref]$whole)) { $whole } else { $Element.GetDouble() }
        }
        'True' { $true }
        'False' { $false }
        default { $null }
    }
}

function Write-StrongboxPrivateFile {
    # On Linux nobody else can read the file. On Windows it takes the access rights of its folder.
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [byte[]] $Bytes)
    # Linux locks a file only after it exists, so with Share None a program that opens it first stops the write.
    $options = [System.IO.FileStreamOptions]@{ Mode = 'CreateNew'; Access = 'Write'; Share = 'Read' }
    if (-not $IsWindows) { $options.UnixCreateMode = 'UserRead, UserWrite' }
    $stream = [System.IO.FileStream]::new($Path, $options)
    try {
        $stream.Write($Bytes)
        $stream.Flush($true)
    } finally {
        $stream.Dispose()
    }
}

function Get-StrongboxBackupConfig {
    # Returns the backup settings, with no keys and no places when there is no file yet.
    $ErrorActionPreference = 'Stop'
    $path = Get-StrongboxLocalPath -Item 'backup-config.json'
    $text = try {
        Invoke-StrongboxFileRetry -What "The backup settings '$path'" -Do { [System.IO.File]::ReadAllText($path) }
    } catch [System.IO.FileNotFoundException] {
        $null
    }
    if ($null -eq $text) {
        return [pscustomobject]@{ format = 1; recoveryPublicKey = $null; checkPublicKey = $null; places = @() }
    }

    $config = try { ConvertFrom-StrongboxJson -Text $text } catch { $null }
    if ($config -isnot [System.Management.Automation.PSCustomObject] -or $config.format -ne 1 -or $config.places -isnot [array]) {
        throw (New-StrongboxError -Id 'StrongboxFileDamaged' -Category InvalidData -Message "The backup settings '$path' are damaged or of a format this version does not know.")
    }
    $config
}

function Update-StrongboxBackupConfig {
    <#
    .SYNOPSIS
        Gives the block the backup settings and saves what it returns.
    .DESCRIPTION
        The settings are read and saved under one lock, and the file is replaced as a whole or not
        at all. A result that lacks a field the settings had throws and changes nothing.
        When the settings were not saved, also after Ctrl+C, Undo runs before the lock is given back.
    .EXAMPLE
        Update-StrongboxBackupConfig -Edit { param($config) $config.places += $newPlace; $config }
    #>
    param([Parameter(Mandatory)] [scriptblock] $Edit, [scriptblock] $Undo)
    $ErrorActionPreference = 'Stop'

    # One variable holds everything, because the block sees this function's variables before its caller's.
    $configUpdate = @{ Path = Get-StrongboxLocalPath -Item 'backup-config.json'; Saved = $false }
    $configUpdate.New = "$($configUpdate.Path).tmp"
    # The lock file stays after use: deleting it would let two processes lock two different files.
    $configUpdate.Lock = Invoke-StrongboxFileRetry -Seconds $script:StrongboxBackupConfigLockSeconds -What "The lock of the backup settings '$($configUpdate.Path).lock'" -Do {
        [System.IO.FileStream]::new("$($configUpdate.Path).lock", 'OpenOrCreate', 'ReadWrite', 'None')
    }
    try {
        $configUpdate.Config = Get-StrongboxBackupConfig
        $configUpdate.Fields = @($configUpdate.Config.PSObject.Properties.Name)
        $configUpdate.Result = @(& $Edit $configUpdate.Config)
        $configUpdate.Text = ConvertTo-StrongboxBackupConfigText -Result $configUpdate.Result -Fields $configUpdate.Fields

        # Only the holder of the lock uses this name, so a file there is what a killed process left.
        [System.IO.File]::Delete($configUpdate.New)
        Write-StrongboxPrivateFile -Path $configUpdate.New -Bytes ([System.Text.Encoding]::UTF8.GetBytes($configUpdate.Text))
        Invoke-StrongboxFileRetry -What "The backup settings '$($configUpdate.Path)'" -Do {
            Move-StrongboxManifestFile -From $configUpdate.New -To $configUpdate.Path -Overwrite $true
        }
        $configUpdate.Saved = $true
    } finally {
        try {
            if ($Undo -and -not $configUpdate.Saved) {
                # The first error is the one to report.
                try { $null = & $Undo } catch { Write-Warning "What was changed beside the backup settings could not be put back: $_" -WarningAction Continue }
            }
        } finally {
            try { [System.IO.File]::Delete($configUpdate.New) } finally { $configUpdate.Lock.Dispose() }
        }
    }
}

function ConvertTo-StrongboxBackupConfigText {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [AllowNull()] [object[]] $Result, [string[]] $Fields)
    $refuse = { param($Why) New-StrongboxError -Id 'StrongboxConfigRefused' -Category InvalidResult -Message "The backup settings were not changed: $Why" }
    if ($Result.Count -ne 1 -or $Result[0] -isnot [System.Management.Automation.PSCustomObject]) {
        throw (& $refuse 'the edit must return the settings and nothing else.')
    }
    $config = $Result[0]
    $lost = @($Fields | Where-Object { $_ -notin $config.PSObject.Properties.Name })
    if ($lost) { throw (& $refuse "the edit dropped the field '$($lost -join "', '")'.") }
    if ($config.format -ne 1) { throw (& $refuse 'the edit changed the format.') }
    # A filter in the block leaves one place without its list, and no place as null.
    $config.places = @($config.places | Where-Object { $null -ne $_ })
    (ConvertTo-Json -InputObject $config -Depth 100) + [Environment]::NewLine
}
