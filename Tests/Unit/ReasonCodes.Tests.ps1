BeforeAll {
    $script:manifest = Join-Path $PSScriptRoot '../../ArgosCCF.psd1'
    Import-Module $script:manifest -Force
    Mock -ModuleName ArgosCCF Write-Host { }

    function New-CodedLog([string]$Name, [int]$Count = 3, [string]$ChainId = '') {
        $folder = Join-Path $TestDrive $Name
        if ($ChainId) { Initialize-CCFLogger -Path $folder -Chain Audit -ChainId $ChainId }
        else { Initialize-CCFLogger -Path $folder -Chain Audit }
        for ($i = 1; $i -le $Count; $i++) { Write-CCFAuditRecord -Action "Change$i" -User 'tester' -Resource "item$i" }
        return Join-Path $folder 'CCF_Audit.log'
    }
}

AfterAll {
    InModuleScope ArgosCCF {
        $script:CCFPaths.LogsPathOverride = $null
        $script:CCFLog.CurrentLogFile = $null
        $script:CCFChain.Categories = @()
        $script:CCFChain.Id = ''
        $script:CCFLog.Strict = $false
        $script:CCFChain.AnchorFailures = 0
        $script:CCFLog.JsonOutput = $false
        $script:CCFLog.MaxLogSizeMB = 10
        $script:CCFLog.MaxLogRolling = 5
    }
}

Describe 'Verification reason codes' {
    It 'has no code and no data when the chain is valid' -Tag 'CrossPlatform' {
        $log = New-CodedLog 'valid'
        $r = Test-CCFLogChain -Path $log
        $r.Valid | Should -BeTrue
        $r.ReasonCode | Should -BeNullOrEmpty
        $r.ReasonData | Should -BeNullOrEmpty
    }

    It 'reports HashMismatch with the line and both hashes' -Tag 'CrossPlatform' {
        $log = New-CodedLog 'mismatch'
        $lines = @(Get-Content $log)
        $lines[1] = $lines[1].Replace('Change2', 'Change9')
        Set-Content -Path $log -Value $lines

        $r = Test-CCFLogChain -Path $log
        $r.ReasonCode | Should -Be 'HashMismatch'
        $r.Reason | Should -Match 'hash does not match'
        $r.ReasonData.File | Should -Be $log
        $r.ReasonData.Line | Should -Be 2
        $r.ReasonData.StoredHash | Should -Not -Be $r.ReasonData.ComputedHash
        $r.ReasonData.StoredHash | Should -Match '^[0-9a-f]{64}$'
    }

    It 'reports LineWithoutHash for a line added without a hash' -Tag 'CrossPlatform' {
        $log = New-CodedLog 'nohash'
        Add-Content -Path $log -Value '[2026-01-01T00:00:00.000Z] [INFO] [Audit] added by hand'

        $r = Test-CCFLogChain -Path $log
        $r.ReasonCode | Should -Be 'LineWithoutHash'
        $r.ReasonData.Line | Should -Be 4
    }

    It 'reports MissingAnchoredHash with the hash that is no longer in the log' -Tag 'CrossPlatform' {
        $log = New-CodedLog 'missing'
        $head = Get-CCFLogChainHead -Path $log
        $lines = @(Get-Content $log | Select-Object -SkipLast 1)
        Set-Content -Path $log -Value $lines

        $r = Test-CCFLogChain -Path $log -ExpectedLastHash $head
        $r.ReasonCode | Should -Be 'MissingAnchoredHash'
        @($r.ReasonData.MissingHashes) | Should -Contain $head
    }

    It 'reports ChainIdMismatch when a line carries another identifier' -Tag 'CrossPlatform' {
        $log = New-CodedLog 'otherid' 2 -ChainId 'beta'

        $r = Test-CCFLogChain -Path $log -ChainId 'alpha'
        $r.ReasonCode | Should -Be 'ChainIdMismatch'
        $r.ReasonData.ExpectedChainId | Should -Be 'alpha'
        $r.ReasonData.FoundChainId | Should -Be 'beta'
    }

    It 'reports ChainIdMissing when no line carries the expected identifier' -Tag 'CrossPlatform' {
        $log = New-CodedLog 'noid' 2

        $r = Test-CCFLogChain -Path $log -ChainId 'alpha'
        $r.ReasonCode | Should -Be 'ChainIdMissing'
        $r.ReasonData.ExpectedChainId | Should -Be 'alpha'
    }

    It 'reports ClockBackwards as structured data without making the log invalid' -Tag 'CrossPlatform' {
        $log = Join-Path $TestDrive 'clock' 'CCF_Audit.log'
        InModuleScope ArgosCCF -Parameters @{ Log = $log } {
            param($Log)
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Log))
            # Two chained lines written in order, the second one stamped an hour earlier than the first.
            $null = Add-CCFLogText -Path $Log -Text "[2026-01-01T10:00:00.000Z] [INFO] [Audit] later`n" -Chain
            $null = Add-CCFLogText -Path $Log -Text "[2026-01-01T09:00:00.000Z] [INFO] [Audit] earlier`n" -Chain
        }

        $r = Test-CCFLogChain -Path $log
        $r.Valid | Should -BeTrue
        $r.ClockWarningData.Count | Should -Be 1
        $r.ClockWarningData[0].Code | Should -Be 'ClockBackwards'
        $r.ClockWarningData[0].Line | Should -Be 2
        $r.ClockWarningData[0].Seconds | Should -BeGreaterThan 3000
    }

    It 'reports FolderChanged with the folders that changed' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'report-a'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'one'
        $folderLog = Join-Path $TestDrive 'folders-a.log'
        $null = Add-CCFFolderHash -Folder $folder -LogPath $folderLog

        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'two'
        $r = Test-CCFFolderChain -LogPath $folderLog
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'FolderChanged'
        @($r.ReasonData.Paths) | Should -Contain $folder
    }

    It 'reports FolderDeletedEarly for a folder deleted before KeepDays' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'report-b'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'one'
        $folderLog = Join-Path $TestDrive 'folders-b.log'
        $null = Add-CCFFolderHash -Folder $folder -LogPath $folderLog

        Remove-Item -LiteralPath $folder -Recurse -Force
        $r = Test-CCFFolderChain -LogPath $folderLog -KeepDays 30
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'FolderDeletedEarly'
        $r.ReasonData.KeepDays | Should -Be 30
    }
}
