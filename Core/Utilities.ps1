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

function Update-CCFInventory {
    <#
    .SYNOPSIS
        Works out what appeared, disappeared, came back or changed since the last inventory.

    .DESCRIPTION
        Pure: it compares the previous inventory (Known) with the current list (Present) and returns
        the new inventory and the differences. It writes nothing. Keep the Known value yourself (in a
        log, a file or a variable) and pass it back the next time.

        Each entry of Known has the item's properties, plus firstSeen (when it first appeared),
        lastSeen (the last time it was in a list) and present ($true when it was in the last list).
        Entries absent for longer than ForgetDays are dropped from Known.

        The returned object has:
          Known     the new inventory: the current items with their current properties, and the items
                    that are absent (present = $false).
          Added     items never seen before.
          Returned  known items that were absent and are present again.
          Removed   items that were present and are not any more.
          Changed   items present before and now whose properties differ. Each one is an object with
                    Key and Properties (the names of the properties that changed, or were added or removed).

    .PARAMETER Known
        The Known value of the previous call, or nothing the first time.

    .PARAMETER Present
        The items found now: objects or hashtables that have the Key property.

    .PARAMETER Key
        The property that identifies an item, for example 'Name' or 'DeviceID'. Compared without case.

    .PARAMETER Now
        The time of this inventory. The default is the current time.

    .PARAMETER ForgetDays
        How many days an absent item is kept in Known. The default is 365.

    .EXAMPLE
        $first = Update-CCFInventory -Present @(@{ Name = 'disk0'; Size = 100 }) -Key Name
        $second = Update-CCFInventory -Known $first.Known -Present @(@{ Name = 'disk0'; Size = 200 }) -Key Name

        $second.Changed lists disk0 with the property Size.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Pure: it returns the new inventory and writes nothing.')]
    param(
        [AllowNull()]
        [object[]]$Known,

        [AllowNull()]
        [object[]]$Present,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Key,

        [datetime]$Now = (Get-Date),

        [ValidateRange(1, 36500)]
        [int]$ForgetDays = 365
    )

    $cutoff = $Now.AddDays(-$ForgetDays)

    $previous = @{}
    $previousOrder = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Known | Where-Object { $null -ne $_ })) {
        $record = ConvertTo-CCFInventoryRecord -InputObject $entry -Key $Key
        $id = [string]$record.PSObject.Properties[$Key].Value
        if ($previous.ContainsKey($id)) { throw "The Known inventory lists '$id' more than once." }
        $previous[$id] = $record
        $previousOrder.Add($id)
    }

    $currentItems = [System.Collections.Generic.List[pscustomobject]]::new()
    $currentIds = @{}
    foreach ($item in @($Present | Where-Object { $null -ne $_ })) {
        $record = ConvertTo-CCFInventoryRecord -InputObject $item -Key $Key
        $id = [string]$record.PSObject.Properties[$Key].Value
        if ($currentIds.ContainsKey($id)) { throw "The Present list has '$id' more than once." }
        $currentIds[$id] = $true
        $currentItems.Add($record)
    }

    $inventory = [System.Collections.Generic.List[pscustomobject]]::new()
    $added = [System.Collections.Generic.List[pscustomobject]]::new()
    $returned = [System.Collections.Generic.List[pscustomobject]]::new()
    $removed = [System.Collections.Generic.List[pscustomobject]]::new()
    $changed = [System.Collections.Generic.List[pscustomobject]]::new()

    foreach ($item in $currentItems) {
        $id = [string]$item.PSObject.Properties[$Key].Value
        $old = $previous[$id]
        if ($null -eq $old) {
            $record = Get-CCFInventoryRecord -Item $item -FirstSeen $Now -LastSeen $Now -Present $true
            $added.Add($record)
        }
        else {
            $firstSeen = if ($old.PSObject.Properties['firstSeen'] -and $old.firstSeen) { [datetime]$old.firstSeen } else { $Now }
            $record = Get-CCFInventoryRecord -Item $item -FirstSeen $firstSeen -LastSeen $Now -Present $true
            if ($old.present -ne $true) {
                $returned.Add($record)
            }
            else {
                $properties = Get-CCFChangedProperty -Old $old -New $item
                if ($properties.Count -gt 0) { $changed.Add([pscustomobject]@{ Key = $id; Properties = $properties }) }
            }
        }
        $inventory.Add($record)
    }

    foreach ($id in $previousOrder) {
        if ($currentIds.ContainsKey($id)) { continue }
        $old = $previous[$id]
        $lastSeen = if ($old.PSObject.Properties['lastSeen'] -and $old.lastSeen) { [datetime]$old.lastSeen } else { $Now }
        $firstSeen = if ($old.PSObject.Properties['firstSeen'] -and $old.firstSeen) { [datetime]$old.firstSeen } else { $lastSeen }
        $record = Get-CCFInventoryRecord -Item $old -FirstSeen $firstSeen -LastSeen $lastSeen -Present $false
        if ($old.present -eq $true) { $removed.Add($record) }
        if ($lastSeen -ge $cutoff) { $inventory.Add($record) }
    }

    return [pscustomobject]@{
        Known    = @($inventory)
        Added    = @($added)
        Returned = @($returned)
        Removed  = @($removed)
        Changed  = @($changed)
    }
}

