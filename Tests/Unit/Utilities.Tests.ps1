BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../ArgosCCF.psd1') -Force
}

Describe 'ConvertTo-CCFSafeText' {
    It 'turns control characters, escape sequences and line breaks into single spaces' -Tag 'CrossPlatform' {
        ConvertTo-CCFSafeText -Text "first`tline`r`n`e[31mred" | Should -Be 'first line [31mred'
    }

    It 'collapses runs of spaces and trims the ends' -Tag 'CrossPlatform' {
        ConvertTo-CCFSafeText -Text '   a     b   ' | Should -Be 'a b'
    }

    It 'returns an empty string for null and empty input' -Tag 'CrossPlatform' {
        ConvertTo-CCFSafeText -Text $null | Should -Be ''
        ConvertTo-CCFSafeText -Text '' | Should -Be ''
    }

    It 'keeps text up to MaxLength unchanged' -Tag 'CrossPlatform' {
        ConvertTo-CCFSafeText -Text ('x' * 120) | Should -Be ('x' * 120)
    }

    It 'cuts longer text and ends it with an ellipsis within MaxLength' -Tag 'CrossPlatform' {
        $result = ConvertTo-CCFSafeText -Text ('x' * 200) -MaxLength 10
        $result | Should -Be ('x' * 9 + '…')
        $result.Length | Should -Be 10
    }

    It 'does not leave a space before the ellipsis' -Tag 'CrossPlatform' {
        ConvertTo-CCFSafeText -Text 'abcdef ghij' -MaxLength 8 | Should -Be 'abcdef…'
    }

    It 'rejects a MaxLength of zero' -Tag 'CrossPlatform' {
        { ConvertTo-CCFSafeText -Text 'a' -MaxLength 0 } | Should -Throw
    }
}

Describe 'Read-CCFWinEvent' {
    It 'returns the events Get-WinEvent finds, with the query and MaxEvents passed on' -Tag 'EventLog' {
        Mock -ModuleName ArgosCCF Get-WinEvent { [pscustomobject]@{ Id = 1 }; [pscustomobject]@{ Id = 2 } }

        $events = @(Read-CCFWinEvent -LogName 'Application' -FilterXPath '*[System[EventID=1]]' -MaxEvents 5)

        $events.Count | Should -Be 2
        Should -Invoke -ModuleName ArgosCCF Get-WinEvent -Times 1 -ParameterFilter {
            $LogName -eq 'Application' -and $FilterXPath -eq '*[System[EventID=1]]' -and $MaxEvents -eq 5
        }
    }

    It 'passes a FilterHashtable through unchanged' -Tag 'EventLog' {
        Mock -ModuleName ArgosCCF Get-WinEvent { [pscustomobject]@{ Id = 7036 } }

        $null = Read-CCFWinEvent -FilterHashtable @{ LogName = 'System'; Id = 7036 }

        Should -Invoke -ModuleName ArgosCCF Get-WinEvent -Times 1 -ParameterFilter {
            $FilterHashtable.LogName -eq 'System' -and $FilterHashtable.Id -eq 7036 -and $null -eq $LogName
        }
    }

    It 'returns an empty list when no events match' -Tag 'EventLog' {
        Mock -ModuleName ArgosCCF Get-WinEvent {
            throw [System.Management.Automation.ErrorRecord]::new(
                [System.Exception]::new('No events were found that match the specified selection criteria.'),
                'NoMatchingEventsFound,Microsoft.PowerShell.Commands.GetWinEventCommand',
                [System.Management.Automation.ErrorCategory]::ObjectNotFound, $null)
        }

        @(Read-CCFWinEvent -LogName 'Application').Count | Should -Be 0
    }

    It 'throws other errors instead of hiding them' -Tag 'EventLog' {
        Mock -ModuleName ArgosCCF Get-WinEvent {
            throw [System.Management.Automation.ErrorRecord]::new(
                [System.UnauthorizedAccessException]::new('Access is denied.'),
                'UnauthorizedAccessException,Microsoft.PowerShell.Commands.GetWinEventCommand',
                [System.Management.Automation.ErrorCategory]::PermissionDenied, $null)
        }

        { Read-CCFWinEvent -LogName 'Security' } | Should -Throw
    }
}

