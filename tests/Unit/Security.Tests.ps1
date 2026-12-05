BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../ArgosCCF.psd1') -Force
    $logDir = Get-CCFPath -Target 'Logs'
    $moduleRoot = Get-CCFPath -Target 'Root'
}

AfterAll {
    Get-Module ArgosCCF | Remove-Module -Force
}

Describe 'Log file names' {
    It 'refuses a -Category that would leave the Logs folder' -Tag 'Slow', 'Disk' {
        { Write-CCFLog -Message 'x' -Category '..\..\escape' 6>$null } | Should -Throw
        Join-Path $logDir '..\..\escape.log' | Should -Not -Exist
    }

    It 'refuses a -FileName that is a path' -Tag 'Slow', 'Disk' {
        { Initialize-CCFLogger -FileName '..\outside.log' } | Should -Throw
        { Initialize-CCFLogger -FileName 'C:\Windows\Temp\x.log' } | Should -Throw
    }

    It 'accepts plain names' -Tag 'Slow', 'Disk' {
        { Initialize-CCFLogger -FileName 'Plain_Name-1.log' } | Should -Not -Throw
        { Write-CCFLog -Message 'ok' -Category 'Custom_Cat-1' 6>$null } | Should -Not -Throw
        Join-Path $logDir 'CCF_Custom_Cat-1.log' | Should -Exist
        Remove-Item (Join-Path $logDir 'CCF_Custom_Cat-1.log') -ErrorAction SilentlyContinue
    }
}

Describe 'Log forging' {
    BeforeAll {
        Mock -ModuleName ArgosCCF Write-Host { }
        $category = 'Forge' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        $file = Join-Path $logDir "CCF_$category.log"
    }
    AfterAll {
        Remove-Item $file -ErrorAction SilentlyContinue
    }

    It 'writes a message with line breaks as a single line' -Tag 'Slow', 'Disk' {
        # Short messages go through redaction first, which joins words with spaces; longer
        # ones keep their line breaks as the literal text \n. Either way the entry is one line.
        Write-CCFLog -Message "real`n[2026-01-01T00:00:00.000Z] [INFO] [System] forged" -Category $category
        $lines = @(Get-Content $file)
        $lines.Count | Should -Be 1
        $lines[0] | Should -Match 'real.+forged$'
    }

    It 'escapes line breaks in long messages' -Tag 'Slow', 'Disk' {
        Remove-Item $file -ErrorAction SilentlyContinue
        Write-CCFLog -Message (('x' * 2100) + "`nforged line") -Category $category
        $lines = @(Get-Content $file)
        $lines.Count | Should -Be 1
        $lines[0] | Should -Match 'x\\nforged line$'
    }

    It 'removes ANSI escape sequences from the console output' -Tag 'Slow', 'Disk' {
        Write-CCFLog -Message "status $([char]27)[8mhidden$([char]27)[0m" -Category $category
        Should -Invoke -ModuleName ArgosCCF Write-Host -ParameterFilter { $Object -notmatch "\x1B" -and $Object -match 'status hidden' }
    }
}

Describe 'Redaction' {
    It 'redacts secrets in nested string values' -Tag 'CrossPlatform' {
        $result = Protect-CCFSensitiveData -InputData @{ Note = 'login with password=hunter2!' }
        $result.Note | Should -Match 'password=\[REDACTED\]'
        $result.Note | Should -Not -Match 'hunter2'
    }

    It 'does not treat ordinary words as secrets' -Tag 'CrossPlatform' {
        Test-CCFEntropyContent -String 'configurationmanagement' | Should -BeFalse
    }

    It 'flags mixed-character tokens as secrets' -Tag 'CrossPlatform' {
        Test-CCFEntropyContent -String 'ghp_Ab12Cd34Ef56Gh78Ij90' | Should -BeTrue
    }
}
