# Output is searched as bytes, held in a string with one Latin-1 character per byte: it need not be valid UTF-8,
# and everything around a value stays as the program wrote it.

function Get-StrongboxOutputEncoding {
    # The encodings a Windows program may write its output in. UTF-8 comes first and names the mask in ASCII text.
    $pages = 'HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Nls\CodePage'
    [Text.Encoding]::UTF8
    [Text.Encoding]::Unicode
    $numbers = foreach ($name in 'ACP', 'OEMCP') { [Microsoft.Win32.Registry]::GetValue($pages, $name, $null) }
    foreach ($number in @($numbers) + [Console]::OutputEncoding.CodePage | Where-Object { $_ } | Select-Object -Unique) {
        # Without a character a program writes the nearest one or a question mark.
        [Text.Encoding]::GetEncoding([int]$number)
        [Text.Encoding]::GetEncoding([int]$number, [Text.EncoderFallback]::ReplacementFallback, [Text.DecoderFallback]::ReplacementFallback)
    }
}

function New-StrongboxMask {
    <#
    .SYNOPSIS
        Returns the Pieces of output to look for, their Starts, and in Short the names of values too short to hide.
    .DESCRIPTION
        -Secrets takes objects with a Name and a Value. Spaces and line ends around a value are not part of it.
        A value of several lines is looked for whole, with each kind of line end, and line by line.
        Values and lines under four characters are left alone, because they match ordinary text. A value whose lines
        are all that short is still looked for whole, and counts as Short.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Secrets)
    $short = [Collections.Generic.List[string]]::new()
    $whole = [Collections.Generic.List[object]]::new()
    $lines = [Collections.Generic.List[object]]::new()
    foreach ($secret in $Secrets) {
        $value = $secret.Value.Trim()
        if ($value.Length -lt 4) {
            if (-not $short.Contains($secret.Name)) { $short.Add($secret.Name) }
            continue
        }
        $parts = $value -split '\r\n|\r|\n'
        if ($parts.Count -eq 1) {
            $whole.Add(@{ Name = $secret.Name; Text = $value; Line = $true })
            continue
        }
        # The last form is that of a program that turns each \n into \r\n, also after a \r.
        foreach ($text in $value, ($parts -join "`n"), ($parts -join "`r`n"), $value.Replace("`n", "`r`n")) {
            $whole.Add(@{ Name = $secret.Name; Text = $text; Line = $false })
        }
        $long = @($parts.Trim() | Where-Object Length -GE 4)
        if (-not $long -and -not $short.Contains($secret.Name)) { $short.Add($secret.Name) }
        foreach ($part in $long) { $lines.Add(@{ Name = $secret.Name; Text = $part; Line = $true }) }
    }

    $latin = [Text.Encoding]::Latin1
    $pieces = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $starts = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($encoding in Get-StrongboxOutputEncoding) {
        $unit = $encoding.CodePage -eq 1200 ? 2 : 1
        foreach ($item in @($whole) + @($lines)) {
            $bytes = $encoding.GetBytes($item.Text)
            # Replaced characters can leave little but question marks, which match ordinary text.
            $lossy = -not [string]::Equals($encoding.GetString($bytes), $item.Text, [StringComparison]::Ordinal)
            if ($lossy -and @($bytes -ne 0x3F).Count -lt 4) { continue }
            $text = $latin.GetString($bytes)
            if (-not $seen.Add($text)) { continue }
            for ($length = [Math]::Min(15, $text.Length - 1); $length -gt 0; $length--) { $null = $starts.Add($text.Substring(0, $length)) }
            $pieces.Add([pscustomobject]@{
                    Text  = $text
                    Key   = $text.Substring(0, [Math]::Min(16, $text.Length))
                    Mask  = $latin.GetString($encoding.GetBytes("[strongbox:$($item.Name)]"))
                    # From this length on, a start of the piece is hidden when the output ends in it.
                    # The start of a value of several lines is hidden line by line, so that its line ends stay.
                    Start = $item.Line ? 4 * $unit : [int]::MaxValue
                })
        }
    }
    # Starts holds every start of a piece that is shorter than a Key.
    [pscustomobject]@{ Pieces = $pieces.ToArray(); Starts = $starts; Short = $short.ToArray() }
}

function New-StrongboxMaskState {
    # What Hide-StrongboxValue carries from one part of a stream to the next: the text Held back, how much of its start
    # is Covered by the last mask shown, and that Mask.
    [pscustomobject]@{ Held = ''; Covered = 0; Mask = $null }
}

function Get-StrongboxStartLength {
    # Returns the length of the longest end of the text that is a start of the piece, from 16 up and short of the whole
    # piece, or 0. Each round looks for ends of $size up to twice $size, so that a text that repeats the first characters
    # of the piece gives few places to compare.
    param([Parameter(Mandatory)][string] $Piece, [Parameter(Mandatory)][string] $Text)
    $longest = [Math]::Min($Piece.Length - 1, $Text.Length)
    $size = 16
    while ($size * 2 -le $longest) { $size *= 2 }
    for (; $size -ge 16; $size /= 2) {
        $start = $Piece.Substring(0, $size)
        $at = $Text.Length - [Math]::Min($longest, 2 * $size - 1)
        while ($at -ge 0 -and ($at = $Text.IndexOf($start, $at, [StringComparison]::Ordinal)) -ge 0) {
            if ($Piece.StartsWith($Text.Substring($at), [StringComparison]::Ordinal)) { return $Text.Length - $at }
            $at++
        }
    }
    0
}

