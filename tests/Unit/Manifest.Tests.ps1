BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    # PowerShell files with non-ASCII content must carry a UTF-8 BOM, the convention of this repository.
    $script:nonAsciiFiles = Get-ChildItem -Path $repoRoot -Recurse -Include '*.ps1', '*.psm1', '*.psd1' |
        Where-Object { $_.FullName -notmatch '[\\/](\.git|output)[\\/]' } |
        Where-Object { [IO.File]::ReadAllBytes($_.FullName) | Where-Object { $_ -gt 127 } | Select-Object -First 1 } |
        ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($repoRoot.Length + 1) } }
}

BeforeAll {
    $manifestPath = Join-Path $PSScriptRoot '../../ArgosCCF.psd1'
    $manifest = Import-PowerShellDataFile -Path $manifestPath
    $module = Import-Module $manifestPath -Force -PassThru
}

Describe 'ArgosCCF manifest' {
    It 'does not leave helper modules in the session' -Tag 'CrossPlatform' {
        Get-Module -Name Logging, Configuration, Plugins, Execution | Should -BeNullOrEmpty
    }

    It 'reports a healthy installation' -Tag 'CrossPlatform' {
        (Test-CCFHealth).Status | Should -Be 'OK'
    }
}

Describe 'Source file encoding' {
    It '<Name> has a UTF-8 BOM' -ForEach $nonAsciiFiles -Tag 'CrossPlatform' {
        $bytes = [IO.File]::ReadAllBytes($Path)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue
    }
}
