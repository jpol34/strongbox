Describe 'Fails on purpose' {
    It 'writes to the real folder' {
        New-Item -ItemType Directory -Path (Join-Path $HOME '.strongbox') -Force | Out-Null
    }
    It 'fails' { 1 | Should -Be 2 }
}
