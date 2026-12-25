$script:StrongboxTargetFields = @{
    railway = @('project', 'environment', 'service')
    ssh     = @('host', 'path')
    run     = @()
}

function Get-StrongboxJsonFields {
    <#
    .SYNOPSIS
        Returns a JSON object's fields by name, adding a problem for each unknown, repeated or missing key.
    #>
    param(
        [System.Text.Json.JsonElement]$Element,
        [string]$Place,
        [string[]]$Required,
        [string[]]$Allowed,
        [System.Collections.Generic.List[string]]$Problems
    )

    $fields = [System.Collections.Generic.Dictionary[string, System.Text.Json.JsonElement]]::new()
    if ($Element.ValueKind -ne 'Object') {
        $Problems.Add("$($Place ? $Place : 'top level'): must be an object")
        return $fields
    }

    $prefix = $Place ? "$Place." : ''
    foreach ($property in $Element.EnumerateObject()) {
        if ($property.Name -cnotin ($Required + $Allowed)) {
            $Problems.Add("$prefix$($property.Name): this key is not allowed here")
        } elseif (-not $fields.TryAdd($property.Name, $property.Value)) {
            $Problems.Add("$prefix$($property.Name): this key appears twice")
        }
    }
    foreach ($key in $Required) {
        if (-not $fields.ContainsKey($key)) { $Problems.Add("$prefix${key}: is missing") }
    }
    return $fields
}

function Get-StrongboxJsonText {
    <#
    .SYNOPSIS
        Returns a field's text, or null when it is absent or, with a problem added, not usable text.
    #>
    param(
        [System.Collections.Generic.Dictionary[string, System.Text.Json.JsonElement]]$Fields,
        [string]$Key,
        [string]$Place,
        [System.Collections.Generic.List[string]]$Problems
    )

    if (-not $Fields.ContainsKey($Key)) { return $null }
    if ($Fields[$Key].ValueKind -eq 'String') {
        $text = $Fields[$Key].GetString()
        if (-not [string]::IsNullOrWhiteSpace($text)) { return $text }
    }
    $Problems.Add("$Place.${Key}: must be text that is not blank")
    return $null
}

