BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../ArgosCCF.psd1') -Force
    Mock -ModuleName ArgosCCF Write-Host { }

    function ConvertTo-TestStamp([datetime]$Time) { $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }

    # A folder record as Add-CCFFolderHash writes it, with the times chosen by the test.
    function New-TestFolderLine([datetime]$Time, [string]$Hash, [string]$Path, [datetime]$Created) {
        $line = "[$(ConvertTo-TestStamp $Time)] [INFO] [Folders] [FOLDER] $Hash files=1 $Path"
        if ($Created) { $line += " #created=$(ConvertTo-TestStamp $Created)" }
        return $line
    }

    function Add-TestFolderLine([string]$LogPath, [string]$Line) {
        InModuleScope ArgosCCF -Parameters @{ L = $Line; P = $LogPath } {
            param($L, $P)
            $null = Add-CCFLogText -Path $P -Text ($L + [Environment]::NewLine) -Chain
        }
    }

    # A report folder that was recorded 200 days ago and again now, then deleted: the case KeepFrom decides.
    function New-RecordedThenDeleted([string]$Name, [datetime]$Created, [bool]$RecordedAgain = $true) {
        $folder = Join-Path $TestDrive $Name
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'one'
        $hash = (Get-CCFFolderHash -Path $folder).Hash
        $log = Join-Path $TestDrive "$Name.log"
        $old = [datetime]::UtcNow.AddDays(-200)
        Add-TestFolderLine $log (New-TestFolderLine -Time $old -Hash $hash -Path $folder -Created $Created)
        if ($RecordedAgain) { Add-TestFolderLine $log (New-TestFolderLine -Time ([datetime]::UtcNow) -Hash $hash -Path $folder -Created $Created) }
        Remove-Item -LiteralPath $folder -Recurse -Force
        return $log
    }
}

Describe 'Folder chain: what -KeepDays counts from' {
    It 'writes the creation time of a folder into its record' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'written'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'one'
        $log = Join-Path $TestDrive 'written.log'

        $result = Add-CCFFolderHash -Folder $folder -LogPath $log

        $result.Head | Should -Match '^[0-9a-f]{64}$'
        (Get-Content -LiteralPath $log -Raw) | Should -Match ' #created=\d{4}-\d{2}-\d{2}T[0-9:.]+Z'
        (Test-CCFFolderChain -LogPath $log).Valid | Should -BeTrue
    }

    It 'by default counts from the last record, so a folder recorded again and then deleted early is reported' -Tag 'CrossPlatform' {
        $log = New-RecordedThenDeleted 'lastrecord' ([datetime]::UtcNow.AddDays(-200))
        $r = Test-CCFFolderChain -LogPath $log -KeepDays 180
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'FolderDeletedEarly'
        $r.ReasonData.KeepFrom | Should -Be 'LastRecord'
    }

    It 'with KeepFrom Created, counts from the creation time recorded with the folder' -Tag 'CrossPlatform' {
        $log = New-RecordedThenDeleted 'created' ([datetime]::UtcNow.AddDays(-200))
        $r = Test-CCFFolderChain -LogPath $log -KeepDays 180 -KeepFrom Created
        $r.Valid | Should -BeTrue
        $r.DeletedEarly.Count | Should -Be 0
        $r.Missing.Count | Should -Be 1
    }

    It 'with KeepFrom FirstRecord, counts from the first record' -Tag 'CrossPlatform' {
        $log = New-RecordedThenDeleted 'first' ([datetime]::UtcNow.AddDays(-5))
        (Test-CCFFolderChain -LogPath $log -KeepDays 180 -KeepFrom FirstRecord).Valid | Should -BeTrue
        (Test-CCFFolderChain -LogPath $log -KeepDays 180).Valid | Should -BeFalse
    }

    It 'still reports a folder deleted before KeepDays from its creation time' -Tag 'CrossPlatform' {
        $log = New-RecordedThenDeleted 'young' ([datetime]::UtcNow.AddDays(-10))
        $r = Test-CCFFolderChain -LogPath $log -KeepDays 180 -KeepFrom Created
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'FolderDeletedEarly'
    }

    It 'falls back to the first record for records written before the creation time was kept' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'legacy'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'one'
        $hash = (Get-CCFFolderHash -Path $folder).Hash
        $log = Join-Path $TestDrive 'legacy.log'
        Add-TestFolderLine $log (New-TestFolderLine -Time ([datetime]::UtcNow.AddDays(-200)) -Hash $hash -Path $folder)
        Add-TestFolderLine $log (New-TestFolderLine -Time ([datetime]::UtcNow) -Hash $hash -Path $folder)
        Remove-Item -LiteralPath $folder -Recurse -Force

        (Test-CCFFolderChain -LogPath $log -KeepDays 180 -KeepFrom Created).Valid | Should -BeTrue
    }

    It 'rejects an unknown KeepFrom' -Tag 'CrossPlatform' {
        { Test-CCFFolderChain -LogPath (Join-Path $TestDrive 'none.log') -KeepDays 10 -KeepFrom Yesterday } | Should -Throw
    }
}
