function New-StrongboxRandomString {
    <#
    Cryptographically random string holding at least one lowercase, uppercase, digit and symbol.
    Strings missing a class are thrown away whole, so no position is predictable. Look-alike
    characters (0/O, 1/l/I) are left out, and the symbols are ones most signup forms accept.
    #>
    param([Parameter(Mandatory)][int] $Length)
    $alphabet = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!@#%*-_=+?'
    do {
        $chars = for ($i = 0; $i -lt $Length; $i++) {
            $alphabet[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($alphabet.Length)]
        }
        $value = -join $chars
    } until ($value -cmatch '[a-z]' -and $value -cmatch '[A-Z]' -and $value -match '[2-9]' -and $value -match '[^a-zA-Z0-9]')
    $value
}