function ConvertTo-CCFInventoryRecord {
    # Returns the item as an object with the Key property, or throws when the key is missing.
    param(
        [Parameter(Mandatory)][object]$InputObject,
        [Parameter(Mandatory)][string]$Key
    )

    $record = if ($InputObject -is [System.Collections.IDictionary]) { [pscustomobject]$InputObject } else { $InputObject }
    $value = $record.PSObject.Properties[$Key]
    if ($null -eq $value -or [string]::IsNullOrEmpty([string]$value.Value)) {
        throw [System.ArgumentException]::new("An inventory item has no value for '$Key'.")
    }
    return [pscustomobject]$record
}

function Get-CCFInventoryRecord {
    # The item's properties, then firstSeen, lastSeen and present.
    param(
        [Parameter(Mandatory)][pscustomobject]$Item,
        [Parameter(Mandatory)][datetime]$FirstSeen,
        [Parameter(Mandatory)][datetime]$LastSeen,
        [Parameter(Mandatory)][bool]$Present
    )

    $record = [ordered]@{}
    foreach ($property in $Item.PSObject.Properties) {
        if ($property.Name -notin 'firstSeen', 'lastSeen', 'present') { $record[$property.Name] = $property.Value }
    }
    $record['firstSeen'] = $FirstSeen
    $record['lastSeen'] = $LastSeen
    $record['present'] = $Present
    return [pscustomobject]$record
}

function Get-CCFChangedProperty {
    # Names of the properties (ignoring the bookkeeping ones) whose values differ, appear or disappear.
    param(
        [Parameter(Mandatory)][pscustomobject]$Old,
        [Parameter(Mandatory)][pscustomobject]$New
    )

    $names = @($Old.PSObject.Properties.Name + $New.PSObject.Properties.Name |
            Where-Object { $_ -notin 'firstSeen', 'lastSeen', 'present' } |
            Select-Object -Unique)

    $differences = foreach ($name in $names) {
        $oldProperty = $Old.PSObject.Properties[$name]
        $newProperty = $New.PSObject.Properties[$name]
        if (($null -eq $oldProperty) -ne ($null -eq $newProperty)) { $name; continue }
        if ("$($oldProperty.Value)" -cne "$($newProperty.Value)") { $name }
    }
    return @($differences | Where-Object { $null -ne $_ })
}

function Read-CCFLogTail {
    <#
    .SYNOPSIS
        Reads the lines added since the last call to log files that another program writes and rotates.

    .DESCRIPTION
        Pass the State returned by the previous call. Only complete lines are returned: a line that is
        still being written is returned by the next call, once its line break exists.
        Without State, no lines are returned; State points at the end of the most recent file, so the
        next call returns only what is written after this one.

        Files are followed in name order. The file named in State is read from its offset, then the
        later files (by name) from their start, up to MaxFiles files per call, so nothing is skipped.
        A file named in State that no longer exists is not an error: reading continues with the files
        whose names sort after it. A file that became shorter than its offset is read from the start.
        When more than MaxBytes are new in one file, the oldest of them are skipped and reading starts
        at the first complete line within the last MaxBytes; a single line longer than MaxBytes is skipped.

        The files are opened for reading with FileShare ReadWrite and Delete, so the program that writes
        them is not blocked.

    .PARAMETER Directory
        The folder with the log files.

    .PARAMETER Filter
        Which files to follow. The default is '*.log'.

    .PARAMETER State
        The State value of the previous call: an object with File and Offset.

    .PARAMETER MaxBytes
        The most new bytes read from one file per call. The default is 8 MB.

    .PARAMETER MaxFiles
        The most files read per call. The default is 3.

    .EXAMPLE
        $tail = Read-CCFLogTail -Directory 'C:\Logs\Other'
        # ... later ...
        $tail = Read-CCFLogTail -Directory 'C:\Logs\Other' -State $tail.State

        $tail.Lines holds the lines written in between.

    .OUTPUTS
        An object with Lines (the new lines, as strings) and State (File and Offset for the next call).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
        [string]$Directory,

        [ValidateNotNullOrEmpty()]
        [string]$Filter = '*.log',

        [AllowNull()]
        [object]$State,

        [ValidateRange(1024, 2147483647)]
        [int]$MaxBytes = 8MB,

        [ValidateRange(1, 100)]
        [int]$MaxFiles = 3
    )

    $names = [string[]]@(Get-ChildItem -LiteralPath $Directory -Filter $Filter -File | ForEach-Object { $_.Name })
    if ($names.Count -eq 0) { return [pscustomobject]@{ Lines = @(); State = $State } }
    [Array]::Sort($names, [StringComparer]::Ordinal)

    if ($null -eq $State -or [string]::IsNullOrEmpty([string]$State.File)) {
        $latest = $names[-1]
        $end = Get-CCFLastCompleteOffset -Path (Join-Path $Directory $latest)
        return [pscustomobject]@{ Lines = @(); State = [pscustomobject]@{ File = $latest; Offset = $end } }
    }

    $name = [string]$State.File
    $offset = [long]$State.Offset
    $batch = @($names | Where-Object { [string]::CompareOrdinal($_, $name) -ge 0 } | Select-Object -First $MaxFiles)

    $lines = [System.Collections.Generic.List[string]]::new()
    $newState = [pscustomobject]@{ File = $name; Offset = $offset }
    foreach ($fileName in $batch) {
        $from = if ($fileName -eq $name) { $offset } else { 0 }
        $segment = Read-CCFLogSegment -Path (Join-Path $Directory $fileName) -From $from -MaxBytes $MaxBytes
        $lines.AddRange([string[]]$segment.Lines)
        $newState = [pscustomobject]@{ File = $fileName; Offset = $segment.End }
    }

    return [pscustomobject]@{ Lines = @($lines); State = $newState }
}

