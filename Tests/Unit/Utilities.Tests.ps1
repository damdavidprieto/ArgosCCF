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
