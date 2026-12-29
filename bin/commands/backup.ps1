@{
    Section = 3
    Order   = 1
    Usage   = @'
  backup export <path>             Back up manifest + every secret value to an encrypted file
                                    (prompts for a passphrase - never pass it as an argument,
                                    that would land in shell history and process-list args)
  backup import <path> [--force]   Restore from a backup file (prompts for the passphrase)
  backup key [--replace]           Make the recovery key, which opens the backups when every
                                    device is lost. Shows it once, to write on two sheets of
                                    paper. Only for a person at a terminal
  backup key --check               Say whether a key typed from a sheet is the right one
  backup trust <public key>        Use a recovery key that was made on another device
  backup run [--verify]            Back up now
  backup status                    Show the state of the backups
  backup restore <path> [--force] [--only <name>]...
                                    Restore from a file made for the recovery key
  backup send <path>               Copy a backup file to every place
  backup place ssh|rclone <target> <folder> [--fetch-only]
                                    Add a place that keeps copies
'@
    Run     = {
        param([string[]] $Rest)
        $sub = $Rest[0]
        $more = [string[]]@($Rest | Select-Object -Skip 1)

        # No usage error repeats a word, because it can be a key that was given by mistake.
        if ($sub -eq 'key') {
            $usage = 'Usage: strongbox backup key [--replace | --check]'
            if ($more.Count -gt 1 -or ($more.Count -and $more[0] -notin '--replace', '--check')) { throw $usage }
            if ($more -contains '--check') {
                $fits = New-StrongboxRecoveryKey -Check
                if ($fits) { Write-Host 'This is the right key: it opens the backups that this device makes.'; return }
                Write-Host ($null -eq $fits ? 'Stopped. Nothing was compared.' : 'This is a whole key, but not the one this device makes backups for.') -ForegroundColor Red
                exit 1
            }
            $made = New-StrongboxRecoveryKey -Replace:($more -contains '--replace')
            if (-not $made) {
                Write-Host 'Stopped. Nothing was saved, and the key you were shown opens nothing. Cross out what you just wrote down.' -ForegroundColor Red
                if ($more -contains '--replace') { Write-Host 'A key from before still counts: keep its sheets.' }
                exit 1
            }
            Write-Host "The recovery key is saved. Write its fingerprint on both sheets: $($made.Fingerprint)"
            Write-Host "On every other device, run: strongbox backup trust $($made.PublicKey)"
            if ($made.Replaced) {
                Write-Host "Every other device still has the old key, $($made.Replaced), until that command ran there. 'strongbox check' shows the difference."
                Write-Host 'Keep the old sheets until all devices agree and each place has a new file. Older backups still need them.'
            }
            return
        }
        if ($sub -eq 'trust') {
            if ($more.Count -ne 1) { throw 'Usage: strongbox backup trust <public key>' }
            $trusted = Set-StrongboxRecoveryKey -PublicKey $more[0]
            Write-Host "This device makes its backups for the recovery key with the fingerprint $($trusted.Fingerprint). Compare it with the sheet."
            Write-Host "If it differs, do not go on: backups made now would not open with the sheet. Run this command again with the public key as the first device printed it."
            if ($trusted.Replaced) { Write-Host "Before, it had the key $($trusted.Replaced). Backups made until now still need the sheet of that key." }
            return
        }

        $functions = @{
            run = 'Invoke-StrongboxBackup'; status = 'Get-StrongboxHealth'; restore = 'Restore-StrongboxBackup'
            send = 'Send-StrongboxBackupFile'; place = 'Set-StrongboxBackupPlace'
        }
        if ($sub -and $functions.ContainsKey($sub)) {
            # Only what is loaded: another installed version of the module can have the function.
            if (-not (Get-Command -Name $functions[$sub] -ListImported -ErrorAction Ignore)) {
                Write-Host "'strongbox backup $sub' is not built yet. Nothing was done." -ForegroundColor Red
                exit 1
            }
            $usage = @{
                run     = 'Usage: strongbox backup run [--verify]'
                status  = 'Usage: strongbox backup status'
                restore = 'Usage: strongbox backup restore <path> [--force] [--only <name>]...'
                send    = 'Usage: strongbox backup send <path>'
                place   = 'Usage: strongbox backup place ssh|rclone <target> <folder> [--fetch-only]'
            }[$sub]
            $switches = @{ run = '--verify'; restore = '--force'; place = '--fetch-only' }
            $plain = [System.Collections.Generic.List[string]]::new()
            $only = [System.Collections.Generic.List[string]]::new()
            $isSwitched = $false
            for ($i = 0; $i -lt $more.Count; $i++) {
                if ($more[$i] -eq $switches[$sub]) { $isSwitched = $true }
                elseif ($sub -eq 'restore' -and $more[$i] -eq '--only') {
                    if (-not $more[$i + 1] -or $more[$i + 1].StartsWith('--')) { throw $usage }
                    $only.Add($more[++$i])
                }
                elseif (-not $more[$i] -or $more[$i].StartsWith('--')) { throw $usage }
                else { $plain.Add($more[$i]) }
            }
            $needed = @{ run = 0; status = 0; restore = 1; send = 1; place = 3 }[$sub]
            if ($plain.Count -ne $needed) { throw $usage }
            switch ($sub) {
                'run' { Invoke-StrongboxBackup -Verify:$isSwitched }
                'status' { ConvertTo-DisplayTable (Get-StrongboxHealth) }
                'restore' {
                    $names = $only.Count ? @{ Only = $only.ToArray() } : @{}
                    Restore-StrongboxBackup -Path $plain[0] -Force:$isSwitched @names
                }
                'send' { Send-StrongboxBackupFile -Path $plain[0] }
                'place' { Set-StrongboxBackupPlace -Kind $plain[0] -Target $plain[1] -Folder $plain[2] -FetchOnly:$isSwitched }
            }
            return
        }

        $path = $Rest[1]
        if (-not $path) { throw "Usage: strongbox backup export|import <path> [--force]" }
        $pass = Read-Host -AsSecureString "Passphrase"
        switch ($sub) {
            'export' { Export-StrongboxBackup -Path $path -Passphrase $pass }
            'import' {
                $force = $Rest -contains '--force'
                Import-StrongboxBackup -Path $path -Passphrase $pass -Force:$force
            }
            default { throw "Usage: strongbox backup export|import <path> [--force]" }
        }
    }
}
