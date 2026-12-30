# What a person chooses between, and whether a decision still fits what was shown. The rules are in docs/SYNC-API.md,
# "Conflicts" and "A person decides about what was shown". Nothing here reads or writes a file, a vault or a server.
# PowerShell compares texts by culture, so every hash goes through an ordinal set or [string]::Equals.

function Get-StrongboxChoiceList {
    # In a returned choice, Base is null only for a removal that nobody made: its base takes a key.
    param(
        [Parameter(Mandatory)] [object] $Item,
        [ValidateRange(1, [int]::MaxValue)] [int] $Limit = 100
    )
    $choices = [System.Collections.Generic.List[object]]::new()
    $byBase = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)

    $add = {
        param($Content, [string] $From = 'older', $Maker, $Time, [bool] $IsMarked)
        if ($null -eq $Content) { return }
        $origin = $Content.Origin
        if (-not $Time) { $Time = $Content.Time }
        $known = $null
        if ($Content.Base -and $byBase.TryGetValue($Content.Base, [ref]$known)) {
            $known.IsMarked = $known.IsMarked -or $IsMarked
            if (-not $known.Maker) { $known.Maker = $Maker }
            if (-not $known.Time) { $known.Time = $Time }
            if (-not $known.Origin) { $known.Origin = $origin }
            $rank = 'server', 'own', 'theirs', 'older'
            if ($rank.IndexOf($From) -lt $rank.IndexOf($known.From)) { $known.From = $From }
            return
        }
        $choice = [pscustomobject]@{
            Base = $Content.Base; From = $From; Origin = $origin; Maker = $Maker; Time = $Time
            IsRemoval = [bool]$Content.IsRemoval; IsMarked = $IsMarked; IsDefault = $false
        }
        $choices.Add($choice)
        if ($Content.Base) { $byBase.Add($Content.Base, $choice) }
    }
    $addEnvelope = {
        param($Envelope, [string] $From, [bool] $IsMarked)
        & $add $Envelope.Content $From $Envelope.Maker $Envelope.UpdatedAt $IsMarked
    }

    $current = $Item.Current
    $conflict = $Item.Conflict
    $theirs = $Item.Theirs
    if ($null -eq $current -or ($current.Opens -and $current.Counts)) {
        $isFormer = [bool]$theirs.IsFormer
        if ($current.Content) { & $addEnvelope $current 'server' $isFormer }
        elseif ($conflict.Server) { & $add $conflict.Server 'server' $null $null $isFormer }
        else { & $add $Item.Own 'own' }

        # Choice 0 of the envelope is left out: what the server has now stands in its place. Select-Object -Skip does
        # not count a null, so it would leave out choice 1 behind one.
        $kept = @($theirs.Choices)
        for ($at = 1; $at -lt $kept.Count; $at++) {
            & $add $kept[$at] ($at -eq 1 ? 'theirs' : 'older') $theirs.Maker $null $isFormer
        }
        foreach ($content in $conflict.Kept) { & $add $content }
        & $add $Item.Own 'own'
        foreach ($content in $Item.Others) { & $add $content }
        & $add $conflict.Server
    }
    else {
        $revisions = @($Item.History | Where-Object { $_.Opens -and [string]::Equals($_.Kind, 'item') } |
                Sort-Object -Property { [long]$_.Revision }, { [long]$_.Entry })
        $counting = @($revisions | Where-Object { $_.Counts })
        [long]$highest = if ($counting) { $counting[-1].Revision } else { 0 }

        & $add $Item.Own 'own'
        foreach ($envelope in $counting) {
            if ([long]$envelope.Revision -eq $highest) { & $addEnvelope $envelope 'server' $false }
        }
        & $add $conflict.Server
        foreach ($content in $conflict.Kept) { & $add $content }
        foreach ($content in $Item.Others) { & $add $content }

        $former = @(
            if ($current.Opens) { $current }
            $revisions | Where-Object { -not $_.Counts -and [long]$_.Revision -ge $highest }
        )
        if ($former -and -not $choices.Count) {
            $removal = $former.Content | Where-Object { $_.IsRemoval } | Select-Object -First 1
            & $add ([pscustomobject]@{ Base = $removal.Base; IsRemoval = $true; Origin = $null; Time = $null })
        }
        foreach ($envelope in $former) { & $addEnvelope $envelope 'older' $true }
    }

    $hasRemoval = [bool]($choices | Where-Object { $_.IsRemoval })
    $more = [System.Math]::Max(0, $choices.Count - $Limit)
    if ($more) {
        # What the device holds is always shown, in the last place when its own is beyond the limit.
        $own = $null
        if ($Item.Own.Base) { $null = $byBase.TryGetValue($Item.Own.Base, [ref]$own) }
        if ($own -and $choices.IndexOf($own) -ge $Limit) {
            $null = $choices.Remove($own)
            $choices.Insert($Limit - 1, $own)
        }
        $choices.RemoveRange($Limit, $more)
    }
    if ($choices.Count) { $choices[0].IsDefault = -not $hasRemoval -and -not $choices[0].IsMarked }
    [pscustomobject]@{ Choices = $choices.ToArray(); More = $more }
}

