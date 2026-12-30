# The table of "What a device sends" in docs/SYNC-API.md. Hashes and contents are compared ordinally, because
# PowerShell's own operators compare by culture.

function Get-StrongboxSyncField {
    # Returns a field of an input, and throws when it is not there or not of its kind.
    param([object] $From, [string] $Part, [string] $Name, [ValidateSet('number', 'text', 'flag', 'any')] [string] $Kind)
    $there = $From -is [Collections.IDictionary] ? $From.Contains($Name) : $null -ne $From.PSObject.Properties[$Name]
    if (-not $there) { throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message "$Part.$Name is missing.") }
    $value = $From.$Name
    switch ($Kind) {
        'number' {
            if (($value -isnot [long] -and $value -isnot [int]) -or $value -lt 0) {
                throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message "$Part.$Name is not a 64-bit whole number from 0 up.")
            }
            return [long]$value
        }
        'text' {
            if ($null -ne $value -and ($value -isnot [string] -or $value.Length -eq 0)) {
                throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message "$Part.$Name is neither null nor a text with something in it.")
            }
        }
        'flag' {
            if ($value -isnot [bool]) {
                throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message "$Part.$Name is neither true nor false.")
            }
        }
    }
    $value
}

function Resolve-StrongboxSyncAction {
    <#
    .SYNOPSIS
        Returns the Action for one item, and as Reason the cell of the table it stands in. Reads and writes nothing.
    .DESCRIPTION
        Asked only for an item whose current envelope opens and counts, and with its oldest open record, whose After
        is cleared by then. Server.History may be null where it decides nothing: the server's envelope is the last seen
        one or has a lower revision, or nothing was seen before.
        An input that cannot be throws StrongboxSyncInputUnfit. What only a lying server can show gets an answer.
    #>
    param(
        [Parameter(Mandatory)] [AllowNull()] [object] $Record,
        [Parameter(Mandatory)] [object] $Server,
        [Parameter(Mandatory)] [object] $Known
    )
    function Stop-Unfit([string] $Message) { throw (New-StrongboxError -Id StrongboxSyncInputUnfit -Message $Message) }

    $knownRevision = Get-StrongboxSyncField $Known Known Revision number
    $knownHash = Get-StrongboxSyncField $Known Known EnvelopeHash text
    $knownRemoval = Get-StrongboxSyncField $Known Known IsRemoval flag
    $heldBase = Get-StrongboxSyncField $Known Known HeldBase text
    $serverRevision = Get-StrongboxSyncField $Server Server Revision number
    $serverHash = Get-StrongboxSyncField $Server Server EnvelopeHash text
    $serverBase = Get-StrongboxSyncField $Server Server Base text
    $serverRemoval = Get-StrongboxSyncField $Server Server IsRemoval flag
    # Read from the field itself, because a function returns an empty list as null.
    $null = Get-StrongboxSyncField $Server Server History any
    $history = $Server.History

    if (($knownRevision -eq 0) -ne ($null -eq $knownHash)) { Stop-Unfit 'Known.Revision and Known.EnvelopeHash do not go together.' }
    if ($knownRevision -eq 0 -and $knownRemoval) { Stop-Unfit 'Known.IsRemoval is set where nothing was seen.' }
    if (($serverRevision -eq 0) -ne ($null -eq $serverHash)) { Stop-Unfit 'Server.Revision and Server.EnvelopeHash do not go together.' }
    if (($serverRevision -eq 0) -ne ($null -eq $serverBase)) { Stop-Unfit 'Server.Revision and Server.Base do not go together.' }
    if ($serverRevision -eq 0 -and $serverRemoval) { Stop-Unfit 'Server.IsRemoval is set where the server has nothing.' }

    # An envelopeHash covers the revision, so one hash has one number.
    $numbers = [Collections.Generic.Dictionary[string, long]]::new([StringComparer]::Ordinal)
    function Add-Number([string] $Hash, [long] $Revision, [string] $Field) {
        if (-not $numbers.TryAdd($Hash, $Revision) -and $numbers[$Hash] -ne $Revision) {
            Stop-Unfit "$Field is an envelope that stands elsewhere with another revision."
        }
    }
    foreach ($entry in $history) {
        $revision = Get-StrongboxSyncField $entry Server.History Revision number
        $hash = Get-StrongboxSyncField $entry Server.History EnvelopeHash text
        if ($null -eq $hash) { Stop-Unfit 'Server.History has an entry without an EnvelopeHash.' }
        Add-Number $hash $revision Server.History.EnvelopeHash
    }
    $historyHasLast = $knownRevision -gt 0 -and $numbers.ContainsKey($knownHash)
    if ($knownRevision -gt 0) { Add-Number $knownHash $knownRevision Known.EnvelopeHash }
    if ($serverRevision -gt 0) { Add-Number $serverHash $serverRevision Server.EnvelopeHash }

    $isLast = $knownRevision -gt 0 -and [string]::Equals($serverHash, $knownHash, [StringComparison]::Ordinal)
    if ($isLast -and $serverRemoval -ne $knownRemoval) { Stop-Unfit 'Server.IsRemoval and Known.IsRemoval differ for one envelope.' }
    if ($null -eq $history) {
        if ($knownRevision -gt 0 -and $serverRevision -ge $knownRevision -and -not $isLast) { Stop-Unfit 'Server.History is null for an item that is not as last seen.' }
        $historyHasLast = $isLast
    }
    $column = if ($knownRevision -gt 0 -and ($serverRevision -lt $knownRevision -or -not $historyHasLast)) { 'Rewound' }
    elseif ($serverRevision -eq 0) { 'Nothing' }
    elseif ($isLast) { 'As last seen' }
    elseif ($serverRemoval) { 'Newer tombstone' }
    else { 'Newer value' }

    $serverHasValue = $serverRevision -gt 0 -and -not $serverRemoval
    if ($null -eq $Record) {
        $row = 'none'
        # A device without the value removed it if it last saw a tombstone. Else it lost it, and has nothing against the server's.
        $sameContent = if ($null -ne $heldBase) { [string]::Equals($heldBase, $serverBase, [StringComparison]::Ordinal) }
        else { -not $knownRemoval -or -not $serverHasValue }
    }
    else {
        $action = Get-StrongboxSyncField $Record Record Action text
        $basedOn = Get-StrongboxSyncField $Record Record BasedOn number
        $basedOnHash = Get-StrongboxSyncField $Record Record BasedOnHash text
        $after = Get-StrongboxSyncField $Record Record After text
        $isPick = Get-StrongboxSyncField $Record Record IsPick flag
        $recordBase = Get-StrongboxSyncField $Record Record Base text
        if ([Array]::IndexOf([string[]]('set', 'remove'), $action) -lt 0) { Stop-Unfit "Record.Action has no row in the table (state '$column')." }
        $isRemove = [string]::Equals($action, 'remove', [StringComparison]::Ordinal)
        if ($null -eq $recordBase) { Stop-Unfit 'Record.Base is null.' }
        if (($basedOn -eq 0) -ne ($null -eq $basedOnHash)) { Stop-Unfit 'Record.BasedOn and Record.BasedOnHash do not go together.' }
        if ($null -ne $after) { Stop-Unfit 'Record.After names an earlier record, which goes first and then says what this one is based on.' }
        if ($basedOn -gt 0) { Add-Number $basedOnHash $basedOn Record.BasedOnHash }
        $row = ($isPick ? 'pick' : $action) +
            ([string]::Equals($basedOnHash, $knownHash, [StringComparison]::Ordinal) ? ', based on the last seen' : ', based on an older one')
        $sameContent = [string]::Equals($recordBase, $serverBase, [StringComparison]::Ordinal)
    }
    $cell = "'$row' / '$column'"

    # The base of a removal is that of no value.
    $kinds = [Collections.Generic.Dictionary[string, bool]]::new([StringComparer]::Ordinal)
    if ($serverRevision -gt 0) { $kinds[$serverBase] = $serverRemoval }
    if ($null -ne $Record -and -not $kinds.TryAdd($recordBase, $isRemove) -and $kinds[$recordBase] -ne $isRemove) {
        Stop-Unfit "$cell cannot be: Record.Base is that of a removal and of a value."
    }
    if ($null -ne $heldBase -and -not $kinds.TryAdd($heldBase, $false) -and $kinds[$heldBase]) {
        Stop-Unfit "$cell cannot be: Known.HeldBase is that of a removal."
    }

    $same = $sameContent ? 'equal' : 'conflict'
    $last = $serverHasValue ? 'send' : 'equal'
    $value = $serverHasValue ? 'conflict' : 'equal'
    $table = @{
        # Nothing, As last seen, Newer value, Newer tombstone, Rewound
        'none'                            = 'none', 'none', 'take', 'take', $same
        'set, based on the last seen'     = 'send', 'send', $same, 'conflict', $same
        'set, based on an older one'      = 'conflict', $same, $same, 'conflict', $same
        'remove, based on the last seen'  = 'equal', $last, 'conflict', 'equal', $value
        'remove, based on an older one'   = 'equal', $value, 'conflict', 'equal', $value
        'pick, based on the last seen'    = 'send', 'send', 'ask-again', 'ask-again', 'ask-again'
        'pick, based on an older one'     = 'ask-again', 'ask-again', 'ask-again', 'ask-again', 'ask-again'
    }
    $place = [Array]::IndexOf([string[]]('Nothing', 'As last seen', 'Newer value', 'Newer tombstone', 'Rewound'), $column)
    $answer = $table.ContainsKey($row) -and $place -ge 0 ? $table[$row][$place] : $null
    if (-not $answer) { Stop-Unfit "The table has no action for $cell." }
    [pscustomobject]@{ Action = $answer; Reason = $cell }
}
