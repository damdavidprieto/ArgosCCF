# ArgosCCF 3.1: helpers for text and records that other programs write (log tails, event messages,
# inventories). They do not write files or change the module state.

function ConvertTo-CCFSafeText {
    <#
    .SYNOPSIS
        Turns text written by something outside your script into one safe line.

    .DESCRIPTION
        Control characters, including the escape character of terminal sequences, become spaces.
        Runs of spaces become one space, the result is trimmed, and a result longer than MaxLength is
        cut and ended with an ellipsis (…), so the whole text still fits in MaxLength characters.
        Use it before showing or storing text from program names, event messages or log lines
        that you do not control: it cannot change the console or split a line.

    .PARAMETER Text
        The text to clean. $null is treated as an empty string.

    .PARAMETER MaxLength
        The longest result, ellipsis included. The default is 120.

    .EXAMPLE
        ConvertTo-CCFSafeText -Text "first`tline`r`n`e[31mred"

        Returns 'first line [31mred': the tab, the line break and the escape character become spaces,
        and the rest of the text stays.

    .EXAMPLE
        ConvertTo-CCFSafeText -Text ('x' * 200) -MaxLength 10

        Returns 'xxxxxxxxx…' (nine characters and the ellipsis).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][AllowEmptyString()]
        [string]$Text,

        [ValidateRange(1, 100000)]
        [int]$MaxLength = 120
    )

    if ([string]::IsNullOrEmpty($Text)) { return '' }

    $clean = [regex]::Replace($Text, '\p{C}', ' ')
    $clean = [regex]::Replace($clean, ' {2,}', ' ').Trim()
    if ($clean.Length -le $MaxLength) { return $clean }

    return $clean.Substring(0, $MaxLength - 1).TrimEnd() + '…'
}