function Read-StrongboxProjectFile {
    <#
    .SYNOPSIS
        Reads and checks the strongbox.json at the root of the current repo.
    .DESCRIPTION
        Returns $null when there is no file. Any problem throws one error that lists every problem
        with its place. The error never repeats what the file holds beside a key, because that may
        be a pasted secret.
    .PARAMETER Path
        A project file, or a folder whose repo is used instead of the current one.
    #>
    [CmdletBinding()]
    param([string]$Path)

    $file = if ($Path) {
        $PSCmdlet.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    } else {
        (Get-Location -PSProvider FileSystem).ProviderPath
    }
    if ([System.IO.Directory]::Exists($file)) {
        $folder = [System.IO.DirectoryInfo]::new($file)
        while ($folder -and -not (Test-Path -LiteralPath (Join-Path $folder.FullName '.git'))) { $folder = $folder.Parent }
        if (-not $folder) { return $null }
        $file = Join-Path $folder.FullName 'strongbox.json'
    }
    if (-not [System.IO.File]::Exists($file)) { return $null }

    # The parser's message can quote the file. A failed task holds it without throwing, so it never reaches $Error.
    $stream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes([System.IO.File]::ReadAllText($file)))
    $parse = [System.Text.Json.JsonDocument]::ParseAsync($stream, [System.Text.Json.JsonDocumentOptions]::new(), [System.Threading.CancellationToken]::None)
    $null = [System.Threading.Tasks.Task]::WaitAny($parse)
    if ($parse.IsFaulted) { throw "$file is not valid JSON: see line $(1 + $parse.Exception.InnerException.LineNumber)." }
    $document = $parse.Result

    $problems = [System.Collections.Generic.List[string]]::new()
    $secrets = [System.Collections.Generic.List[object]]::new()
    $targets = [System.Collections.Generic.List[object]]::new()
    try {
        $root = Get-StrongboxJsonFields $document.RootElement '' @('secrets') @('targets') $problems

        # Windows variable names ignore case, so two spellings of one name would collide in a child.
        $envPlaces = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        if ($root.ContainsKey('secrets')) {
            if ($root['secrets'].ValueKind -ne 'Array') {
                $problems.Add('secrets: must be a list')
            } else {
                $index = 0
                foreach ($element in $root['secrets'].EnumerateArray()) {
                    $place = "secrets[$index]"
                    $index++
                    $fields = Get-StrongboxJsonFields $element $place @('name') @('env', 'purpose', 'optional') $problems
                    $name = Get-StrongboxJsonText $fields 'name' $place $problems
                    $variable = Get-StrongboxJsonText $fields 'env' $place $problems
                    $purpose = Get-StrongboxJsonText $fields 'purpose' $place $problems

                    $validVariable = '^[A-Za-z_][A-Za-z0-9_]*\z'
                    if ($variable -and $variable -cnotmatch $validVariable) {
                        $problems.Add("$place.env: must be a variable name (letters, digits and _, not starting with a digit)")
                        $variable = $null
                    } elseif (-not $fields.ContainsKey('env') -and $name -cmatch $validVariable) {
                        $variable = $name
                    }
                    if ($variable -and -not $envPlaces.TryAdd($variable, $place)) {
                        $problems.Add("$place.env: is the same variable as $($envPlaces[$variable])")
                    }

                    $optional = $false
                    if ($fields.ContainsKey('optional')) {
                        if ($fields['optional'].ValueKind -notin 'True', 'False') {
                            $problems.Add("$place.optional: must be true or false")
                        } else {
                            $optional = $fields['optional'].GetBoolean()
                        }
                    }

                    $secrets.Add([pscustomobject]@{ Name = $name; Env = $variable; Purpose = $purpose; Optional = $optional })
                }
            }
        }

        if ($root.ContainsKey('targets')) {
            if ($root['targets'].ValueKind -ne 'Object') {
                $problems.Add('targets: must be an object')
            } else {
                $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($property in $root['targets'].EnumerateObject()) {
                    $id = $property.Name
                    $place = "targets.$id"
                    if ([string]::IsNullOrWhiteSpace($id)) { $problems.Add("${place}: a target needs a name") }
                    if (-not $ids.Add($id)) { $problems.Add("${place}: this target appears twice (case is ignored)") }

                    $kind = $null
                    $kindElement = [System.Text.Json.JsonElement]::new()
                    if ($property.Value.ValueKind -eq 'Object' -and $property.Value.TryGetProperty('kind', [ref]$kindElement) -and
                        $kindElement.ValueKind -eq 'String' -and $kindElement.GetString() -cin $script:StrongboxTargetFields.Keys) {
                        $kind = $kindElement.GetString()
                    }

                    if ($kind) {
                        $fields = Get-StrongboxJsonFields $property.Value $place (@('kind', 'secrets') + $script:StrongboxTargetFields[$kind]) @() $problems
                    } else {
                        $fields = Get-StrongboxJsonFields $property.Value $place @('kind', 'secrets') @($script:StrongboxTargetFields.Values | ForEach-Object { $_ }) $problems
                        if ($fields.ContainsKey('kind')) { $problems.Add("$place.kind: must be railway, ssh or run") }
                    }

                    $texts = @{}
                    foreach ($key in 'project', 'environment', 'service', 'host', 'path') {
                        $texts[$key] = Get-StrongboxJsonText $fields $key $place $problems
                        # These become arguments of ssh and railway, which would read a leading dash as an option.
                        if ($texts[$key] -match '^\s*-|[\x00-\x1f\x7f]') {
                            $problems.Add("$place.${key}: must not start with a dash or hold a control character")
                        }
                    }
                    if ($texts.path -match '^([/\\~]|[a-z]:)|\.\.') {
                        $problems.Add("$place.path: must be relative to the login's home, without '..'")
                    }

                    $listed = [System.Collections.Generic.List[string]]::new()
                    if ($fields.ContainsKey('secrets')) {
                        if ($fields['secrets'].ValueKind -ne 'Array') {
                            $problems.Add("$place.secrets: must be a list")
                        } else {
                            $index = 0
                            foreach ($element in $fields['secrets'].EnumerateArray()) {
                                $entryPlace = "$place.secrets[$index]"
                                $index++
                                $variable = $element.ValueKind -eq 'String' ? $element.GetString() : $null
                                if ($null -eq $variable -or $variable -cnotin $secrets.Env) {
                                    $problems.Add("${entryPlace}: is not the env of a declared secret")
                                } elseif ($listed.Contains($variable)) {
                                    $problems.Add("${entryPlace}: is listed twice")
                                } else {
                                    $listed.Add($variable)
                                }
                            }
                        }
                    }

                    $targets.Add([pscustomobject]@{
                            Id = $id; Kind = $kind; Secrets = $listed.ToArray()
                            Project = $texts.project; Environment = $texts.environment; Service = $texts.service
                            Host = $texts.host; Path = $texts.path
                        })
                }
            }
        }
    } finally {
        $document.Dispose()
    }
    if ($problems.Count) { throw "$file has problems:`n  $($problems -join "`n  ")" }

    Push-Location -LiteralPath ([System.IO.Path]::GetDirectoryName($file))
    try { $project = Resolve-StrongboxProjectScope } finally { Pop-Location }

    return [pscustomobject]@{ Project = $project; Secrets = $secrets.ToArray(); Targets = $targets.ToArray() }
}