Describe 'Update-CCFInventory' {
    BeforeAll {
        $start = [datetime]'2026-01-01T10:00:00'
        $day = [datetime]'2026-01-02T10:00:00'
    }

    It 'adds every item on the first run and records when it was first seen' -Tag 'CrossPlatform' {
        $result = Update-CCFInventory -Present @(@{ Name = 'disk0'; Size = 100 }, @{ Name = 'disk1'; Size = 200 }) -Key Name -Now $start

        $result.Added.Count | Should -Be 2
        $result.Removed.Count | Should -Be 0
        $result.Known.Count | Should -Be 2
        $result.Known[0].present | Should -BeTrue
        $result.Known[0].firstSeen | Should -Be $start
        $result.Known[0].lastSeen | Should -Be $start
    }

    It 'reports items that disappeared and keeps them as absent in Known' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0' }, @{ Name = 'disk1' }) -Key Name -Now $start
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0' }) -Key Name -Now $day

        $second.Removed.Name | Should -Be 'disk1'
        $second.Removed[0].present | Should -BeFalse
        $absent = $second.Known | Where-Object Name -eq 'disk1'
        $absent.present | Should -BeFalse
        $absent.lastSeen | Should -Be $start
    }

    It 'reports new items as added in a later run, and keeps the first-seen date of the old ones' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0' }) -Key Name -Now $start
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0' }, @{ Name = 'disk2' }) -Key Name -Now $day

        $second.Added.Name | Should -Be 'disk2'
        $kept = $second.Known | Where-Object Name -eq 'disk0'
        $kept.firstSeen | Should -Be $start
        $kept.lastSeen | Should -Be $day
    }

    It 'reports known items that come back as returned' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0' }, @{ Name = 'disk1' }) -Key Name -Now $start
        $gone = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0' }) -Key Name -Now $day
        $back = Update-CCFInventory -Known $gone.Known -Present @(@{ Name = 'disk0' }, @{ Name = 'disk1' }) -Key Name -Now $day.AddDays(1)

        $back.Returned.Name | Should -Be 'disk1'
        $back.Returned[0].present | Should -BeTrue
        $back.Returned[0].firstSeen | Should -Be $start
        $back.Added.Count | Should -Be 0
    }

    It 'reports items that stay but change a property, and names the properties' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0'; Size = 100; Model = 'A' }) -Key Name -Now $start
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0'; Size = 200; Model = 'A' }) -Key Name -Now $day

        $second.Changed.Count | Should -Be 1
        $second.Changed[0].Key | Should -Be 'disk0'
        $second.Changed[0].Properties | Should -Be @('Size')
        $second.Known[0].Size | Should -Be 200
    }

    It 'reports a property that was added or removed as a change' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0'; Size = 100 }) -Key Name -Now $start
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0'; Model = 'B' }) -Key Name -Now $day

        ($second.Changed[0].Properties | Sort-Object) | Should -Be @('Model', 'Size')
    }

    It 'reports nothing as changed when nothing differs' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0'; Size = 100 }) -Key Name -Now $start
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0'; Size = 100 }) -Key Name -Now $day

        $second.Changed.Count | Should -Be 0
        $second.Added.Count | Should -Be 0
        $second.Removed.Count | Should -Be 0
    }

    It 'drops absent items that have been gone longer than ForgetDays' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'old' }, @{ Name = 'disk0' }) -Key Name -Now $start
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0' }) -Key Name -Now $day -ForgetDays 30
        $third = Update-CCFInventory -Known $second.Known -Present @(@{ Name = 'disk0' }) -Key Name -Now $start.AddDays(31) -ForgetDays 30

        $second.Known.Name | Should -Contain 'old'
        $third.Known.Name | Should -Not -Contain 'old'
        $third.Known.Name | Should -Contain 'disk0'
    }

    It 'matches the key without regard to case' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'Disk0' }) -Key Name -Now $start
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0' }) -Key Name -Now $day

        $second.Added.Count | Should -Be 0
        $second.Removed.Count | Should -Be 0
    }

    It 'does not change the Known value it was given' -Tag 'CrossPlatform' {
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0' }) -Key Name -Now $start
        $null = Update-CCFInventory -Known $first.Known -Present @() -Key Name -Now $day

        $first.Known[0].present | Should -BeTrue
    }

    It 'throws when an item has no key or a key appears twice' -Tag 'CrossPlatform' {
        { Update-CCFInventory -Present @(@{ Size = 1 }) -Key Name } | Should -Throw
        { Update-CCFInventory -Present @(@{ Name = 'a' }, @{ Name = 'a' }) -Key Name } | Should -Throw
    }
}
