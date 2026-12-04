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

function Read-CCFWinEvent {
    <#
    .SYNOPSIS
        Reads Windows event log entries and returns an empty list when nothing matches.

    .DESCRIPTION
        A wrapper around Get-WinEvent. Get-WinEvent reports "no events were found" as an error;
        this function returns an empty list for that case only. Any other error (an unreadable
        log, access denied, a malformed query) is not hidden: it is thrown as usual.
        Use -LogName with -FilterXPath, or -FilterHashtable, as Get-WinEvent does. Windows only.

    .PARAMETER LogName
        The log to read, for example 'System'. Used with -FilterXPath.

    .PARAMETER FilterXPath
        An XPath filter for the log. The default is '*', which matches every event.

    .PARAMETER FilterHashtable
        A Get-WinEvent filter, for example @{ LogName = 'System'; Id = 7036 }.

    .PARAMETER MaxEvents
        The most events to return. The default is 100.

    .EXAMPLE
        Read-CCFWinEvent -FilterHashtable @{ LogName = 'Application'; Level = 2 } -MaxEvents 10

        Returns up to ten error events from the Application log, or an empty list when there are none.
    #>
    [CmdletBinding(DefaultParameterSetName = 'XPath')]
    [OutputType([object[]])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: Get-WinEvent is missing on other systems and that error is rethrown.')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'XPath')]
        [string]$LogName,

        [Parameter(ParameterSetName = 'XPath')]
        [string]$FilterXPath = '*',

        [Parameter(Mandatory, ParameterSetName = 'Hashtable')]
        [hashtable]$FilterHashtable,

        [ValidateRange(1, 100000)]
        [int]$MaxEvents = 100
    )

    $query = if ($PSCmdlet.ParameterSetName -eq 'Hashtable') {
        @{ FilterHashtable = $FilterHashtable }
    }
    else {
        @{ LogName = $LogName; FilterXPath = $FilterXPath }
    }

    try {
        return @(Get-WinEvent @query -MaxEvents $MaxEvents -ErrorAction Stop)
    }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return @() }
        throw
    }
}
