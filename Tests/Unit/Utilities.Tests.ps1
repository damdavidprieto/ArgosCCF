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