function Hide-StrongboxValue {
    <#
    .SYNOPSIS
        Returns the next part of a stream with every value in it replaced by its mask.
    .DESCRIPTION
        Text that can still turn out to be the start of a value is held back in -State. -Final marks the last part and
        returns everything. Where values overlap, nothing of either is shown; one inside another is hidden by the outer mask.
    #>
    param(
        [Parameter(Mandatory)][object] $Mask,
        [Parameter(Mandatory)][object] $State,
        [Parameter(Mandatory)][AllowEmptyString()][string] $Text,
        [switch] $Final
    )
    $Text = $State.Held + $Text
    # A long string as an argument of a method call is slow in PowerShell. So $Text is never one inside a loop: its own
    # methods are called, or the part that matters is passed.
    $held = 0
    $found = [Collections.Generic.List[object]]::new()
    foreach ($piece in $Mask.Pieces) {
        $length = 0
        $first = $Text.IndexOf($piece.Key, [StringComparison]::Ordinal)
        if ($first -ge 0) {
            $at = $first - 1
            while (($at = $Text.IndexOf($piece.Text, $at + 1, [StringComparison]::Ordinal)) -ge 0) {
                $found.Add([pscustomobject]@{ Start = $at; End = $at + $piece.Text.Length; Mask = $piece.Mask })
            }
            if ($piece.Text.Length -gt 16) { $length = Get-StrongboxStartLength -Piece $piece.Text -Text $Text }
        }
        if (-not $Final) {
            $held = [Math]::Max($held, $length)
            continue
        }
        if (-not $length) {
            $length = [Math]::Min([Math]::Min(15, $piece.Text.Length - 1), $Text.Length)
            while ($length -gt 0 -and -not $Text.EndsWith($piece.Text.Substring(0, $length), [StringComparison]::Ordinal)) { $length-- }
        }
        if ($length -and $length -ge $piece.Start) {
            $found.Add([pscustomobject]@{ Start = $Text.Length - $length; End = $Text.Length; Mask = $piece.Mask })
        }
    }
    if (-not $Final -and -not $held) {
        $held = [Math]::Min(15, $Text.Length)
        while ($held -gt 0 -and -not $Mask.Starts.Contains($Text.Substring($Text.Length - $held))) { $held-- }
    }
    $cut = $Text.Length - $held

    $shown = [Text.StringBuilder]::new()
    $end = $State.Covered
    $last = $State.Mask
    foreach ($match in $found | Sort-Object -Stable Start, @{ Expression = 'End'; Descending = $true }) {
        if ($match.Start -ge $cut) { break }
        if ($match.End -le $end) { continue }
        if ($match.Start -ge $end) {
            $null = $shown.Append($Text.Substring($end, $match.Start - $end))
            $last = $null
        }
        if (-not [string]::Equals($match.Mask, $last, [StringComparison]::Ordinal)) {
            $last = $match.Mask
            $null = $shown.Append($last)
        }
        $end = $match.End
    }
    if ($end -lt $cut) {
        $null = $shown.Append($Text.Substring($end, $cut - $end))
        $end = $cut
        $last = $null
    }
    $State.Held = $Text.Substring($cut)
    $State.Covered = $end - $cut
    $State.Mask = $last
    $shown.ToString()
}

function Write-StrongboxShortWarning {
    # On stderr itself: a PowerShell warning goes to stdout when PowerShell runs as a program of its own.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Names)
    if ($Names) { [Console]::Error.WriteLine("Strongbox: these are not masked, because the value or each of its lines is under four characters: $($Names -join ', ').") }
}

function Protect-StrongboxText {
    <#
    .SYNOPSIS
        Copies stdin to stdout with the values of the named secrets replaced by [strongbox:NAME].
    .DESCRIPTION
        Works on the streams of the process, byte for byte, and not on the pipeline. Any error comes before the first
        byte of output. The reads are not logged.

        Values under four characters are not masked, and are named on stderr. So is a value whose lines are all that
        short, which is masked only where it appears whole. A value that was cut short, as a formatted table does, or
        written in another form, such as base64, is shown. Text that ends in four or more characters that start a value is
        masked there, whatever they are.
    .PARAMETER StoredName
        The secrets' full stored names: NAME for a global secret, NAME::owner/repo for a project's. The current folder
        plays no part, and neither stands in for the other.
    #>
    [CmdletBinding()]
    param([Parameter(Position = 0)][string[]] $StoredName)
    $ErrorActionPreference = 'Stop'

    if (-not $StoredName) {
        throw (New-StrongboxError -Id 'StrongboxNameRefused' -Category InvalidArgument -Message 'No text was returned: give the stored name of each secret to mask.')
    }
    $absent = [Collections.Generic.List[string]]::new()
    $secrets = foreach ($name in $StoredName) {
        $record = Get-StrongboxRecord -Name $name
        if ($record) {
            [pscustomobject]@{ Name = $record.Name; Value = Read-StrongboxValue -Record $record -Use mask }
        } else {
            $absent.Add("'$name'")
        }
    }
    if ($absent.Count) {
        throw (New-StrongboxError -Id 'GetSecretNotFound' -Category ObjectNotFound -Message "No text was returned. These secrets were not found: $($absent -join ', ').")
    }

    $mask = New-StrongboxMask @($secrets)
    $text = [IO.MemoryStream]::new()
    [Console]::OpenStandardInput().CopyTo($text)
    $latin = [Text.Encoding]::Latin1
    $shown = $latin.GetBytes((Hide-StrongboxValue -Mask $mask -State (New-StrongboxMaskState) -Text $latin.GetString($text.ToArray()) -Final))
    Write-StrongboxShortWarning $mask.Short
    [Console]::OpenStandardOutput().Write($shown, 0, $shown.Length)
}
