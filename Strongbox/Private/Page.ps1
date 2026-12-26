function Get-StrongboxPageTokenPath { [IO.Path]::Combine((Get-StrongboxHome), 'page-token.json') }

function Get-StrongboxPageTokenHash {
    param([Parameter(Mandatory)][string] $Token)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Token)))
}

function Test-StrongboxPageToken {
    <#
    .SYNOPSIS
        Says whether an Authorization header, 'Bearer <token>', holds the web page's current token.
    .DESCRIPTION
        Throws when no token was made yet, or when its file cannot be read.
    #>
    param([string] $Header)
    $ErrorActionPreference = 'Stop'
    $path = Get-StrongboxPageTokenPath
    try {
        $kept = Read-StrongboxNoteFile -Path $path -Fields hash
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'StrongboxFileDamaged*') {
            throw (New-StrongboxError -Id 'StrongboxPageTokenBlocked' -Category ResourceBusy -Message "The web page's token cannot be checked, because '$path' cannot be opened ($($_.Exception.GetBaseException().GetType().Name)). Try again once no other program holds that file.")
        }
        $kept = @{ hash = '' }
    }
    if (-not $kept) {
        throw (New-StrongboxError -Id 'StrongboxPageTokenAbsent' -Category ResourceUnavailable -Message "The web page has no token yet. Run 'strongbox serve token' in a terminal, and paste the token into the page.")
    }
    if ($kept.hash -notmatch '\A[0-9a-f]{64}\z') {
        throw (New-StrongboxError -Id 'StrongboxPageTokenDamaged' -Category InvalidData -Message "The web page's token cannot be checked, because '$path' is damaged. Run 'strongbox serve token' in a terminal for a new one.")
    }
    if ($Header -notmatch '\ABearer (\S+)\z') { return $false }
    [Security.Cryptography.CryptographicOperations]::FixedTimeEquals(
        [Convert]::FromHexString((Get-StrongboxPageTokenHash -Token $Matches[1])), [Convert]::FromHexString($kept.hash))
}

function New-StrongboxPageRequestError {
    param([Parameter(Mandatory)][string] $Message)
    New-StrongboxError -Id 'StrongboxPageRequestRefused' -Category InvalidArgument -Message $Message
}

function Add-StrongboxPageChange {
    # Runs after the store has changed, so it may not fail.
    param([Parameter(Mandatory)][string] $Action, [Parameter(Mandatory)][string] $Name)
    try {
        Add-StrongboxLogLine -Path ([IO.Path]::Combine((Get-StrongboxHome), 'page.log')) -Entry ([ordered]@{ time = Get-StrongboxNow; action = $Action; name = $Name })
    } catch {
        [Console]::Error.WriteLine("Strongbox: the $Action of secret '$Name' could not be recorded in page.log ($($_.Exception.GetBaseException().GetType().Name)).")
    }
}

function Get-StrongboxPageList {
    $time = { param($At) if ($At) { $At.ToString('o', [cultureinfo]::InvariantCulture) } }
    $rows = foreach ($secret in Get-StrongboxSecretList) {
        [ordered]@{
            name    = $secret.Name
            project = $secret.Project
            purpose = $secret.Purpose
            owner   = $secret.Owner
            created = & $time $secret.Created
            changed = & $time $secret.Changed
            damaged = $secret.Damaged
            blocked = $secret.Blocked
            # A target has a row for each place and value it may hold.
            targets = @($secret.Targets | Group-Object -Property Project, Target | ForEach-Object {
                    [ordered]@{
                        name      = $_.Group[0].Target
                        project   = $_.Group[0].Project
                        outOfDate = $_.Group.State -contains 'out of date'
                        mayHold   = $_.Group.State -contains 'may hold'
                        # Any other state counts as unknown, so that no copy looks good by default.
                        unknown   = @($_.Group.State | Where-Object { $_ -notin 'current', 'out of date', 'may hold' }).Count -gt 0
                    }
                })
        }
    }
    [ordered]@{ secrets = @($rows); warning = Get-StrongboxBackupProblem }
}

function Read-StrongboxPageSecret {
    # Returns the stored name and the value of the record with exactly this name.
    param([string] $Name)
    $value = ''
    $record = Get-StrongboxRecord -Name $Name
    if ($record) { $value = Read-StrongboxValue -Record $record -Use page }
    if ($value.Length -eq 0) {
        throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $Name -Message "Secret '$Name' was not found.")
    }
    [pscustomobject]@{ Name = $record.Name; Value = $value }
}

function Copy-StrongboxPageSecret {
    # Copies a value, and keeps its hash for the whole process, because the server stops in another runspace.
    param([Parameter(Mandatory)][string] $Value)
    [AppDomain]::CurrentDomain.SetData('StrongboxPageCopy', @{ Hash = Get-StrongboxPageTokenHash -Token $Value; Time = [datetime]::UtcNow })
    Copy-StrongboxValue -Value $Value -MarksRequired
}

