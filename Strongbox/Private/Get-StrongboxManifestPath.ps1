function Get-StrongboxManifestPath {
    <#
    .SYNOPSIS
        Returns the manifest's path. The file may be missing, which counts as an empty manifest.
    .DESCRIPTION
        The first that applies: $env:STRONGBOX_MANIFEST; the path in manifest-path.txt, which
        Install-StrongboxModule.ps1 writes into an installed copy of the module; on Linux
        manifest.json in the local folder; manifest.json of the checkout. A bad STRONGBOX_MANIFEST
        throws, so that a second setup never changes the manifest of the first.
    #>
    if ($null -ne $env:STRONGBOX_MANIFEST) {
        if (-not [System.IO.Path]::IsPathFullyQualified($env:STRONGBOX_MANIFEST)) {
            throw "STRONGBOX_MANIFEST must be a full path, but it is '$env:STRONGBOX_MANIFEST'."
        }
        if ([System.IO.Directory]::Exists($env:STRONGBOX_MANIFEST)) {
            throw "STRONGBOX_MANIFEST must name a file, but '$env:STRONGBOX_MANIFEST' is a folder."
        }
        return [System.IO.Path]::GetFullPath($env:STRONGBOX_MANIFEST)
    }
    $pointerFile = Join-Path $PSScriptRoot '..' 'manifest-path.txt'
    if (Test-Path -LiteralPath $pointerFile) {
        return (Get-Content -LiteralPath $pointerFile -Raw).Trim()
    }
    if ($IsLinux) { return Get-StrongboxLocalPath -Item 'manifest.json' }
    [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' 'manifest.json'))
}
