#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $script:savedHome = $env:STRONGBOX_HOME
    $script:savedPath = $env:PATH
    $script:savedClaude = $env:CLAUDECODE
    $env:STRONGBOX_HOME = Join-Path $TestDrive 'home'
    Import-Module (Join-Path $PSScriptRoot '..' 'Strongbox' 'Strongbox.psd1') -Force

    # The stub writes each call to STUB_LOG: <n>.args with one argument a line, <n>.stdin, <n>.env with its
    # environment, and <n>.sent with the sent record as it was during the call. When STUB_FAIL is one of its
    # arguments it repeats its stdin on both outputs and exits 1.
    $source = Join-Path $TestDrive 'stub.cs'
    Set-Content -LiteralPath $source -Value @'
using System;
using System.Collections;
using System.IO;
using System.Text;
static class Stub {
    static int Main(string[] args) {
        var log = Environment.GetEnvironmentVariable("STUB_LOG");
        var call = Path.Combine(log, (Directory.GetFiles(log, "*.args").Length + 1).ToString());
        File.WriteAllText(call + ".args", string.Join("\n", args));
        var held = new MemoryStream();
        Console.OpenStandardInput().CopyTo(held);
        File.WriteAllBytes(call + ".stdin", held.ToArray());
        var env = new StringBuilder();
        foreach (DictionaryEntry e in Environment.GetEnvironmentVariables()) { env.Append(e.Key + "=" + e.Value + "\n"); }
        File.WriteAllText(call + ".env", env.ToString());
        var sent = Path.Combine(Environment.GetEnvironmentVariable("STRONGBOX_HOME"), "sent");
        if (Directory.Exists(sent)) foreach (var file in Directory.GetFiles(sent, "*.json")) { File.Copy(file, call + ".sent"); }
        if (Array.IndexOf(args, Environment.GetEnvironmentVariable("STUB_FAIL")) < 0) { return 0; }
        var text = Encoding.UTF8.GetString(held.ToArray());
        Console.Out.Write("out " + text);
        Console.Error.Write("Unauthorized <" + text + ">. Please login with `railway login`\n");
        return 1;
    }
}
'@
    $script:tools = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'tools')).FullName
    $built = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo "/out:$(Join-Path $tools 'program.exe')" $source
    if ($LASTEXITCODE -ne 0) { throw "The stub did not compile: $built" }
    Set-Content -LiteralPath (Join-Path $tools 'railway.cmd') -Value "@ECHO off`r`n`"%~dp0program.exe`" %*"
    $script:gitFolder = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source

    function New-Folder { (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName }
    function Save([string] $Name, [string] $Value) {
        InModuleScope Strongbox -Parameters @{ N = $Name; V = $Value } { Save-StrongboxRecord -Name $N -Value $V }
    }
    function Set-ProjectFile([object[]] $Secrets, [string[]] $Listed, [hashtable] $Target = @{}) {
        $api = @{ kind = 'railway'; project = 'made-up-id'; environment = 'production'; service = 'the api'; secrets = @($Listed) }
        foreach ($key in $Target.Keys) { $api[$key] = $Target[$key] }
        $file = @{
            secrets = @($Secrets)
            targets = @{
                api = $api
                pi  = @{ kind = 'ssh'; host = 'example-host'; path = 'example.env'; secrets = @() }
                pod = @{ kind = 'run'; secrets = @() }
            }
        }
        [IO.File]::WriteAllText((Join-Path $script:repo 'strongbox.json'), ($file | ConvertTo-Json -Depth 5))
    }
    function Get-Calls {
        $count = @(Get-ChildItem -LiteralPath $env:STUB_LOG -Filter '*.args').Count
        for ($i = 1; $i -le $count; $i++) {
            $path = Join-Path $env:STUB_LOG "$i"
            [pscustomobject]@{
                Arguments = [IO.File]::ReadAllText("$path.args") -split "`n"
                Stdin     = [IO.File]::ReadAllText("$path.stdin")
                Env       = [IO.File]::ReadAllText("$path.env")
                Sent      = @(([IO.File]::ReadAllText("$path.sent") | ConvertFrom-Json).secrets | ForEach-Object { "$($_.name)=$($_.state)" }) -join '; '
            }
        }
    }
    function Get-States { @(Get-StrongboxSentList | Sort-Object Name, State | ForEach-Object { "$($_.Name)=$($_.State)" }) -join '; ' }
    function Get-ThrownError([scriptblock] $Action) {
        try { $null = & $Action } catch { return $_ }
        throw 'Expected an error, and none was thrown.'
    }
    function Enter-Send {
        InModuleScope Strongbox { Enter-StrongboxSendLock -Project 'owner/repo' -Target 'api' }
    }
    function Exit-Send($Lock) { InModuleScope Strongbox -Parameters @{ L = $Lock } { Exit-StrongboxLock -Lock $L } }
    function Assert-NothingSent {
        @(Get-Calls) | Should -HaveCount 0
        @(Get-StrongboxSentList) | Should -HaveCount 0
    }
}

