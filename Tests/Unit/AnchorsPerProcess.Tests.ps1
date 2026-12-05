BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../ArgosCCF.psd1') -Force
    Mock -ModuleName ArgosCCF Write-Host { }
    Set-CCFAnchorStore -Store Memory -Clear
}

AfterAll {
    Register-CCFChainAnchor
    Set-CCFAnchorStore -Store EventLog
    InModuleScope ArgosCCF {
        $script:CCFPaths.LogsPathOverride = $null; $script:CCFLog.CurrentLogFile = $null; $script:CCFChain.Categories = @(); $script:CCFChain.Id = ''
        $script:CCFChain.Signer = $null; $script:CCFChain.AnchorFailures = 0
    }
}

Describe 'Anchors that need no registration in the process' {
    BeforeEach {
        Set-CCFAnchorStore -Store Memory -Clear
        Register-CCFChainAnchor
    }

    It 'anchors every chained line when the logger is started with an event log source, in one line' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'started'
        Initialize-CCFLogger -Path $folder -Chain Audit -AnchorEventLogSource 'ArgosTest' -AnchorEventId 1200
        Write-CCFAuditRecord -Action 'Create' -User 'tester' -Resource 'one'
        Write-CCFAuditRecord -Action 'Update' -User 'tester' -Resource 'two'

        $log = Join-Path $folder 'CCF_Audit.log'
        $anchors = @(Get-CCFChainAnchor -EventLogSource 'ArgosTest' -EventId 1200 -Path $log)
        $anchors.Count | Should -Be 2
        $anchors[-1].Hash | Should -Be (Get-CCFLogChainHead -Path $log)
        $anchors[-1].Category | Should -Be 'Audit'
    }

    It 'does not anchor when the logger is started without an event log source' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'plainstart'
        Initialize-CCFLogger -Path $folder -Chain Audit
        Write-CCFAuditRecord -Action 'Create' -User 'tester' -Resource 'one'

        @(Get-CCFChainAnchor -EventLogSource 'ArgosTest' -EventId 1200 -Path (Join-Path $folder 'CCF_Audit.log')).Count | Should -Be 0
    }

    It 'anchors the head of a folder chain in the same call, and returns the head' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'report-1'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'one'
        $folderLog = Join-Path $TestDrive 'folders-1.log'

        $result = Add-CCFFolderHash -Folder $folder -LogPath $folderLog -AnchorEventLogSource 'ArgosTest' -AnchorEventId 1201

        $result.Head | Should -Match '^[0-9a-f]{64}$'
        $result.Anchored | Should -BeTrue
        $anchor = @(Get-CCFChainAnchor -EventLogSource 'ArgosTest' -EventId 1201 -Path $folderLog)
        $anchor.Count | Should -Be 1
        $anchor[0].Hash | Should -Be $result.Head
        $anchor[0].Category | Should -Be 'Folders'
    }

    It 'returns the head of a folder chain without an anchor when no source is given' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'report-2'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder 'data.txt') -Value 'one'

        $result = Add-CCFFolderHash -Folder $folder -LogPath (Join-Path $TestDrive 'folders-2.log')

        $result.Head | Should -Match '^[0-9a-f]{64}$'
        $result.Anchored | Should -BeNullOrEmpty
        @(Get-CCFChainAnchor -EventLogSource 'ArgosTest' -EventId 1100 -Path (Join-Path $TestDrive 'folders-2.log')).Count | Should -Be 0
    }

    It 'anchors the current heads with Save-CCFChainAnchor and an event log source, with no registration' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'saved'
        Initialize-CCFLogger -Path $folder -Chain Audit
        Write-CCFAuditRecord -Action 'Create' -User 'tester' -Resource 'one'
        Register-CCFChainAnchor

        $saved = @(Save-CCFChainAnchor -Category 'Audit' -EventLogSource 'ArgosTest' -EventId 1202)

        $saved.Count | Should -Be 1
        $log = Join-Path $folder 'CCF_Audit.log'
        $anchor = @(Get-CCFChainAnchor -EventLogSource 'ArgosTest' -EventId 1202 -Path $log)
        $anchor.Count | Should -Be 1
        $anchor[0].Hash | Should -Be (Get-CCFLogChainHead -Path $log)
    }
}