function New-StrongboxShown {
    # The text is: shown1.<numbered>.<visible>.<counted>.<last seen>.<waiting>.<records>.<SHA-256 of all before it>
    # A list is joined with '-', and a numbered hash begins with 'v' for visible or 'c' for counted. The sum finds
    # damage. It is no proof of who made the text, because anyone can make it anew.
    param(
        [Parameter(Mandatory)] [object] $Held,
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyCollection()] [object[]] $Choices,
        [AllowNull()] [AllowEmptyCollection()] [string[]] $Visible
    )
    $check = {
        param($Hash, [int] $Length = 64)
        if ("$Hash" -cnotmatch "\A[0-9a-f]{$Length}\z") {
            throw (New-StrongboxError -Id 'StrongboxNotAHash' -Message 'What is shown of this item holds a part that is no hash.')
        }
        "$Hash"
    }
    $eyes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $seen = if ($PSBoundParameters.ContainsKey('Visible')) { $Visible } else { $Choices.Base }
    foreach ($base in $seen) { if ($base) { $null = $eyes.Add($base) } }

    $done = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $numbered = foreach ($choice in $Choices) {
        $base = & $check $choice.Base
        if (-not $done.Add($base)) { throw (New-StrongboxError -Id 'StrongboxShownTwice' -Message 'A content stands twice among the choices.') }
        ($eyes.Contains($base) ? 'v' : 'c') + $base
    }
    $further = [System.Collections.Generic.List[string]]::new()
    $counted = [System.Collections.Generic.List[string]]::new()
    foreach ($base in @($Held.Contents) + @($Held.Own, $Held.LastSeen.base) + @($eyes)) {
        if (-not $base) { continue }
        $base = & $check $base
        if (-not $done.Add($base)) { continue }
        if ($eyes.Contains($base)) { $further.Add($base) } else { $counted.Add($base) }
    }

    $body = @(
        'shown1'
        $numbered -join '-'
        $further -join '-'
        $counted -join '-'
        if ($Held.LastSeen.envelopeHash) { & $check $Held.LastSeen.envelopeHash } else { '' }
        if ($Held.Waiting) { & $check $Held.Waiting } else { '' }
        @(foreach ($id in $Held.RecordIds) { if ($id) { & $check $id 32 } }) -join '-'
    ) -join '.'
    "$body.$(Get-StrongboxShownSum $body)"
}

function Get-StrongboxShownSum {
    param([Parameter(Mandatory)] [string] $Body)
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Body))).ToLowerInvariant()
}

