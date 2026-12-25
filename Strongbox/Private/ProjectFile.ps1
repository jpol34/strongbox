$script:StrongboxTargetFields = [ordered]@{
    railway = @('project', 'environment', 'service')
    ssh     = @('host', 'path')
    run     = @()
}

function ConvertFrom-StrongboxJsonString {
    <#
    .SYNOPSIS
        Returns the text of a quoted JSON string, or null when it holds half of a Unicode surrogate pair.
    #>
    param([string]$Raw)

    # .NET throws on such a half and its message can quote the text, which would stay in $Error.
    $wholeEscape = '\\(?:u(?!d[89a-f])[0-9a-f]{4}|ud[89ab][0-9a-f]{2}\\ud[c-f][0-9a-f]{2}|[^u])'
    if (($Raw -replace $wholeEscape).Contains('\')) { return $null }
    return [System.Text.Json.JsonSerializer]::Deserialize($Raw, [string])
}

function Get-StrongboxJsonKey {
    <#
    .SYNOPSIS
        Returns a property's key, or null when it holds half of a Unicode surrogate pair.
    #>
    param([System.Text.Json.JsonProperty]$Property)

    # ToString gives the property as written in the file, starting at the key's opening quote.
    return ConvertFrom-StrongboxJsonString ([regex]::Match($Property.ToString(), '^"(?:[^"\\]|\\.)*"').Value)
}

function Get-StrongboxJsonFields {
    <#
    .SYNOPSIS
        Returns a JSON object's fields by name, adding a problem for each unknown, repeated or missing key.
    .DESCRIPTION
        An unknown or repeated key is given by its position, because a secret may be pasted as a key.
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
    $known = $Required + $Allowed
    $position = 0
    foreach ($property in $Element.EnumerateObject()) {
        $keyPlace = "$($Place ? $Place : 'top level'), key $position"
        $position++
        $key = Get-StrongboxJsonKey $property
        if ($key -cnotin $known) {
            $Problems.Add("${keyPlace}: is not a key allowed here: $($known -join ', ')")
        } elseif (-not $fields.TryAdd($key, $property.Value)) {
            $Problems.Add("${keyPlace}: repeats an earlier key; each may appear once, and these are allowed here: $($known -join ', ')")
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
        $text = ConvertFrom-StrongboxJsonString $Fields[$Key].GetRawText()
        if (-not [string]::IsNullOrWhiteSpace($text)) { return $text }
    }
    $Problems.Add("$Place.${Key}: must be text that is not blank and has no broken Unicode escape")
    return $null
}

function Read-StrongboxProjectFile {
    <#
    .SYNOPSIS
        Reads and checks the strongbox.json at the root of the current repo.
    .DESCRIPTION
        Returns $null when there is no file. Any problem throws one error that lists every problem
        with its place. The error never repeats text from the file, keys and target names included,
        because any of it may be a pasted secret.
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
                $targetIndex = 0
                foreach ($property in $root['targets'].EnumerateObject()) {
                    $id = Get-StrongboxJsonKey $property
                    $place = "targets[$targetIndex]"
                    $targetIndex++
                    if ([string]::IsNullOrWhiteSpace($id)) {
                        $problems.Add("${place}: a target needs a name that is not blank and has no broken Unicode escape")
                    } elseif (-not $ids.Add($id)) {
                        $problems.Add("${place}: has the same name as an earlier target (case is ignored)")
                    }

                    $kind = $null
                    if ($property.Value.ValueKind -eq 'Object') {
                        foreach ($field in $property.Value.EnumerateObject()) {
                            if ((Get-StrongboxJsonKey $field) -cne 'kind') { continue }
                            $text = $field.Value.ValueKind -eq 'String' ? (ConvertFrom-StrongboxJsonString $field.Value.GetRawText()) : $null
                            $kind = $text -cin $script:StrongboxTargetFields.Keys ? $text : $null
                        }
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
                                $variable = $element.ValueKind -eq 'String' ? (ConvertFrom-StrongboxJsonString $element.GetRawText()) : $null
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
    if ($problems.Count) { throw "$file has problems (positions count from 0):`n  $($problems -join "`n  ")" }

    Push-Location -LiteralPath ([System.IO.Path]::GetDirectoryName($file))
    try { $project = Resolve-StrongboxProjectScope } finally { Pop-Location }

    return [pscustomobject]@{ Project = $project; Secrets = $secrets.ToArray(); Targets = $targets.ToArray() }
}
