#Requires -Version 7.0
#Requires -Modules Pester

# Three devices and a server, simulated in Tests/sim, ask the code in Strongbox/Private what to do. Tests/sim/SyncModel.ps1 says what is
# simulated, what is asked and what is judged.

BeforeDiscovery {
    $stored = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'sim' 'scenarios.json') -Raw | ConvertFrom-Json
    $scenarios = @(
        foreach ($name in $stored.first) { @{ File = 1; Name = $name } }
        foreach ($name in $stored.owner) { @{ File = 2; Name = $name } }
    )
    $switches = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'sim' 'switches.json') -Raw | ConvertFrom-Json |
        ForEach-Object { @{ Off = $_.Off; File = $_.File; Name = $_.Name; Fails = $_.Fails } }
    . (Join-Path $PSScriptRoot 'sim' 'SyncCells.ps1')
    $cells = Get-SyncCell
    # Always the same runs. Another range belongs into a run by hand: Invoke-SyncSeed in Tests/sim/SyncScenarios.ps1.
    $ranges = @(
        foreach ($from in 0..14) { @{ From = 1 + 20 * $from; To = 20 + 20 * $from } }
        @{ From = 409; To = 409 }      # two lists of one version, and the greater one has a file that does not open
        @{ From = 482; To = 482 }      # a device is stolen that has its first list and not yet the keys
    )
}

BeforeAll {
    $ErrorActionPreference = 'Stop'
    $sim = Join-Path $PSScriptRoot 'sim'
    . (Join-Path $sim 'SyncModel.ps1')
    . (Join-Path $sim 'SyncScenarios.ps1')
    . (Join-Path $sim 'SyncOwnerScenarios.ps1')
    . (Join-Path $sim 'SyncStories.ps1')
    . (Join-Path $sim 'SyncCells.ps1')
    Initialize-SyncSim -Private (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private')

    $stored = Get-Content -LiteralPath (Join-Path $sim 'scenarios.json') -Raw | ConvertFrom-Json
    $table = @{}
    $built = @(Get-SyncScenario)
    foreach ($one in $built) { $table["$($one.File) $($one.Name)"] = $one }

    $rules = @{}
    foreach ($one in Get-Content -LiteralPath (Join-Path $sim 'switches.json') -Raw | ConvertFrom-Json) { $rules[$one.Off] = $one }
}

AfterAll { $script:SimOff = @() }

Describe 'The names of the fixed scenarios' {
    It 'are the ones of the stored list, each once' {
        foreach ($file in @(1, 'first'), @(2, 'owner')) {
            $mine = @($built | Where-Object File -EQ $file[0]).Name
            ($mine | Sort-Object) -join "`n" | Should -BeExactly ((@($stored.($file[1])) | Sort-Object) -join "`n")
        }
    }

    It 'are the ones of the two models' {
        # The models are notes of the plan and stand only in the main checkout of who has them.
        $common = git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null
        $folder = if ($common) { Join-Path (Split-Path $common) 'docs' 'superpowers' 'plans' }
        $python = Get-Command python, py -CommandType Application -ErrorAction Ignore | Select-Object -First 1
        if (-not $folder -or -not (Test-Path (Join-Path $folder 'lapis-server-sync-model-owner.py'))) {
            Set-ItResult -Skipped -Because 'the two models are not in the repo, and there is no copy of them here'
            return
        }
        if (-not $python) {
            Set-ItResult -Skipped -Because 'there is no Python to read the two models with'
            return
        }
        $code = @'
import importlib.util, json, os, sys
out = {}
for name, file in (("first", "lapis-server-sync-model.py"), ("owner", "lapis-server-sync-model-owner.py")):
    spec = importlib.util.spec_from_file_location("sim_" + name, os.path.join(sys.argv[1], file))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    out[name] = [one[0] for one in module.FIXED]
    out[name + "Off"] = list(module.OFFS)
print(json.dumps(out))
'@
        $file = Join-Path $TestDrive 'names.py'
        Set-Content -LiteralPath $file -Value $code
        $theirs = & $python.Source -I -B $file $folder | ConvertFrom-Json
        $theirs.first.Count | Should -BeGreaterThan 0
        foreach ($name in 'first', 'owner') { $stored.$name -join "`n" | Should -BeExactly ($theirs.$name -join "`n") }
        ($rules.Keys | Sort-Object) -join "`n" | Should -BeExactly ((@($theirs.firstOff) + @($theirs.ownerOff) | Sort-Object -Unique) -join "`n")
    }
}

Describe 'A fixed scenario' {
    It '<Name>' -ForEach $scenarios {
        { Invoke-SyncScenario $table["$File $Name"] } | Should -Not -Throw
    }
}

Describe 'A rule that is switched off' {
    # Without the rule its scenario fails, and with what is written here. So the simulation sees the rule.
    It '<Off>: <Name>' -ForEach $switches {
        $script:SimOff = @($Off)
        try { { Invoke-SyncScenario $table["$File $Name"] } | Should -Throw -ExpectedMessage ([WildcardPattern]::Escape($Fails)) }
        finally { $script:SimOff = @() }
    }
}

Describe 'A cell of the table of what to do with a record' {
    It 'is reached and ends well: <Row> / <Column>: <Action>' -ForEach $cells {
        { Invoke-SyncCell -Row $Row -Column $Column -Action $Action -IsSame $IsSame } | Should -Not -Throw
    }

    It 'is there for each row and each column' {
        $all = Get-SyncCell | ForEach-Object { "$($_.Row) / $($_.Column)" } | Select-Object -Unique
        $all | Should -HaveCount 35
    }
}

Describe 'Random runs of 40 steps' {
    It 'end well: seeds <From> to <To>' -ForEach $ranges {
        foreach ($seed in $From..$To) {
            if (Invoke-SyncSeed -Seed $seed -Steps 40) { (Invoke-SyncSeed -Seed $seed -Steps 40 -Log) -join "`n" | Should -BeNullOrEmpty }
        }
    }
}
