#Requires -Version 7.0
#Requires -Modules Pester

BeforeAll {
    # Only this file, without the module, because a script outside the module loads it this way too.
    . (Join-Path $PSScriptRoot '..' 'Strongbox' 'Private' 'Notice.ps1')

    function Get-ChildStart {
        param([string] $Code)
        $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', $Code) { $start.ArgumentList.Add($argument) }
        $start.CreateNoWindow = $true
        $start
    }
}

Describe 'Show-StrongboxNotification on Windows' {
    BeforeEach {
        if (-not $IsWindows) {
            Set-ItResult -Skipped -Because 'only Windows has these notifications'
        }
        $calls = [Collections.Generic.List[object]]::new()
        Mock Invoke-StrongboxToast { $calls.Add($Start) }
    }

    It 'hands over <Case> unchanged' -ForEach @(
        @{ Case = 'a plain text'; Text = 'backup: the newest backup is four days old.' }
        @{ Case = 'markup and quotes'; Text = '<text>a & b</text> "c" ''d'' &amp; ]]> $(1+1) %PATH% `n' }
        @{ Case = 'other scripts'; Text = "Gr$([char]0xFC)n $([char]0x65E5)$([char]0x672C) $([char]::ConvertFromUtf32(0x1F511))" }
        @{ Case = 'several lines'; Text = "backup: old`r`nsync: stopped`nclock:`toff" }
    ) {
        Show-StrongboxNotification -Text $Text
        $calls | Should -HaveCount 1
        $toast = [Xml.XmlDocument]::new()
        $toast.LoadXml($calls[0].Environment['STRONGBOX_TOAST'])
        $shown = @($toast.SelectNodes('/toast/visual/binding/text'))
        $shown | Should -HaveCount 2
        $shown[0].InnerText | Should -BeExactly 'Strongbox'
        $shown[1].InnerText | Should -BeExactly $Text
    }

    It 'opens no window and puts the text in no argument' {
        Show-StrongboxNotification -Text 'made-up text'
        $calls[0].CreateNoWindow | Should -BeTrue
        $calls[0].UseShellExecute | Should -BeFalse
        $calls[0].ArgumentList -join ' ' | Should -Not -Match 'made-up text'
    }

    It 'returns nothing' {
        Show-StrongboxNotification -Text 'made-up text' | Should -BeNullOrEmpty
    }
}

Describe 'A notification that cannot be shown' {
    It 'throws when Windows refuses it' {
        if (-not $IsWindows) {
            Set-ItResult -Skipped -Because 'only Windows has these notifications'
        }
        # Windows takes no control character in the text, so nothing appears on the screen.
        { Show-StrongboxNotification -Text "made-up$([char]1)" } |
            Should -Throw 'The notification could not be shown.' -ErrorId 'StrongboxNotificationFailed'
    }

    It 'throws when the program ends with <Code>' -ForEach @(
        @{ Code = 1; Message = 'The notification could not be shown.' }
        @{ Code = 3; Message = '*switched off*' }
    ) {
        { Invoke-StrongboxToast -Start (Get-ChildStart "exit $Code") } |
            Should -Throw $Message -ErrorId 'StrongboxNotificationFailed'
    }

    It 'throws when the program hangs, and stops it' {
        $file = Join-Path $TestDrive 'started.txt'
        $start = Get-ChildStart 'Set-Content -LiteralPath $env:STARTED_FILE -Value $PID; Start-Sleep -Seconds 600'
        $start.Environment['STARTED_FILE'] = $file
        { Invoke-StrongboxToast -Start $start -Milliseconds 20000 } |
            Should -Throw 'The notification could not be shown.' -ErrorId 'StrongboxNotificationFailed'
        $file | Should -Exist
        Get-Process -Id ([int](Get-Content -LiteralPath $file)) -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'throws when the program cannot start' {
        $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $TestDrive 'missing.exe'))
        { Invoke-StrongboxToast -Start $start } | Should -Throw -ErrorId 'StrongboxNotificationFailed'
    }

    It 'does not throw when the program ends well' {
        { Invoke-StrongboxToast -Start (Get-ChildStart 'exit 0') } | Should -Not -Throw
    }
}

Describe 'Show-StrongboxNotification on Linux' {
    It 'writes the text to stderr' {
        if (-not $IsLinux) {
            Set-ItResult -Skipped -Because 'Windows shows a notification'
        }
        Mock Invoke-StrongboxToast { throw 'There is no notification here.' }
        $text = 'backup: <old> & "late"'
        $usual = [Console]::Error
        $written = [IO.StringWriter]::new()
        try {
            [Console]::SetError($written)
            Show-StrongboxNotification -Text $text | Should -BeNullOrEmpty
        } finally { [Console]::SetError($usual) }
        $written.ToString() | Should -BeExactly "$text$([Environment]::NewLine)"
    }
}
