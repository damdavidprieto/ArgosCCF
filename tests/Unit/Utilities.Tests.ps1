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
    It 'returns the events Get-WinEvent finds, with the query and MaxEvents passed on' -Tag 'EventLog', 'Windows' {
        Mock -ModuleName ArgosCCF Get-WinEvent { [pscustomobject]@{ Id = 1 }; [pscustomobject]@{ Id = 2 } }

        $events = @(Read-CCFWinEvent -LogName 'Application' -FilterXPath '*[System[EventID=1]]' -MaxEvents 5)

        $events.Count | Should -Be 2
        Should -Invoke -ModuleName ArgosCCF Get-WinEvent -Times 1 -ParameterFilter {
            $LogName -eq 'Application' -and $FilterXPath -eq '*[System[EventID=1]]' -and $MaxEvents -eq 5
        }
    }

    It 'passes a FilterHashtable through unchanged' -Tag 'EventLog', 'Windows' {
        Mock -ModuleName ArgosCCF Get-WinEvent { [pscustomobject]@{ Id = 7036 } }

        $null = Read-CCFWinEvent -FilterHashtable @{ LogName = 'System'; Id = 7036 }

        Should -Invoke -ModuleName ArgosCCF Get-WinEvent -Times 1 -ParameterFilter {
            $FilterHashtable.LogName -eq 'System' -and $FilterHashtable.Id -eq 7036 -and $null -eq $LogName
        }
    }

    It 'returns an empty list when no events match' -Tag 'EventLog', 'Windows' {
        Mock -ModuleName ArgosCCF Get-WinEvent {
            throw [System.Management.Automation.ErrorRecord]::new(
                [System.Exception]::new('No events were found that match the specified selection criteria.'),
                'NoMatchingEventsFound,Microsoft.PowerShell.Commands.GetWinEventCommand',
                [System.Management.Automation.ErrorCategory]::ObjectNotFound, $null)
        }

        @(Read-CCFWinEvent -LogName 'Application').Count | Should -Be 0
    }

    It 'throws other errors instead of hiding them' -Tag 'EventLog', 'Windows' {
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

Describe 'Read-CCFLogTail' {
    BeforeAll {
        $utf8 = [Text.UTF8Encoding]::new($false)
        function New-TailFolder([string]$Name) {
            $folder = Join-Path $TestDrive $Name
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            return $folder
        }
        function Add-TailText([string]$Path, [string]$Text) {
            [IO.File]::AppendAllText($Path, $Text, $utf8)
        }
    }

    It 'returns no lines the first time and points at the end of the newest file' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'first'
        Add-TailText (Join-Path $folder 'a.log') "one`ntwo`npartial"

        $tail = Read-CCFLogTail -Directory $folder

        $tail.Lines.Count | Should -Be 0
        $tail.State.File | Should -Be 'a.log'
        $tail.State.Offset | Should -Be ([Text.Encoding]::UTF8.GetByteCount("one`ntwo`n"))
    }

    It 'returns only the lines written after the saved state' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'after'
        $file = Join-Path $folder 'a.log'
        Add-TailText $file "one`ntwo`n"
        $state = (Read-CCFLogTail -Directory $folder).State

        Add-TailText $file "three`n"
        $tail = Read-CCFLogTail -Directory $folder -State $state

        $tail.Lines | Should -Be @('three')
        $tail.State.Offset | Should -Be (Get-Item $file).Length
    }

    It 'waits for the line break before returning a line being written' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'partial'
        $file = Join-Path $folder 'a.log'
        Add-TailText $file "one`n"
        $state = (Read-CCFLogTail -Directory $folder).State

        Add-TailText $file 'four'
        $first = Read-CCFLogTail -Directory $folder -State $state
        $first.Lines.Count | Should -Be 0
        $first.State.Offset | Should -Be $state.Offset

        Add-TailText $file "`n"
        $second = Read-CCFLogTail -Directory $folder -State $first.State
        $second.Lines | Should -Be @('four')
    }

    It 'removes the carriage return of Windows line breaks' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'crlf'
        $file = Join-Path $folder 'a.log'
        Add-TailText $file "one`r`n"
        $state = (Read-CCFLogTail -Directory $folder).State

        Add-TailText $file "five`r`nsix`r`n"
        (Read-CCFLogTail -Directory $folder -State $state).Lines | Should -Be @('five', 'six')
    }

    It 'follows newer files in name order, at most MaxFiles per call' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'order'
        Add-TailText (Join-Path $folder 'a.log') "one`n"
        $state = (Read-CCFLogTail -Directory $folder).State
        Add-TailText (Join-Path $folder 'a.log') "two`n"
        Add-TailText (Join-Path $folder 'b.log') "three`n"
        Add-TailText (Join-Path $folder 'c.log') "four`n"

        $first = Read-CCFLogTail -Directory $folder -State $state -MaxFiles 2
        $first.Lines | Should -Be @('two', 'three')
        $first.State.File | Should -Be 'b.log'

        $second = Read-CCFLogTail -Directory $folder -State $first.State -MaxFiles 2
        $second.Lines | Should -Be @('four')
        $second.State.File | Should -Be 'c.log'
    }

    It 'continues with later files when the file in the state was removed' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'removed'
        Add-TailText (Join-Path $folder 'b.log') "one`n"
        Add-TailText (Join-Path $folder 'c.log') "two`n"
        $state = [pscustomobject]@{ File = 'a.log'; Offset = 10 }

        $tail = Read-CCFLogTail -Directory $folder -State $state

        $tail.Lines | Should -Be @('one', 'two')
    }

    It 'reads from the start of a file that became shorter than the saved offset' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'truncated'
        Add-TailText (Join-Path $folder 'a.log') "new`n"
        $state = [pscustomobject]@{ File = 'a.log'; Offset = 500 }

        (Read-CCFLogTail -Directory $folder -State $state).Lines | Should -Be @('new')
    }

    It 'skips the oldest lines when more than MaxBytes are new, and never returns a partial line' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'large'
        $file = Join-Path $folder 'a.log'
        Add-TailText $file "start`n"
        $state = (Read-CCFLogTail -Directory $folder).State
        for ($i = 1; $i -le 200; $i++) { Add-TailText $file (('line {0:D4} with padding' -f $i) + "`n") }

        $tail = Read-CCFLogTail -Directory $folder -State $state -MaxBytes 1024

        $tail.Lines.Count | Should -BeGreaterThan 0
        $tail.Lines.Count | Should -BeLessThan 200
        $tail.Lines[-1] | Should -Be 'line 0200 with padding'
        $tail.Lines | ForEach-Object { $_ | Should -Match '^line \d{4} with padding$' }
    }

    It 'reads a file that another program still has open for writing' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'open'
        $file = Join-Path $folder 'a.log'
        Add-TailText $file "one`n"
        $state = (Read-CCFLogTail -Directory $folder).State

        $writer = [IO.FileStream]::new($file, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite,Delete')
        try {
            $bytes = $utf8.GetBytes("two`n")
            $writer.Write($bytes, 0, $bytes.Length)
            $writer.Flush()
            (Read-CCFLogTail -Directory $folder -State $state).Lines | Should -Be @('two')
        }
        finally { $writer.Dispose() }
    }

    It 'decodes UTF-8 text without breaking multi-byte characters' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'utf8'
        $file = Join-Path $folder 'a.log'
        Add-TailText $file "inicio`n"
        $state = (Read-CCFLogTail -Directory $folder).State

        Add-TailText $file "ñandú ✓`n"
        (Read-CCFLogTail -Directory $folder -State $state).Lines | Should -Be @('ñandú ✓')
    }

    It 'follows only files that match the filter' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'filter'
        Add-TailText (Join-Path $folder 'a.log') "one`n"
        $state = (Read-CCFLogTail -Directory $folder).State
        Add-TailText (Join-Path $folder 'b.txt') "not a log`n"
        Add-TailText (Join-Path $folder 'c.log') "two`n"

        (Read-CCFLogTail -Directory $folder -State $state).Lines | Should -Be @('two')
    }

    It 'returns nothing and keeps the state when the folder is empty' -Tag 'CrossPlatform' {
        $folder = New-TailFolder 'empty'
        $tail = Read-CCFLogTail -Directory $folder

        $tail.Lines.Count | Should -Be 0
        $tail.State | Should -BeNullOrEmpty
    }

    It 'throws when the folder does not exist' -Tag 'CrossPlatform' {
        { Read-CCFLogTail -Directory (Join-Path $TestDrive 'missing') } | Should -Throw
    }
}
