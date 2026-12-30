Describe 'Script file encoding' {
    # Windows PowerShell 5.1 reads a script without a BOM as ANSI. The UTF-8 bytes
    # of an em dash or arrow then contain a curly quote, which ends the string.
    It '<_> has a UTF-8 BOM' -ForEach @(
        Get-ChildItem -Path (Split-Path $PSScriptRoot) -Recurse -File -Include '*.ps1', '*.psm1', '*.psd1' |
            ForEach-Object { $_.FullName }
    ) {
        $bytes = [System.IO.File]::ReadAllBytes($_)
        ($bytes[0..2] -join ',') | Should -Be '239,187,191'
    }
}