function Read-StrongboxShown {
    # Shown takes any object, because a page can send anything, and a refused parameter would be an error.
    param([Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [AllowEmptyCollection()] [object] $Shown)
    if ($Shown -isnot [string]) { return $null }
    $list = { param($Mark, $Length) "(?:$Mark[0-9a-f]{$Length}(?:-$Mark[0-9a-f]{$Length})*)?" }
    $form = '\Ashown1\.{0}\.{1}\.{1}\.{2}\.{2}\.{3}\.[0-9a-f]{{64}}\z' -f (& $list '[vc]' 64), (& $list '' 64), '(?:[0-9a-f]{64})?', (& $list '' 32)
    if (-not [regex]::IsMatch($Shown, $form, 'CultureInvariant')) { return $null }

    $parts = $Shown.Split('.')
    if (-not [string]::Equals((Get-StrongboxShownSum $Shown.Substring(0, $Shown.Length - 65)), $parts[7])) { return $null }

    $numbered = [System.Collections.Generic.List[string]]::new()
    $visible = [System.Collections.Generic.List[string]]::new()
    $counted = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $parts[1].Split('-', [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $base = $entry.Substring(1)
        $numbered.Add($base)
        if ($entry[0] -ceq [char]'v') { $visible.Add($base) } else { $counted.Add($base) }
    }
    $visible.AddRange($parts[2].Split('-', [System.StringSplitOptions]::RemoveEmptyEntries))
    $counted.AddRange($parts[3].Split('-', [System.StringSplitOptions]::RemoveEmptyEntries))

    $once = [System.Collections.Generic.HashSet[string]]::new($visible, [System.StringComparer]::Ordinal)
    $once.UnionWith($counted)
    if ($once.Count -ne $visible.Count + $counted.Count) { return $null }

    [pscustomobject]@{
        Numbered  = $numbered.ToArray()
        Visible   = $visible.ToArray()
        Counted   = $counted.ToArray()
        LastSeen  = $parts[4] ? $parts[4] : $null
        Waiting   = $parts[5] ? $parts[5] : $null
        RecordIds = $parts[6].Split('-', [System.StringSplitOptions]::RemoveEmptyEntries)
    }
}

function Test-StrongboxShown {
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [AllowEmptyCollection()] [object] $Shown,
        [Parameter(Mandatory)] [object] $Held
    )
    $was = Read-StrongboxShown -Shown $Shown
    # Quotes make '' of every null. [string] leaves null what an if without else or a call without output gives.
    if ($null -eq $was -or -not [string]::Equals("$($was.Waiting)", "$($Held.Waiting)")) { return $false }

    $visible = [System.Collections.Generic.HashSet[string]]::new($was.Visible, [System.StringComparer]::Ordinal)
    $told = [System.Collections.Generic.HashSet[string]]::new($was.Counted, [System.StringComparer]::Ordinal)
    $told.UnionWith($visible)
    foreach ($base in @($Held.Contents) + @($Held.Own, $Held.LastSeen.base)) {
        if ($base -and -not $told.Contains($base)) { return $false }
    }
    if ($Held.Own -and -not $visible.Contains($Held.Own)) { return $false }

    $envelope = "$($Held.LastSeen.envelopeHash)"
    if (-not $envelope -or [string]::Equals($envelope, "$($was.LastSeen)")) { return $true }
    $visible.Contains("$($Held.LastSeen.base)")
}

function Get-StrongboxShownContent {
    # The first choice has the number 0. Choice takes any object: a missing number must not become 0, nor 0.5 a number.
    param(
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [AllowEmptyCollection()] [object] $Shown,
        [Parameter(Mandatory)] [AllowNull()] [AllowEmptyString()] [AllowEmptyCollection()] [object] $Choice
    )
    $was = Read-StrongboxShown -Shown $Shown
    if ($null -eq $was -or "$Choice" -cnotmatch '\A[0-9]{1,18}\z') { return $null }
    $number = [long]"$Choice"
    $number -lt $was.Numbered.Length ? $was.Numbered[$number] : $null
}