function Clear-StrongboxPageCopy {
    # For the end of the server: empties the clipboard if it still holds what the page copied last.
    $copy = [AppDomain]::CurrentDomain.GetData('StrongboxPageCopy')
    # By then the ordinary clearing is over, its retries included, and the same text comes from somewhere else.
    if (-not $copy -or [datetime]::UtcNow -gt $copy.Time.AddSeconds($script:StrongboxClipboardSeconds + 10)) { return }
    $holds = { $text = Get-StrongboxClipboard; $text -and (Get-StrongboxPageTokenHash -Token $text) -ceq $copy.Hash }
    for ($i = 0; $i -lt 20; $i++) {
        try {
            if (-not (& $holds)) { return }
            Set-StrongboxClipboard -Value ''
            if (-not (& $holds)) { return }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    [Console]::Error.WriteLine('Strongbox: the clipboard could not be cleared, so it may still hold the copied value.')
}

function Save-StrongboxPageSecret {
    # Returns the stored name.
    param([AllowNull()][object] $Body)
    foreach ($field in 'name', 'mode', 'value', 'purpose', 'owner') {
        if ($null -ne $Body.$field -and $Body.$field -isnot [string]) { throw (New-StrongboxPageRequestError "Nothing was saved: '$field' must be text.") }
    }
    $name = "$($Body.name)"
    $storeHome = Get-StrongboxHome
    $null = Get-StrongboxRecordPath -Name $name -StoreHome $storeHome
    if ($Body.mode -cnotin 'add', 'edit') { throw (New-StrongboxPageRequestError "Nothing was saved: 'mode' must be add or edit.") }

    $change = @{}
    if ($Body.value) { $change.Value = $Body.value }
    foreach ($note in 'purpose', 'owner') { if ($null -ne $Body.$note) { $change[$note] = $Body.$note } }
    if ($Body.mode -ceq 'add') {
        if (-not $Body.value) { throw (New-StrongboxPageRequestError "Secret '$name' was not saved: a new secret needs a value.") }
        Save-StrongboxRecord -Name $name -IfAbsent @change
        return $name
    }

    # This thread can take the lock again, as the writer does. Held from the look to the write, it keeps another program
    # from removing the secret in between, which would turn this edit into a new secret.
    $lock = Enter-StrongboxLock -StoreHome $storeHome
    try {
        $record = Get-StrongboxRecord -Name $name
        if (-not $record) { throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Name $name -Message "Secret '$name' was not found.") }
        Save-StrongboxRecord -Name $record.Name @change
    } finally { Exit-StrongboxLock -Lock $lock }
    $record.Name
}

function Remove-StrongboxPageSecret {
    # Returns the stored name, or the name asked for when the record cannot say.
    param([string] $Name)
    # Checked here, because the remover's name is mandatory and an empty one would give PowerShell's own error.
    $null = Get-StrongboxRecordPath -Name $Name -StoreHome (Get-StrongboxHome)
    $stored = $Name
    try { $stored = (Get-StrongboxRecord -Name $Name).Name ?? $Name } catch { }
    Remove-StrongboxRecord -Name $Name
    $stored
}

function Invoke-StrongboxPageAction {
    <#
    .SYNOPSIS
        Does one action of the web page: list, reveal, copy, save or remove.
    .DESCRIPTION
        Returns Status, an HTTP code, and Body. Never throws: a failure has a Body with an 'error' text, which holds no value.
        A name is always the exact stored name, so a plain one means the global secret, whatever the current folder is.
    .PARAMETER Body
        For save: name, mode (add or edit), value, purpose and owner. A note that is null or left out of an edit stays.
    #>
    param([string] $Action, [string] $Name, [object] $Body)
    $ErrorActionPreference = 'Stop'
    $moved = $false
    try {
        $storeHome = Get-StrongboxHome
        # An absent home is reported by the store functions, in their own words.
        if ([IO.Directory]::Exists($storeHome)) { Push-Location -LiteralPath $storeHome; $moved = $true }
        $result = switch ($Action) {
            'list' { Get-StrongboxPageList }
            'reveal' { $secret = Read-StrongboxPageSecret -Name $Name; [ordered]@{ name = $secret.Name; value = $secret.Value } }
            'copy' {
                $secret = Read-StrongboxPageSecret -Name $Name
                Copy-StrongboxPageSecret -Value $secret.Value
                [ordered]@{ name = $secret.Name }
            }
            'save' {
                $stored = Save-StrongboxPageSecret -Body $Body
                Add-StrongboxPageChange -Action save -Name $stored
                [ordered]@{ name = $stored }
            }
            'remove' {
                $stored = Remove-StrongboxPageSecret -Name $Name
                Add-StrongboxPageChange -Action remove -Name $stored
                [ordered]@{ name = $stored }
            }
            default { throw (New-StrongboxPageRequestError 'The page asked for an action that does not exist.') }
        }
        [pscustomobject]@{ Status = 200; Body = $result }
    } catch {
        $id = ($_.FullyQualifiedErrorId -split ',')[0]
        $status = switch ($id) {
            'GetSecretNotFound' { 404 }
            'StrongboxSecretExists' { 409 }
            { $_ -in 'StrongboxPageRequestRefused', 'StrongboxNameRefused', 'StrongboxValueRefused' } { 400 }
            default { 500 }
        }
        # Only the module's own errors are known to quote no value.
        $text = $id -eq 'GetSecretNotFound' -or $id -like 'Strongbox*' ? $_.Exception.Message : "Strongbox could not do this ($($_.Exception.GetBaseException().GetType().Name))."
        [pscustomobject]@{ Status = $status; Body = [ordered]@{ error = $text } }
    } finally {
        if ($moved) { Pop-Location }
    }
}
