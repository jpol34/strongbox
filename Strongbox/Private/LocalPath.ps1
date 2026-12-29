function Get-StrongboxLocalPath {
    <#
    .SYNOPSIS
        Returns the local folder, or the path of one file or folder in it.
    .DESCRIPTION
        The folder is $env:STRONGBOX_HOME when that is set, else ~/.strongbox. A missing folder is
        made, readable by the user only. A bad STRONGBOX_HOME throws, so that a test or a second
        setup never lands in the real folder.
    #>
    param([string] $Item)

    if ($null -ne $env:STRONGBOX_HOME) {
        if (-not [System.IO.Path]::IsPathFullyQualified($env:STRONGBOX_HOME)) {
            throw "STRONGBOX_HOME must be a full path, but it is '$env:STRONGBOX_HOME'."
        }
        if ([System.IO.File]::Exists($env:STRONGBOX_HOME)) {
            throw "STRONGBOX_HOME must name a folder, but '$env:STRONGBOX_HOME' is a file."
        }
        $folder = $env:STRONGBOX_HOME
    } else {
        $folder = Join-Path $HOME '.strongbox'
    }
    $folder = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($folder))

    $path = $folder
    if ($Item) {
        $path = [System.IO.Path]::GetFullPath((Join-Path $folder $Item))
        $inside = [System.IO.Path]::EndsInDirectorySeparator($folder) ? $folder : $folder + [System.IO.Path]::DirectorySeparatorChar
        if (-not $path.StartsWith($inside, [System.StringComparison]::Ordinal)) {
            throw "'$Item' lies outside the local folder '$folder'."
        }
    }

    if (-not [System.IO.Directory]::Exists($folder)) { New-StrongboxPrivateFolder -Path $folder }
    $path
}

function New-StrongboxPrivateFolder {
    # The folder gets its access rights as it is made, so nobody else can open it in between.
    param([Parameter(Mandatory)] [string] $Path)

    if ($IsWindows) {
        $parent = [System.IO.Path]::GetDirectoryName($Path)
        if ($parent) { [System.IO.Directory]::CreateDirectory($parent) | Out-Null }
        $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $security = [System.Security.AccessControl.DirectorySecurity]::new()
        $security.SetAccessRuleProtection($true, $false)
        $security.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
            $user, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
        [System.IO.FileSystemAclExtensions]::Create([System.IO.DirectoryInfo]::new($Path), $security)
    } else {
        [System.IO.Directory]::CreateDirectory($Path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') | Out-Null
    }
}