function Open-CCFLogStream {
    # Opens a file for reading without stopping its writer: other processes may write and delete it.
    param([Parameter(Mandatory)][string]$Path)

    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    return [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
}

function Read-CCFByteRange {
    # Reads up to Count bytes at Offset. Fewer come back when the file ends first.
    param(
        [Parameter(Mandatory)][System.IO.Stream]$Stream,
        [Parameter(Mandatory)][long]$Offset,
        [Parameter(Mandatory)][int]$Count
    )

    $buffer = [byte[]]::new($Count)
    $Stream.Position = $Offset
    $total = 0
    while ($total -lt $Count) {
        $read = $Stream.Read($buffer, $total, $Count - $total)
        if ($read -eq 0) { break }
        $total += $read
    }

    $result = [byte[]]::new($total)
    [Array]::Copy($buffer, $result, $total)
    return , $result
}

function Get-CCFLastCompleteOffset {
    # The offset just after the last line break of the file: where the next call starts reading.
    param([Parameter(Mandatory)][string]$Path)

    $stream = Open-CCFLogStream -Path $Path
    try {
        $length = $stream.Length
        $chunk = [int][Math]::Min($length, [long]1MB)
        $bytes = Read-CCFByteRange -Stream $stream -Offset ($length - $chunk) -Count $chunk
        $last = [Array]::LastIndexOf($bytes, [byte]10)
        if ($last -ge 0) { return ($length - $chunk + $last + 1) }
        if ($chunk -eq $length) { return [long]0 }
        # A single line longer than the chunk: skip it, as Read-CCFLogSegment does.
        return $length
    }
    finally {
        $stream.Dispose()
    }
}

function Read-CCFLogSegment {
    # The complete lines of one file from an offset, and the offset after them.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$From,
        [Parameter(Mandatory)][int]$MaxBytes
    )

    $stream = Open-CCFLogStream -Path $Path
    try {
        $length = $stream.Length
        if ($From -gt $length) { $From = 0 }
        $pending = $length - $From
        if ($pending -le 0) { return @{ Lines = @(); End = $From } }

        $start = $From
        $skipped = $pending -gt $MaxBytes
        if ($skipped) { $start = $length - $MaxBytes }
        $buffer = Read-CCFByteRange -Stream $stream -Offset $start -Count ([int]($length - $start))

        $cut = 0
        if ($skipped) {
            $first = [Array]::IndexOf($buffer, [byte]10)
            if ($first -lt 0) { return @{ Lines = @(); End = $start + $buffer.Length } }
            $cut = $first + 1
        }
        elseif ($start -eq 0 -and $buffer.Length -ge 3 -and $buffer[0] -eq 0xEF -and $buffer[1] -eq 0xBB -and $buffer[2] -eq 0xBF) {
            $cut = 3
        }

        $last = [Array]::LastIndexOf($buffer, [byte]10)
        if ($last -lt $cut) {
            return @{ Lines = @(); End = if ($skipped) { $start + $cut } else { $From } }
        }

        # Everything from $cut up to the last line break, without that final break.
        $text = [Text.Encoding]::UTF8.GetString($buffer, $cut, $last - $cut)
        $lines = @($text.Split([char]10) | ForEach-Object { $_.TrimEnd([char]13) })
        return @{ Lines = $lines; End = $start + $last + 1 }
    }
    finally {
        $stream.Dispose()
    }
}