AfterAll {
    $env:STRONGBOX_HOME = $savedHome
    $env:PATH = $savedPath
    $env:CLAUDECODE = $savedClaude
    $env:STUB_LOG = $null
    $env:STUB_FAIL = $null
}

Describe 'Sending to Railway' {
    BeforeEach {
        $env:STRONGBOX_HOME = New-Folder
        $env:STUB_LOG = New-Folder
        $env:STUB_FAIL = $null
        $env:CLAUDECODE = $null
        $env:PATH = "$tools;$gitFolder"
        InModuleScope Strongbox { Initialize-StrongboxStore }
        $script:repo = New-Folder
        git init --quiet $repo
        git -C $repo remote add origin 'https://example.invalid/owner/repo.git'
        Push-Location -LiteralPath $repo

        Save 'first' 'made-up-1'
        Save 'second' 'made-up-2'
        Save 'third' 'made-up-3'
        Save 'unlisted' 'made-up-4'
        $script:declared = @(
            @{ name = 'first'; env = 'FIRST' }, @{ name = 'second'; env = 'SECOND' }
            @{ name = 'third'; env = 'THIRD' }, @{ name = 'unlisted'; env = 'UNLISTED' }
        )
        Set-ProjectFile $declared 'FIRST', 'SECOND', 'THIRD'
    }
    AfterEach { Pop-Location }

    It 'sends only the listed secrets, by stdin, to the place in the file' {
        $said = Send-StrongboxSecret -Target api
        $calls = @(Get-Calls)
        $calls | Should -HaveCount 3
        $calls.Stdin | Should -BeExactly @('made-up-1', 'made-up-2', 'made-up-3')
        $names = 'FIRST', 'SECOND', 'THIRD'
        for ($i = 0; $i -lt 3; $i++) {
            $calls[$i].Arguments | Should -BeExactly @('variable', 'set', $names[$i], '--stdin', '--skip-deploys',
                '--project', 'made-up-id', '--environment', 'production', '--service', 'the api')
            $calls[$i].Env | Should -Not -Match 'made-up-\d'
        }
        Get-States | Should -BeExactly 'first=current; second=current; third=current'
        (Get-StrongboxSentList).Place | Select-Object -Unique | Should -BeExactly 'made-up-id/production/the api'
        "$said" | Should -Match 'FIRST, SECOND, THIRD.*redeploy'
        "$said" | Should -Not -Match 'made-up-\d'
    }

    It 'passes on a value with line breaks, quotes, spaces and other alphabets unchanged' {
        $value = " two`r`nlines `"q`" 'q' %PATH% & $([char]0xE9)$([char]0x4E2D)`n"
        Save 'first' $value
        Set-ProjectFile $declared 'FIRST'
        $null = Send-StrongboxSecret -Target api
        (Get-Calls).Stdin | Should -BeExactly $value
    }

    It 'records each secret as may hold before its call, and as sent after it' {
        $null = Send-StrongboxSecret -Target api
        (Get-Calls).Sent | Should -BeExactly @('first=may-hold', 'first=sent; second=may-hold', 'first=sent; second=sent; third=may-hold')
    }

    It 'stops at a failure on the second of three and names where each stands' {
        $env:STUB_FAIL = 'SECOND'
        $Error.Clear()
        $failure = Get-ThrownError { Send-StrongboxSecret -Target api }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendFailed(,|$)'
        $failure.Exception.Message | Should -Match 'Sent: FIRST\. May have been sent: SECOND\. Not sent: THIRD\.'
        @(Get-Calls) | Should -HaveCount 2
        Get-States | Should -BeExactly 'first=current; second=may hold'
        ($Error | Out-String) + ($Error | Format-List * -Force | Out-String) | Should -Not -Match 'made-up-\d'

        $env:STUB_FAIL = $null
        $null = Send-StrongboxSecret -Target api
        Get-States | Should -BeExactly 'first=current; second=current; third=current'
    }

    It 'gives the message of a signed-out CLI with the value masked' {
        $env:STUB_FAIL = 'FIRST'
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match ([regex]::Escape('Unauthorized <[masked]>. Please login with `railway login`'))
        $message | Should -Match 'Sent: none\. May have been sent: FIRST\. Not sent: SECOND, THIRD\.'
        $message | Should -Not -Match 'made-up-\d'
    }

    It 'does not claim a variable as sent when its record cannot be saved after the call' {
        Mock -ModuleName Strongbox Save-StrongboxSent { }
        Mock -ModuleName Strongbox Save-StrongboxSent { throw 'made-up fault' } -ParameterFilter { $State -eq 'sent' }
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match 'Sent: none\. May have been sent: FIRST\. Not sent: SECOND, THIRD\..*made-up fault'
        # The record is mocked away, so there is no copy of it to read with the call.
        @(Get-ChildItem -LiteralPath $env:STUB_LOG -Filter '*.args') | Should -HaveCount 1
    }

    It 'makes no call when its record cannot be saved before it' {
        Mock -ModuleName Strongbox Save-StrongboxSent { throw 'made-up fault' } -ParameterFilter { $State -eq 'may-hold' }
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match 'Sent: none\. May have been sent: none\. Not sent: FIRST, SECOND, THIRD\.'
        @(Get-Calls) | Should -HaveCount 0
    }

    It 'sends nothing when a listed secret is absent, and names each one' {
        $more = $declared + @(@{ name = 'absent-1'; env = 'ONE' }, @{ name = 'absent-2'; env = 'TWO' })
        Set-ProjectFile $more 'FIRST', 'ONE', 'TWO'
        $failure = Get-ThrownError { Send-StrongboxSecret -Target api }
        $failure.FullyQualifiedErrorId | Should -Match '^GetSecretNotFound(,|$)'
        foreach ($name in 'absent-1', 'absent-2') { $failure.Exception.Message | Should -Match $name }
        Assert-NothingSent
    }

    It 'sends nothing when a later secret cannot be read' {
        $path = InModuleScope Strongbox { Get-StrongboxRecordPath -Name 'third' -StoreHome (Get-StrongboxHome) }
        [IO.File]::WriteAllText($path, '{')
        (Get-ThrownError { Send-StrongboxSecret -Target api }).FullyQualifiedErrorId | Should -Match '^StrongboxRecordDamaged(,|$)'
        Assert-NothingSent
    }

    It 'sends nothing when the CLI is not installed' {
        $env:PATH = $gitFolder
        Get-ThrownError { Send-StrongboxSecret -Target api } | Should -Match 'npm install -g @railway/cli'
        Assert-NothingSent
    }

    It 'leaves out an optional secret that is absent, and says so' {
        Set-ProjectFile ($declared + @(@{ name = 'absent'; env = 'MAYBE'; optional = $true })) 'MAYBE', 'FIRST'
        "$(Send-StrongboxSecret -Target api)" | Should -Match 'MAYBE'
        (Get-Calls).Stdin | Should -BeExactly 'made-up-1'
        Get-States | Should -BeExactly 'first=current'
    }

    It 'records a secret under two names as sent only once both are set' {
        # The second name spells out the project, and both lead to one record.
        Save 'shared::owner/repo' 'made-up-5'
        Set-ProjectFile ($declared + @(@{ name = 'shared'; env = 'ONE' }, @{ name = 'SHARED::owner/repo'; env = 'TWO' })) 'ONE', 'FIRST', 'TWO'
        $env:STUB_FAIL = 'TWO'
        $message = (Get-ThrownError { Send-StrongboxSecret -Target api }).Exception.Message
        $message | Should -Match 'Sent: ONE, FIRST\. May have been sent: TWO\. Not sent: none\.'
        Get-States | Should -BeExactly 'first=current; shared::owner/repo=may hold'

        $env:STUB_FAIL = $null
        $null = Send-StrongboxSecret -Target api
        Get-States | Should -BeExactly 'first=current; shared::owner/repo=current'
        (Get-Calls).Sent[-1] | Should -BeExactly 'first=sent; shared::owner/repo=may-hold'
    }

    It 'sends the project''s secret where a global one has the same name' {
        Save 'first::owner/repo' 'made-up-6'
        Set-ProjectFile $declared 'FIRST'
        $null = Send-StrongboxSecret -Target api
        (Get-Calls).Stdin | Should -BeExactly 'made-up-6'
        Get-States | Should -BeExactly 'first::owner/repo=current'
    }

    It 'is refused while another send to the target runs, and changes nothing' {
        $lock = Enter-Send
        try { $failure = Get-ThrownError { Send-StrongboxSecret -Target API } } finally { Exit-Send $lock }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxSendRunning(,|$)'
        Assert-NothingSent
    }

    It 'holds the target for the whole send, and gives it back after <Case>' -ForEach @(
        @{ Case = 'success'; Fail = $null }
        @{ Case = 'a failure'; Fail = 'SECOND' }
    ) {
        $env:STUB_FAIL = $Fail
        $script:refused = [Collections.Generic.List[string]]::new()
        Mock -ModuleName Strongbox Save-StrongboxSent {
            $script:refused.Add((Get-ThrownError { Enter-Send }).FullyQualifiedErrorId)
        }
        try { $null = Send-StrongboxSecret -Target api } catch { }
        $refused | Should -HaveCount ($Fail ? 3 : 6)
        $refused | Should -Match '^StrongboxSendRunning(,|$)'
        Exit-Send (Enter-Send)
    }

    It 'sends nothing for a target that lists nothing' {
        Set-ProjectFile $declared @()
        "$(Send-StrongboxSecret -Target api)" | Should -Match 'Nothing was sent'
        Assert-NothingSent
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a target the file does not have'; Target = 'other'; Says = "no target 'other'" }
        @{ Case = 'no target'; Target = ''; Says = 'name a target' }
        @{ Case = 'a run target'; Target = 'pod'; Says = 'strongbox run' }
    ) {
        $failure = Get-ThrownError { Send-StrongboxSecret -Target $Target }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxTargetRefused(,|$)'
        $failure.Exception.Message | Should -Match $Says
        Assert-NothingSent
    }

    It 'refuses a folder that a link takes into another repo' {
        $other = New-Folder
        git init --quiet $other
        git -C $other remote add origin 'https://example.invalid/owner/other.git'
        Save 'first::owner/other' 'made-up-7'
        $inside = (New-Item -ItemType Directory -Path (Join-Path $other 'inside')).FullName
        $link = Join-Path $repo 'link'
        $null = New-Item -ItemType Junction -Path $link -Target $inside
        Push-Location -LiteralPath $link
        try { $failure = Get-ThrownError { Send-StrongboxSecret -Target api } } finally { Pop-Location; [IO.Directory]::Delete($link) }
        $failure.FullyQualifiedErrorId | Should -Match '^StrongboxTargetRefused(,|$)'
        $failure.Exception.Message | Should -Match 'a link into another repo'
        Assert-NothingSent
    }

    It 'refuses a folder without a project file' {
        [IO.File]::Delete((Join-Path $repo 'strongbox.json'))
        Get-ThrownError { Send-StrongboxSecret -Target api } | Should -Match 'no strongbox.json'
        Assert-NothingSent
    }
}
