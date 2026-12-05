# ArgosCCF logging engine.
#
# Writes log entries to the console (or a registered provider), to a SIEM provider and to log
# files, after redacting secrets (Redaction.ps1). Also provides security and audit records, log
# rotation and clean-up, and a health check.

$script:CCFLog.LogProvider = $null
$script:CCFLog.SIEMProvider = $null
$script:CCFLog.CurrentLogFile = $null
$script:CCFLog.MaxLogSizeMB = 10
$script:CCFLog.MaxLogRolling = 5
$script:CCFMutex.Names = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new()
$script:CCFLog.Encoding = [System.Text.UTF8Encoding]::new($false)
$script:CCFLog.LogLevels = @{ 'DEBUG' = 0; 'INFO' = 1; 'WARN' = 2; 'SUCCESS' = 2; 'ERROR' = 3; 'CRITICAL' = 4 }
$script:CCFLog.CurrentLogLevel = 1
$script:CCFLog.JsonOutput = $false
# Initialize-CCFLogger -Strict: chained, Security and Audit entries that cannot be written throw an error.
$script:CCFLog.Strict = $false

# --- Private helpers ---

function ConvertTo-CCFLogText {
    <#
    .SYNOPSIS
        Makes text safe to write as one log line: control characters cannot forge entries.
    .DESCRIPTION
        Line breaks become the literal text "\n" (and "\r"), so a message cannot start a new,
        fake log entry. ANSI escape sequences and other control characters are removed, so a
        message cannot restyle the console or hide text.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $clean = $Text -replace '\x1B\][^\x07\x1B]*(\x07|\x1B\\)?', ''
    $clean = $clean -replace '(\x1B\[|\x9B)[0-?]*[ -/]*[@-~]', ''
    $clean = $clean -replace '\x1B[@-_]?', ''
    $clean = $clean -replace "`r", '\r' -replace "`n", '\n' -replace "`t", ' '
    return ($clean -replace '[\x00-\x1F\x7F-\x9F]', '')
}

function Test-CCFLogName {
    <#
    .SYNOPSIS
        True when a name can be used as part of a log file name inside the Logs folder.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Name)

    return ($Name -match '^[A-Za-z0-9][A-Za-z0-9._-]*$' -and $Name -notmatch '\.\.')
}

function Get-CCFFileMutexName {
    <#
    .SYNOPSIS
        Name of the mutex that serializes writes to one log file, the same in every runspace and process.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$Path)

    $CCFMutex = $script:CCFMutex
    $name = $null
    if ($CCFMutex.Names.TryGetValue($Path, [ref]$name)) { return $name }

    $key = [System.IO.Path]::GetFullPath($Path)
    if (-not ($IsLinux -or $IsMacOS)) { $key = $key.ToUpperInvariant() }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($key)), 0, 16).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }

    $name = "ArgosCCF-$hash"
    $null = $CCFMutex.Names.TryAdd($Path, $name)
    return $name
}

# The lock of a log file can be opened by every account: a program that runs as administrator and the same program
# without elevation write the same files, and a lock created by one with the default permissions would shut the other out.
$script:CCFMutex.Security = $null
# Open locks, one per log file: creating one with its permissions costs more than the write itself.
$script:CCFMutex.Cache = @{}

function Get-CCFFileMutex {
    <#
    .SYNOPSIS
        The named mutex that serializes writes to one log file, or $null when it cannot be opened (the text is then
        written without it, as when the lock times out).
    #>
    [CmdletBinding()]
    [OutputType([System.Threading.Mutex])]
    param([Parameter(Mandatory = $true)][string]$Path)

    $CCFMutex = $script:CCFMutex
    if ($null -eq $CCFMutex.Cache) { $CCFMutex.Cache = @{} }
    $cached = $CCFMutex.Cache[$Path]
    if ($null -ne $cached) { return $cached }
    $mutex = New-CCFFileMutex -Path $Path
    # A lock that could not be opened is tried again on the next write.
    if ($null -ne $mutex) { $CCFMutex.Cache[$Path] = $mutex }
    return $mutex
}

function New-CCFFileMutex {
    <#
    .SYNOPSIS
        Creates or opens the named mutex of a log file (see Get-CCFFileMutex, which keeps it open).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates a lock object in memory only.')]
    [CmdletBinding()]
    [OutputType([System.Threading.Mutex])]
    param([Parameter(Mandatory = $true)][string]$Path)

    $CCFMutex = $script:CCFMutex
    $name = Get-CCFFileMutexName -Path $Path
    if ($IsLinux -or $IsMacOS) { return [System.Threading.Mutex]::new($false, $name) }
    if ($null -eq $CCFMutex.Security) {
        $rightsType = [System.Security.AccessControl.MutexRights]
        $CCFMutex.Acl = [System.Threading.MutexAcl]
        $CCFMutex.UseRights = [Enum]::Parse($rightsType, 'Synchronize, Modify')
        $security = New-Object -TypeName 'System.Security.AccessControl.MutexSecurity'
        foreach ($sid in 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-11') {
            $rights = if ($sid -eq 'S-1-5-11') { $CCFMutex.UseRights } else { [Enum]::Parse($rightsType, 'FullControl') }
            $rule = New-Object -TypeName 'System.Security.AccessControl.MutexAccessRule' -ArgumentList ([System.Security.Principal.SecurityIdentifier]::new($sid)), $rights, 'Allow'
            $security.AddAccessRule($rule)
        }
        $CCFMutex.Security = $security
    }
    $acl = $CCFMutex.Acl
    $created = $false
    try {
        if ($null -ne $acl) { return $acl::Create($false, $name, [ref]$created, $CCFMutex.Security) }
        return New-Object -TypeName 'System.Threading.Mutex' -ArgumentList $false, $name, ([ref]$created), $CCFMutex.Security
    }
    catch {
        # Created earlier with other permissions: open it with only what writing needs.
        $existing = $null
        try {
            $opened = if ($null -ne $acl) { $acl::TryOpenExisting($name, $CCFMutex.UseRights, [ref]$existing) } else { [System.Threading.Mutex]::TryOpenExisting($name, $CCFMutex.UseRights, [ref]$existing) }
            if ($opened) { return $existing }
        }
        catch { Write-Verbose "The lock of $Path cannot be opened: $($_.Exception.Message)" }
        return $null
    }
}

function Close-CCFFileMutex {
    <#
    .SYNOPSIS
        Closes the open locks of the log files (when the module is removed).
    #>
    [CmdletBinding()]
    param()
    $CCFMutex = $script:CCFMutex
    foreach ($mutex in @($CCFMutex.Cache.Values)) { try { $mutex.Dispose() } catch { $null = $_ } }
    $CCFMutex.Cache = @{}
}

function Invoke-CCFLogRotation {
    <#
    .SYNOPSIS
        Renames a log file to .1 (shifting older copies, keeping MaxRolling of them) when it is larger than MaxMB.
    .DESCRIPTION
        Uses .NET calls only, so the background writer can run it without loading cmdlets.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaxMB = 10,
        [int]$MaxRolling = 5,
        # Chained log: before the oldest copy is deleted, returns the line that records it (see Add-CCFLogText).
        [switch]$Chain
    )

    $info = [System.IO.FileInfo]::new($Path)
    if (-not $info.Exists -or $info.Length -le ([long]$MaxMB * 1MB)) { return }

    $archived = $null
    $oldest = "$Path.$MaxRolling"
    if ($Chain -and [System.IO.File]::Exists($oldest)) { $archived = Get-CCFArchiveLine -Path $oldest }

    for ($i = $MaxRolling - 1; $i -ge 0; $i--) {
        $old = if ($i -eq 0) { $Path } else { "$Path.$i" }
        $new = "$Path.$($i + 1)"
        if (-not [System.IO.File]::Exists($old)) { continue }
        if ([System.IO.File]::Exists($new)) { [System.IO.File]::Delete($new) }
        [System.IO.File]::Move($old, $new)
    }
    if ($archived) { return $archived }
}

function Add-CCFLogText {
    <#
    .SYNOPSIS
        Appends text (one or more complete lines) to a log file, rotating it first if needed, with the file locked for every runspace and process.
    .DESCRIPTION
        With -Chain, returns the chain hash of the last line written.
        A named mutex derived from the file path makes writers wait for each other, so concurrent
        writes from runspaces or other processes are neither lost nor interleaved. If the lock is
        not obtained within 5 seconds the text is written anyway: logging never blocks a script.
        A missing folder is created. A write that fails because the file is briefly in use
        (antivirus, backup) is retried. Uses .NET calls only, so the background writer can run
        it without loading cmdlets.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [int]$MaxMB = 10,
        [int]$MaxRolling = 5,
        [switch]$Chain,
        [string]$ChainId = ''
    )

    $CCFLog = $script:CCFLog
    $mutex = Get-CCFFileMutex -Path $Path
    $locked = $false
    try {
        if ($null -ne $mutex) {
            try { $locked = $mutex.WaitOne(5000) }
            catch [System.Threading.AbandonedMutexException] { $locked = $true }
        }
        if (-not $locked) { Write-Verbose "No lock on $Path; writing anyway." }

        $archived = Invoke-CCFLogRotation -Path $Path -MaxMB $MaxMB -MaxRolling $MaxRolling -Chain:$Chain
        # Chained logs: the hash is computed inside the lock, from the line the file really ends with. When rotation
        # deleted the oldest copy, the first line of the new file says so, so the chain can still be checked.
        $head = $null
        if ($Chain) {
            if ($archived) { $Text = $archived + [Environment]::NewLine + $Text }
            $Text = Add-CCFChainToText -Path $Path -Text $Text -ChainId $ChainId
            $head = Split-CCFChainLine -Line (($Text.TrimEnd() -split "`r?`n")[-1])
        }
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            try {
                [System.IO.File]::AppendAllText($Path, $Text, $CCFLog.Encoding)
                if ($head) { return $head.Hash }
                return
            }
            catch [System.IO.DirectoryNotFoundException] {
                if ($attempt -eq 5) { throw }
                $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
            }
            catch [System.IO.IOException] {
                if ($attempt -eq 5) { throw }
                [System.Threading.Thread]::Sleep(20 * $attempt)
            }
        }
    }
    finally {
        if ($locked) { $mutex.ReleaseMutex() }
    }
}

# --- Tamper-evident logs ---
#
# With Initialize-CCFLogger -Chain, every line of the chained categories ends with the SHA-256 of the previous
# line's hash and its own text: " #chain=<hex>" in text mode, a "Chain" property in JSON mode. Changing,
# inserting or deleting a line breaks every hash after it (Test-CCFLogChain). Deleting the last lines cannot be
# seen from the file alone: keep the last hash somewhere else (Get-CCFLogChainHead) to cover that.

$script:CCFChain.Genesis = '0' * 64
$script:CCFChain.Categories = @()
# Who writes the chain (Initialize-CCFLogger -ChainId). It is part of the hashed text of every line.
$script:CCFChain.Id = ''
# Called with every new chain head (Register-CCFChainAnchor), to keep it where the log's writer cannot change it.
# Who receives the new chain heads (Register-CCFChainAnchor): one registration per category, '*' for the others.
# Each is @{ ScriptBlock; Seconds; EventLog = @{ Source; EventId } or $null }.
$script:CCFChain.Anchors = @{}
$script:CCFChain.AnchorLast = @{}
$script:CCFChain.AnchorFailures = 0
# Initialize-CCFLogger -ChainKeyPath: the chain is an HMAC with this key, so only who holds it can write valid lines.
$script:CCFChain.Key = $null
$script:CCFChain.KeyPath = $null
$script:CCFChain.KeyEntropy = [System.Text.Encoding]::UTF8.GetBytes('ArgosCCF chain key v1')
# Start of a key file protected for the computer (New-CCFChainKey -Reader); without it, for the account that made it.
$script:CCFChain.MachineKeyPrefix = [System.Text.Encoding]::ASCII.GetBytes('ArgosCCF-LM1:')
# Signing keys (New-CCFSigningKey, Initialize-CCFLogger -SigningKeyPath): ECDSA P-256 with a public part anyone can read.
# Signer is the private key loaded in this session, or $null. The private key file has its own prefix and entropy.
$script:CCFChain.Signer = $null
$script:CCFChain.SigningCurve = '1.2.840.10045.3.1.7'
$script:CCFChain.SigningEntropy = [System.Text.Encoding]::UTF8.GetBytes('ArgosCCF signing key v1')
$script:CCFChain.SigningPrefix = [System.Text.Encoding]::ASCII.GetBytes('ArgosCCF-SK1:')

function Get-CCFChainHash {
    <#
    .SYNOPSIS
        SHA-256 (lowercase hex) of the previous hash followed by the line, as used by the log chain.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Previous,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Line,
        # With a key: HMAC-SHA256, so the hash cannot be recomputed without it.
        [byte[]]$Key
    )
    $sha = if ($Key) { [System.Security.Cryptography.HMACSHA256]::new($Key) } else { [System.Security.Cryptography.SHA256]::Create() }
    try { return [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Previous + $Line))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Split-CCFChainLine {
    <#
    .SYNOPSIS
        Separates a log line into the text that was hashed, its chain hash ($null when the line has none) and its kind.

    .DESCRIPTION
        Kind is 'chain' (" #chain=<hash>" or "Chain"), 'mac' (signed with a chain key, an HMAC: " #mac=<hash>" or "Mac") or
        'sig' (signed with a signing key, ECDSA: " #chain=<hash> #sig=<signature>", or "Chain" and "Sig" in JSON).
        Keyed is true for 'mac' and 'sig'. Signature is the signature of a 'sig' line, in hexadecimal, otherwise $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Line)
    $m = [regex]::Match($Line, ' #chain=([0-9a-f]{64}) #sig=([0-9a-f]{128})$')
    if ($m.Success) { return [pscustomobject]@{ Text = $Line.Substring(0, $m.Index); Hash = $m.Groups[1].Value; Kind = 'sig'; Keyed = $true; Signature = $m.Groups[2].Value } }
    $m = [regex]::Match($Line, ' #(chain|mac)=([0-9a-f]{64})$')
    if ($m.Success) {
        $kind = if ($m.Groups[1].Value -eq 'mac') { 'mac' } else { 'chain' }
        return [pscustomobject]@{ Text = $Line.Substring(0, $m.Index); Hash = $m.Groups[2].Value; Kind = $kind; Keyed = $kind -eq 'mac'; Signature = $null }
    }
    $m = [regex]::Match($Line, ',"Chain":"([0-9a-f]{64})","Sig":"([0-9a-f]{128})"\}$')
    if ($m.Success) { return [pscustomobject]@{ Text = $Line.Substring(0, $m.Index) + '}'; Hash = $m.Groups[1].Value; Kind = 'sig'; Keyed = $true; Signature = $m.Groups[2].Value } }
    $m = [regex]::Match($Line, ',"(Chain|Mac)":"([0-9a-f]{64})"\}$')
    if ($m.Success) {
        $kind = if ($m.Groups[1].Value -ceq 'Mac') { 'mac' } else { 'chain' }
        return [pscustomobject]@{ Text = $Line.Substring(0, $m.Index) + '}'; Hash = $m.Groups[2].Value; Kind = $kind; Keyed = $kind -eq 'mac'; Signature = $null }
    }
    return [pscustomobject]@{ Text = $Line; Hash = $null; Kind = $null; Keyed = $false; Signature = $null }
}

# Hexadecimal text and bytes. The callers check the text with patterns first.
function ConvertFrom-CCFHex {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory = $true)][string]$Hex)
    $bytes = [byte[]]::new([int]($Hex.Length / 2))
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($Hex.Substring($i * 2, 2), 16) }
    Write-Output -NoEnumerate -InputObject $bytes
}

function ConvertTo-CCFHex {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    return [System.BitConverter]::ToString($Bytes).Replace('-', '').ToLowerInvariant()
}

# The digest a line signature covers: SHA-256 over a fixed tag, the chain hash and the text of the line. The chain hash
# covers the line and the line before it, but the first line of a file has no line before it to check against, so the
# text is bound here as well: changing the text breaks the signature whatever the hash says.
function Get-CCFSignedDigest {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Hash,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )
    $tag = [System.Text.Encoding]::ASCII.GetBytes('ArgosCCF line signature v2')
    $hashBytes = ConvertFrom-CCFHex -Hex $Hash
    $textBytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $payload = [byte[]]::new($tag.Length + $hashBytes.Length + $textBytes.Length)
    [Array]::Copy($tag, 0, $payload, 0, $tag.Length)
    [Array]::Copy($hashBytes, 0, $payload, $tag.Length, $hashBytes.Length)
    [Array]::Copy($textBytes, 0, $payload, $tag.Length + $hashBytes.Length, $textBytes.Length)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash($payload) }
    finally { $sha.Dispose() }
    Write-Output -NoEnumerate -InputObject $digest
}

# The signature of a line: ECDSA (P-256) over its signed digest, r then s (IEEE P1363), in hexadecimal.
function Get-CCFLineSignature {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Hash,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory = $true)][System.Security.Cryptography.ECDsa]$Signer
    )
    $format = [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation
    return ConvertTo-CCFHex -Bytes $Signer.SignHash((Get-CCFSignedDigest -Hash $Hash -Text $Text), $format)
}

# True when the signature is valid for the line under one of the public keys. A malformed signature is not valid.
function Test-CCFLineSignature {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$Hash,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory = $true)][string]$Signature,
        [object[]]$PublicKeys
    )
    if ($Signature.Length -ne 128) { return $false }
    $format = [System.Security.Cryptography.DSASignatureFormat]::IeeeP1363FixedFieldConcatenation
    $digest = Get-CCFSignedDigest -Hash $Hash -Text $Text
    $bytes = ConvertFrom-CCFHex -Hex $Signature
    foreach ($key in @($PublicKeys)) {
        try { $valid = [bool]$key.VerifyHash($digest, $bytes, $format) }
        catch { $valid = $false }
        if ($valid) { return $true }
    }
    return $false
}

# When rotation deletes the oldest copy of a chained log, the new file starts with a line that records the
# last hash and the time of the last line of the deleted copy. It is chained like any other line.
# Only lines of the Chain category count: the same words inside the message of another entry are ignored.
$script:CCFChain.ArchiveRegex = [regex]'(?m)^(?:\[[0-9T:.Z-]+\] \[INFO\] \[Chain\] |\{"Timestamp":"[0-9T:.Z-]+","Level":"INFO","Category":"Chain","Message":")\[CHAIN\] Archived (?<file>\S+): (?<lines>\d+) lines up to (?<time>\S+), last hash (?<hash>[0-9a-f]{64})'

function Get-CCFLineTime {
    <#
    .SYNOPSIS
        Time of a log line (text or JSON), or $null.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([AllowEmptyString()][string]$Line)
    $m = [regex]::Match($Line, '^\[(\d{4}-\d{2}-\d{2}T[0-9:.]+Z)\]|"Timestamp":"(\d{4}-\d{2}-\d{2}T[0-9:.]+Z)"')
    if (-not $m.Success) { return $null }
    $value = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
    return [datetime]::Parse($value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
}

function Get-CCFArchiveLine {
    <#
    .SYNOPSIS
        The line that records the deletion of a rotated copy of a chained log, or $null when it has no chained lines.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$Path)
    $CCFLog = $script:CCFLog
    $last = $null; $count = 0
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        $part = Split-CCFChainLine -Line $line
        if ($part.Hash) { $last = $part; $count++ }
    }
    if (-not $last) { return $null }
    $time = Get-CCFLineTime -Line $last.Text
    $when = if ($time) { $time.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { 'unknown' }
    $message = "[CHAIN] Archived $([System.IO.Path]::GetFileName($Path)): $count lines up to $when, last hash $($last.Hash)"
    $timestamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    if ($CCFLog.JsonOutput) { return ([ordered]@{ Timestamp = $timestamp; Level = 'INFO'; Category = 'Chain'; Message = $message } | ConvertTo-Json -Compress) }
    return "[$timestamp] [INFO] [Chain] $message"
}

function Get-CCFChainLineId {
    <#
    .SYNOPSIS
        The writer identifier of a chained line (its text without the hash), or '' when it has none.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    $m = [regex]::Match($Text, ' #id=([A-Za-z0-9._-]{1,64})$')
    if (-not $m.Success) { $m = [regex]::Match($Text, ',"ChainId":"([A-Za-z0-9._-]{1,64})"\}$') }
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Get-CCFLastChainHash {
    <#
    .SYNOPSIS
        Chain hash of the last chained line of a log, of its newest rotated copy when the log is new, or the
        all-zero start value.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        # Receives the text of that line, without its hash.
        [ref]$LineText
    )
    $CCFChain = $script:CCFChain
    foreach ($file in @($Path, "$Path.1")) {
        if (-not [System.IO.File]::Exists($file)) { continue }
        $stream = [System.IO.File]::Open($file, 'Open', 'Read', 'ReadWrite')
        try {
            # A small piece of the end is enough for most logs, and every write reads it.
            foreach ($window in 4096, 65536) {
                $length = [int][Math]::Min($stream.Length, $window)
                if ($length -eq 0) { break }
                $null = $stream.Seek(-$length, 'End')
                $buffer = [byte[]]::new($length)
                $null = $stream.Read($buffer, 0, $length)
                $lines = [System.Text.Encoding]::UTF8.GetString($buffer) -split "`r?`n"
                for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                    $part = Split-CCFChainLine -Line $lines[$i]
                    if ($part.Hash) {
                        if ($LineText) { $LineText.Value = $part.Text }
                        return $part.Hash
                    }
                }
                if ($length -eq $stream.Length) { break }
            }
        }
        finally { $stream.Dispose() }
    }
    return $CCFChain.Genesis
}

function Add-CCFChainToText {
    <#
    .SYNOPSIS
        Adds the chain hash, and the signature when a signing key is set, to each line of Text, starting from the last hash
        of the file. Runs inside the file lock (Add-CCFLogText -Chain), so concurrent writers chain in the order they write.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [string]$ChainId = ''
    )
    $CCFChain = $script:CCFChain
    $previous = Get-CCFLastChainHash -Path $Path
    $key = $CCFChain.Key
    $signer = $CCFChain.Signer
    $mark = if ($key) { 'mac' } else { 'chain' }
    $jsonMark = if ($key) { 'Mac' } else { 'Chain' }
    $out = [System.Text.StringBuilder]::new()
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -eq '') { continue }
        if ($ChainId) {
            if ($line.StartsWith('{') -and $line.EndsWith('}')) { $line = $line.Substring(0, $line.Length - 1) + ",""ChainId"":""$ChainId""}" }
            else { $line = "$line #id=$ChainId" }
        }
        $hash = Get-CCFChainHash -Previous $previous -Line $line -Key $key
        $isJson = $line.StartsWith('{') -and $line.EndsWith('}')
        if ($signer) {
            # Signed lines keep the plain chain hash, so the chain can be recomputed; the signature proves who wrote it.
            $signature = Get-CCFLineSignature -Hash $hash -Text $line -Signer $signer
            $chained = if ($isJson) { $line.Substring(0, $line.Length - 1) + ",""Chain"":""$hash"",""Sig"":""$signature""}" } else { "$line #chain=$hash #sig=$signature" }
        }
        else {
            $chained = if ($isJson) { $line.Substring(0, $line.Length - 1) + ",""$jsonMark"":""$hash""}" } else { "$line #$mark=$hash" }
        }
        $null = $out.Append($chained).Append([Environment]::NewLine)
        $previous = $hash
    }
    return $out.ToString()
}

function Unprotect-CCFChainKey {
    <#
    .SYNOPSIS
        Reads a key file made by New-CCFChainKey: only the account that created it, or the accounts given -Reader.
    #>
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([Parameter(Mandatory = $true)][string]$Path)
    $CCFChain = $script:CCFChain
    if ($IsLinux -or $IsMacOS) { throw 'Chain keys are protected with Windows DPAPI and need Windows.' }
    $full = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
    if (-not [System.IO.File]::Exists($full)) { throw "The chain key file does not exist: $full" }
    $dpapi = [System.Security.Cryptography.ProtectedData]
    try { $bytes = [System.IO.File]::ReadAllBytes($full) }
    catch { throw "The chain key in $full cannot be read by this account: its permissions do not include it. $($_.Exception.Message)" }
    $prefix = $CCFChain.MachineKeyPrefix
    $machine = $bytes.Length -gt $prefix.Length -and [System.Text.Encoding]::ASCII.GetString($bytes, 0, $prefix.Length) -ceq [System.Text.Encoding]::ASCII.GetString($prefix)
    try {
        if ($machine) { return $dpapi::Unprotect([byte[]]$bytes[$prefix.Length..($bytes.Length - 1)], $CCFChain.KeyEntropy, 'LocalMachine') }
        return $dpapi::Unprotect($bytes, $CCFChain.KeyEntropy, 'CurrentUser')
    }
    catch {
        $who = if ($machine) { 'it was made on another computer' } else { 'only the account that created it can use it' }
        throw "The chain key in $full cannot be read by this account: $who. $($_.Exception.Message)"
    }
}

function Read-CCFPublicKey {
    <#
    .SYNOPSIS
        Reads the public key of a signing key: an ECDSA P-256 key in PEM ("BEGIN PUBLIC KEY"). It checks signed logs
        and cannot sign anything.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.Cryptography.ECDsa])]
    param([Parameter(Mandatory = $true)][string]$Path)

    $CCFChain = $script:CCFChain
    $full = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
    if (-not [System.IO.File]::Exists($full)) { throw "The public key file does not exist: $full" }
    $match = [regex]::Match([System.IO.File]::ReadAllText($full, [System.Text.Encoding]::ASCII), '-----BEGIN PUBLIC KEY-----([A-Za-z0-9+/=\s]+)-----END PUBLIC KEY-----')
    if (-not $match.Success) { throw "The file is not a PEM public key (BEGIN PUBLIC KEY): $full" }
    $der = [System.Convert]::FromBase64String(($match.Groups[1].Value -replace '\s', ''))
    $ecdsa = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $read = 0
        $ecdsa.ImportSubjectPublicKeyInfo($der, [ref]$read)
        if ($read -ne $der.Length -or $ecdsa.ExportParameters($false).Curve.Oid.Value -ne $CCFChain.SigningCurve) { throw 'it is not an ECDSA P-256 key' }
    }
    catch {
        $ecdsa.Dispose()
        throw "The public key in $full cannot be used: $($_.Exception.Message)"
    }
    return $ecdsa
}

function Get-CCFPublicKeyFingerprint {
    # SHA-256 (lowercase hex) of a public key's SubjectPublicKeyInfo: the value to give as -PublicKeyFingerprint.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][System.Security.Cryptography.ECDsa]$Key)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ConvertTo-CCFHex -Bytes $sha.ComputeHash($Key.ExportSubjectPublicKeyInfo()) }
    finally { $sha.Dispose() }
}

function Read-CCFSigningKey {
    # The private key that New-CCFSigningKey wrote, for this account: its file permissions and DPAPI for the computer.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding()]
    [OutputType([System.Security.Cryptography.ECDsa])]
    param([Parameter(Mandatory = $true)][string]$Path)

    $CCFChain = $script:CCFChain
    if ($IsLinux -or $IsMacOS) { throw 'Signing keys are protected with Windows DPAPI and need Windows.' }
    $full = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
    if (-not [System.IO.File]::Exists($full)) { throw "The signing key file does not exist: $full" }
    try { $bytes = [System.IO.File]::ReadAllBytes($full) }
    catch { throw "The signing key in $full cannot be read by this account: its permissions do not include it. $($_.Exception.Message)" }
    $prefix = $CCFChain.SigningPrefix
    if ($bytes.Length -le $prefix.Length -or [System.Text.Encoding]::ASCII.GetString($bytes, 0, $prefix.Length) -cne [System.Text.Encoding]::ASCII.GetString($prefix)) {
        throw "$full is not a signing key made by New-CCFSigningKey."
    }
    try { $der = [System.Security.Cryptography.ProtectedData]::Unprotect([byte[]]$bytes[$prefix.Length..($bytes.Length - 1)], $CCFChain.SigningEntropy, 'LocalMachine') }
    catch { throw "The signing key in $full cannot be decrypted on this computer. $($_.Exception.Message)" }
    $ecdsa = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $read = 0
        $ecdsa.ImportPkcs8PrivateKey($der, [ref]$read)
        if ($ecdsa.ExportParameters($false).Curve.Oid.Value -ne $CCFChain.SigningCurve) { throw 'it is not an ECDSA P-256 key' }
    }
    catch {
        $ecdsa.Dispose()
        throw "The signing key in $full cannot be used: $($_.Exception.Message)"
    }
    finally { [Array]::Clear($der, 0, $der.Length) }
    return $ecdsa
}

# Permissions for a key file: SYSTEM and Administrators have full control, the given accounts may read, and the
# Administrators own it, so an account that is not an administrator cannot change the permissions to read it.
function Get-CCFKeyFileSecurity {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding()]
    [OutputType([System.Security.AccessControl.FileSecurity])]
    param([System.Security.Principal.SecurityIdentifier[]]$Readers)

    $administrators = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $acl = [System.Security.AccessControl.FileSecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @([System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'), $administrators)) {
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
    }
    foreach ($sid in @($Readers)) {
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, 'Read', 'Allow'))
    }
    $acl.SetOwner($administrators)
    return $acl
}

# Writes the private key: an empty file with its permissions set first, then the key protected for the computer.
function Write-CCFSigningKeyFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding()]
    param([string]$Path, [byte[]]$Pkcs8, [System.Security.Principal.SecurityIdentifier[]]$Signers)

    $CCFChain = $script:CCFChain
    $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
    if ([System.IO.File]::Exists($Path)) { Remove-Item -LiteralPath $Path -Force }
    [System.IO.File]::WriteAllBytes($Path, [byte[]]@())
    Set-Acl -LiteralPath $Path -AclObject (Get-CCFKeyFileSecurity -Readers $Signers)
    $protected = [System.Security.Cryptography.ProtectedData]::Protect($Pkcs8, $CCFChain.SigningEntropy, 'LocalMachine')
    [System.IO.File]::WriteAllBytes($Path, [byte[]]($CCFChain.SigningPrefix + $protected))
}

# Writes the public key as PEM. Everyone may read it; only administrators may change it, so it cannot be replaced
# by a copy that checks forged logs.
function Write-CCFPublicKeyFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding()]
    param([string]$Path, [byte[]]$Spki)

    $base64 = [System.Convert]::ToBase64String($Spki)
    $lines = for ($i = 0; $i -lt $base64.Length; $i += 64) { $base64.Substring($i, [Math]::Min(64, $base64.Length - $i)) }
    $pem = "-----BEGIN PUBLIC KEY-----`n" + ($lines -join "`n") + "`n-----END PUBLIC KEY-----`n"
    $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
    if ([System.IO.File]::Exists($Path)) { Remove-Item -LiteralPath $Path -Force }
    [System.IO.File]::WriteAllBytes($Path, [byte[]]@())
    Set-Acl -LiteralPath $Path -AclObject (Get-CCFKeyFileSecurity -Readers @([System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')))
    [System.IO.File]::WriteAllText($Path, $pem, [System.Text.Encoding]::ASCII)
}

function New-CCFSigningKey {
    <#
    .SYNOPSIS
        Creates the key that signs chained logs: a private key only the signing accounts can read, and a public key anyone can read.

    .DESCRIPTION
        Creates an ECDSA P-256 key pair. The private key goes to -Path, protected for this computer with Windows DPAPI and
        with permissions that let only SYSTEM, the Administrators and the -Signer accounts read it. The public key goes to
        -PublicKeyPath as PEM, readable by every account and writable only by administrators. Initialize-CCFLogger
        -SigningKeyPath then signs every chained line with the private key ("#chain=<hash> #sig=<signature>"), and
        Test-CCFLogChain -PublicKeyPath checks the signatures with the public key alone.
        Create it from an elevated (administrator) session, because the private key's owner must be the Administrators. Windows only.
        Read Docs/Security.md for what this protects against and what it does not. Supports -WhatIf and -Confirm.

    .PARAMETER Path
        The private key file to create, outside the Logs folder.

    .PARAMETER PublicKeyPath
        The public key file to create. Give it to whoever checks the logs.

    .PARAMETER Signer
        Accounts (DOMAIN\user, user, or SIDs) that may read the private key to sign, besides SYSTEM and Administrators,
        for example 'NT AUTHORITY\LOCAL SERVICE' for a service. Accounts that are not listed cannot read it.

    .PARAMETER Force
        Replace existing key files. Logs signed with the old key can then be checked only with the old public key.

    .EXAMPLE
        New-CCFSigningKey -Path 'C:\ProgramData\MyApp\signing.key' -PublicKeyPath 'C:\ProgramData\MyApp\signing.pub' -Signer 'NT AUTHORITY\LOCAL SERVICE'

        Run as administrator. The service signs the logs; any account can check them with the .pub file.

    .EXAMPLE
        Test-CCFLogChain -Path $auditLog -IncludeRotated -PublicKeyPath 'C:\ProgramData\MyApp\signing.pub'

        Checks the signed log with the public key only; the private key is not needed.

    .OUTPUTS
        An object with Path, PublicKeyPath and Fingerprint (SHA-256 of the public key, to pin it with -PublicKeyFingerprint).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$PublicKeyPath,
        [string[]]$Signer,
        [switch]$Force
    )

    $CCFChain = $script:CCFChain
    if ($IsLinux -or $IsMacOS) { throw 'Signing keys are protected with Windows DPAPI and need Windows.' }
    $privateFull = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
    $publicFull = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($PublicKeyPath))
    if ($privateFull -eq $publicFull) { throw 'The private and the public key need different files.' }
    if (-not $Force -and ([System.IO.File]::Exists($privateFull) -or [System.IO.File]::Exists($publicFull))) {
        throw "A signing key file already exists: $privateFull or $publicFull. Replacing it makes the logs signed with it impossible to check with the new key; use -Force to do it anyway."
    }
    $elevated = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $elevated) { throw 'Create the signing key from an elevated (administrator) session: its files must be owned by the Administrators.' }
    # Every account is checked before anything is written.
    $signers = @(Resolve-CCFChainKeyReader -Reader $Signer)
    if (-not $PSCmdlet.ShouldProcess($privateFull, 'Create signing key')) { return }

    $ecdsa = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve]::CreateFromValue($CCFChain.SigningCurve))
    try {
        $pkcs8 = $ecdsa.ExportPkcs8PrivateKey()
        try { Write-CCFSigningKeyFile -Path $privateFull -Pkcs8 $pkcs8 -Signers $signers }
        finally { [Array]::Clear($pkcs8, 0, $pkcs8.Length) }
        Write-CCFPublicKeyFile -Path $publicFull -Spki $ecdsa.ExportSubjectPublicKeyInfo()
        $fingerprint = Get-CCFPublicKeyFingerprint -Key $ecdsa
    }
    finally { $ecdsa.Dispose() }
    return [pscustomobject]@{ Path = $privateFull; PublicKeyPath = $publicFull; Fingerprint = $fingerprint }
}

function New-CCFChainKey {
    <#
    .SYNOPSIS
        Creates the key that signs chained logs, readable only by the account that creates it, or by the accounts given.

    .DESCRIPTION
        Writes 32 random bytes, protected with Windows DPAPI, to -Path, and returns the file. Pass the file to
        Initialize-CCFLogger -ChainKeyPath: every chained line then carries an HMAC with the key (" #mac=" instead of
        " #chain="), so whoever can write the log but cannot read the key cannot add, change or rewrite lines without
        Test-CCFLogChain noticing.
        By default the key is protected for the current account: create it with the account that writes the log.
        Other accounts, including administrators, cannot read it without that account's credentials.
        With -Reader, for logs written by several accounts (a daily account and an administrator account), the key is
        protected for this computer and the file can be read only by those accounts, SYSTEM and Administrators: its
        permissions are what protects it. Any process running as one of those accounts can sign lines, so this
        protects against the other accounts of the computer, not against malware running as a reader.
        A process running as an account that can read the key can use it, so keep anchors (Register-CCFChainAnchor)
        too. Keep the file: without it, logs signed with it cannot be checked. Windows only. Supports -WhatIf and
        -Confirm.

    .PARAMETER Path
        The key file to create, outside the Logs folder.

    .PARAMETER Reader
        Accounts (DOMAIN\user, user, or SIDs) that may read the key, besides the current account, SYSTEM and
        Administrators. The key then works for each of them, on this computer only.

    .PARAMETER Force
        Replace an existing key file. Logs signed with the old key can no longer be checked.

    .EXAMPLE
        New-CCFChainKey -Path 'C:\ProgramData\MyApp\chain.key'
        Initialize-CCFLogger -Chain Audit -ChainKeyPath 'C:\ProgramData\MyApp\chain.key'

        Signs the audit log with a key only this account can read.

    .EXAMPLE
        New-CCFChainKey -Path 'C:\ProgramData\MyApp\chain.key' -Reader "$env:COMPUTERNAME\daily"

        Run as the administrator account: the key works for it and for the daily account, and for no other.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([System.IO.FileInfo])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string[]]$Reader,
        [switch]$Force
    )

    if ($IsLinux -or $IsMacOS) { throw 'Chain keys are protected with Windows DPAPI and need Windows.' }
    $full = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
    if ([System.IO.File]::Exists($full) -and -not $Force) { throw "The chain key file already exists: $full. Replacing it makes the logs signed with it impossible to check; use -Force to do it anyway." }
    # Every account is checked before anything is written.
    $readers = @(Resolve-CCFChainKeyReader -Reader $Reader)
    if (-not $PSCmdlet.ShouldProcess($full, 'Create chain key')) { return }
    Write-CCFChainKeyFile -Path $full -Readers $readers
    return Get-Item -LiteralPath $full
}

# Turns the account names given to -Reader into security identifiers. Throws for an account that does not exist.
function Resolve-CCFChainKeyReader {
    [CmdletBinding()]
    [OutputType([System.Security.Principal.SecurityIdentifier])]
    param([string[]]$Reader)

    foreach ($name in @($Reader | Where-Object { $_ })) {
        try {
            if ($name -match '^S-1-\d+(?:-\d+)+$') { [System.Security.Principal.SecurityIdentifier]::new($name).Translate([System.Security.Principal.NTAccount]) | Out-Null; [System.Security.Principal.SecurityIdentifier]::new($name) }
            else { [System.Security.Principal.NTAccount]::new($name).Translate([System.Security.Principal.SecurityIdentifier]) }
        }
        catch { throw "The account $name does not exist on this computer." }
    }
}

# Writes a new random chain key, protected with DPAPI for the computer (readable only by -Readers, SYSTEM and the
# administrators) or, without readers, for the current user.
function Write-CCFChainKeyFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding()]
    param([string]$Path, [System.Security.Principal.SecurityIdentifier[]]$Readers)

    $CCFChain = $script:CCFChain
    $dpapi = [System.Security.Cryptography.ProtectedData]
    $key = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($key)
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        if ($Readers.Count) {
            # The permissions are set on an empty file first, so the key is never readable by anyone else.
            [System.IO.File]::WriteAllBytes($Path, [byte[]]@())
            $acl = New-Object -TypeName 'System.Security.AccessControl.FileSecurity'
            $acl.SetAccessRuleProtection($true, $false)
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            foreach ($sid in @([System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'), [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'), $me)) {
                $acl.AddAccessRule((New-Object -TypeName 'System.Security.AccessControl.FileSystemAccessRule' -ArgumentList $sid, 'FullControl', 'Allow'))
            }
            foreach ($sid in $Readers) { $acl.AddAccessRule((New-Object -TypeName 'System.Security.AccessControl.FileSystemAccessRule' -ArgumentList $sid, 'Read', 'Allow')) }
            Set-Acl -LiteralPath $Path -AclObject $acl
            $protected = $dpapi::Protect($key, $CCFChain.KeyEntropy, 'LocalMachine')
            [System.IO.File]::WriteAllBytes($Path, [byte[]]($CCFChain.MachineKeyPrefix + $protected))
        }
        else {
            [System.IO.File]::WriteAllBytes($Path, $dpapi::Protect($key, $CCFChain.KeyEntropy, 'CurrentUser'))
        }
    }
    finally { [Array]::Clear($key, 0, $key.Length); $rng.Dispose() }
}

function Register-CCFChainAnchor {
    <#
    .SYNOPSIS
        Runs a script block with every new chain head, to save it where the program that writes the log cannot change it.

    .DESCRIPTION
        After each line of a chained category is written (Initialize-CCFLogger -Chain), the script block receives an
        object with Path, Category, Hash, ChainId and Time (UTC). Save it somewhere the log's writer cannot change:
        an event log, another machine, a message. Test-CCFLogChain -ExpectedLastHash with those objects then finds
        lines deleted from the end, which the chain alone cannot show.
        A failure in the script block never stops logging: it is counted, and Test-CCFHealth reports it.
        With -EventLogSource, each head is written to the Windows Application log (Get-CCFChainAnchor reads them back).
        Any program can write events with a source name, so a forged anchor can raise a false alarm, but cannot hide a
        deleted line.
        With -Category, the registration applies only to those categories, each with its own -MinimumSeconds; without
        it, to every category that has no registration of its own. Without -ScriptBlock or -EventLogSource, removes the
        registration of the given categories, or every registration.

    .PARAMETER ScriptBlock
        The script block. It receives the anchor object as its only argument.

    .PARAMETER EventLogSource
        Write each head to the Windows Application log with this source name. The source does not need to be
        registered; registering it (New-EventLog, as administrator) lets the Event Viewer show the text.

    .PARAMETER EventId
        Event ID for the anchors written with -EventLogSource. Defaults to 1100.

    .PARAMETER Category
        Only these categories, for example 'Vigilancia'. Other categories keep their own registration.

    .PARAMETER MinimumSeconds
        Run it at most once in this many seconds for each log (the default, 0, runs it for every line). The heads
        skipped are not lost: the next one covers them, but lines deleted in between cannot be told apart. Use
        Save-CCFChainAnchor at the end of a task to anchor the last head anyway.

    .EXAMPLE
        Register-CCFChainAnchor -ScriptBlock { param($a) Write-EventLog -LogName Application -Source MyApp -EventId 1000 -Message "$($a.Category) $($a.Hash)" }

        Keeps every head of the chained logs in the Application event log, with your own code.

    .EXAMPLE
        Register-CCFChainAnchor -EventLogSource 'MyApp'

        The same, written by ArgosCCF; read them back with Get-CCFChainAnchor -EventLogSource 'MyApp'.

    .EXAMPLE
        Register-CCFChainAnchor -EventLogSource 'MyApp' -EventId 1101 -Category 'Monitor' -MinimumSeconds 3600

        Anchors the Monitor log at most once an hour; the other categories keep their own registration.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Registers a callback in memory only.')]
    [CmdletBinding(DefaultParameterSetName = 'ScriptBlock')]
    param(
        [Parameter(ParameterSetName = 'ScriptBlock', Position = 0)]
        [scriptblock]$ScriptBlock,

        [Parameter(Mandatory = $true, ParameterSetName = 'EventLog')]
        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')]
        [string]$EventLogSource,

        [Parameter(ParameterSetName = 'EventLog')]
        [ValidateRange(1, 65535)]
        [int]$EventId = 1100,

        [ValidateScript({ foreach ($c in $_) { if (-not (Test-CCFLogName -Name $c)) { throw "Categories must contain only letters, digits, '.', '-' and '_': $c" } }; $true })]
        [string[]]$Category,

        [ValidateRange(0, 86400)][int]$MinimumSeconds = 0
    )
    $CCFChain = $script:CCFChain
    $keys = if ($Category) { @($Category) } else { @('*') }
    $CCFChain.AnchorLast = @{}
    if ($PSCmdlet.ParameterSetName -eq 'ScriptBlock' -and $null -eq $ScriptBlock) {
        if ($Category) { foreach ($key in $keys) { $CCFChain.Anchors.Remove($key) } } else { $CCFChain.Anchors = @{} }
        return
    }
    $eventLog = $null
    if ($PSCmdlet.ParameterSetName -eq 'EventLog') {
        if (($IsLinux -or $IsMacOS) -and $CCFChain.AnchorStore -ne 'Memory') { throw 'Anchors in the event log need Windows.' }
        $eventLog = @{ Source = $EventLogSource; EventId = $EventId }
        # Defined here, so it runs in the module and sees its commands; the target comes as the second argument.
        $ScriptBlock = {
            param($Anchor, $Target)
            if (-not (Write-CCFAnchorEvent -Source $Target.Source -EventId $Target.EventId -Message (ConvertTo-CCFAnchorMessage -Anchor $Anchor))) { throw "The event log did not accept the anchor of $($Anchor.Path)." }
        }
    }
    foreach ($key in $keys) { $CCFChain.Anchors[$key] = @{ ScriptBlock = $ScriptBlock; Seconds = $MinimumSeconds; EventLog = $eventLog } }
}

function Get-CCFChainAnchorTarget {
    <#
    .SYNOPSIS
        The anchor registration that applies to a category, or $null.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$Category)
    $CCFChain = $script:CCFChain
    $registration = $CCFChain.Anchors[$Category]
    if ($null -eq $registration) { $registration = $CCFChain.Anchors['*'] }
    return $registration
}

function Save-CCFChainAnchor {
    <#
    .SYNOPSIS
        Anchors the current head of the chained logs now, whatever -MinimumSeconds says.

    .DESCRIPTION
        For each chained category of the session (or the ones given), passes the last hash of its log to its
        Register-CCFChainAnchor registration, and returns Category, Path and Hash of what it anchored. Use it at the
        end of a task that anchors at most once in a while, so lines deleted after the last anchor still show.

    .PARAMETER Category
        Only these categories. By default, every chained category (Initialize-CCFLogger -Chain).

    .PARAMETER EventLogSource
        Write the heads to the Windows Application log with this source name, now, without a registration in this
        process (see Register-CCFChainAnchor). Use it after writing a batch of lines, from any process, to anchor
        the log's head. Heads are written in the same format that Get-CCFChainAnchor reads.

    .PARAMETER EventId
        The event ID of those anchors. Defaults to 1100.

    .EXAMPLE
        Save-CCFChainAnchor -Category 'Monitor'

        Anchors the head of CCF_Monitor.log now.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string[]]$Category,
        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')]
        [string]$EventLogSource,
        [ValidateRange(1, 65535)]
        [int]$EventId = 1100
    )
    $CCFChain = $script:CCFChain
    $CCFLog = $script:CCFLog
    if ($EventLogSource -and ($IsLinux -or $IsMacOS) -and $CCFChain.AnchorStore -ne 'Memory') { throw 'Anchors in the event log need Windows.' }
    $categories = if ($Category) { @($Category) } else { @($CCFChain.Categories) }
    foreach ($name in $categories) {
        # With -EventLogSource the head is written now, so this process needs no registration for it.
        if (-not $EventLogSource -and $null -eq (Get-CCFChainAnchorTarget -Category $name)) { continue }
        $file = if ($name -eq 'System') { $CCFLog.CurrentLogFile } else { Join-Path (Get-CCFPath -Target 'Logs') "CCF_${name}.log" }
        if (-not $file -or -not [System.IO.File]::Exists($file)) { continue }
        $hash = Get-CCFLastChainHash -Path $file
        if ($hash -eq $CCFChain.Genesis) { continue }
        if ($EventLogSource) {
            $anchor = [pscustomobject]@{ Path = $file; Category = $name; Hash = $hash; ChainId = $CCFChain.Id; Time = [DateTime]::UtcNow }
            if (-not (Write-CCFAnchorEvent -Source $EventLogSource -EventId $EventId -Message (ConvertTo-CCFAnchorMessage -Anchor $anchor))) { throw "The event log did not accept the anchor of $file." }
        }
        else { Invoke-CCFChainAnchor -Path $file -Category $name -Hash $hash -Force }
        [pscustomobject]@{ Category = $name; Path = $file; Hash = $hash }
    }
}

# Anchors in the event log: "ArgosCCF anchor v2 Category=<c> ChainId=<id or -> Hash=<hex> File=<name> Folder=<key>".
# The folder key (8 hex digits of the SHA-256 of the folder's full path) tells apart logs with the same name in other
# folders, such as another copy of the same program. Version 1 anchors, without it, are still read.
$script:CCFChain.AnchorMessageRegex = [regex]'^ArgosCCF anchor v[12] Category=(?<c>[A-Za-z0-9._-]+) ChainId=(?<i>[A-Za-z0-9._-]+) Hash=(?<h>[0-9a-f]{64}) File=(?<f>[A-Za-z0-9._-]+)(?: Folder=(?<d>[0-9a-f]{8}))?$'

function Get-CCFFolderKey {
    <#
    .SYNOPSIS
        Short key of the folder of a file: 8 hex digits of the SHA-256 of its full path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$Path)
    $folder = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/')
    if (-not ($IsLinux -or $IsMacOS)) { $folder = $folder.ToUpperInvariant() }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($folder)), 0, 4).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function ConvertTo-CCFAnchorMessage {
    <#
    .SYNOPSIS
        Text of an anchor written to the event log.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)]$Anchor)
    $id = if ($Anchor.ChainId) { $Anchor.ChainId } else { '-' }
    return "ArgosCCF anchor v2 Category=$($Anchor.Category) ChainId=$id Hash=$($Anchor.Hash) File=$([System.IO.Path]::GetFileName($Anchor.Path)) Folder=$(Get-CCFFolderKey -Path $Anchor.Path)"
}

function ConvertFrom-CCFAnchorMessage {
    <#
    .SYNOPSIS
        The anchor in an event log message, or $null when the message is not one.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyString()][string]$Message, [datetime]$Time)
    $CCFChain = $script:CCFChain
    $m = $CCFChain.AnchorMessageRegex.Match("$Message".Trim())
    if (-not $m.Success) { return $null }
    $id = if ($m.Groups['i'].Value -eq '-') { '' } else { $m.Groups['i'].Value }
    return [pscustomobject]@{ File = $m.Groups['f'].Value; Folder = $m.Groups['d'].Value; Category = $m.Groups['c'].Value; Hash = $m.Groups['h'].Value; ChainId = $id; Time = $Time.ToUniversalTime() }
}

$script:CCFChain.EventLogType = $null
# Where anchors go: 'EventLog', or 'Memory' (Set-CCFAnchorStore), for tests that must not write events.
$script:CCFChain.AnchorStore = 'EventLog'
$script:CCFChain.AnchorMemory = [System.Collections.Generic.List[object]]::new()

function Write-CCFAnchorEvent {
    <#
    .SYNOPSIS
        Writes one anchor message to the anchor store: the Application log, or memory.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Source, [int]$EventId, [string]$Message)
    $CCFChain = $script:CCFChain
    if ($CCFChain.AnchorStore -eq 'Memory') {
        $CCFChain.AnchorMemory.Add([pscustomobject]@{ Source = $Source; EventId = $EventId; Message = $Message; Time = [datetime]::Now })
        return $true
    }
    return (Write-CCFEventLogEntry -Source $Source -EventId $EventId -Message $Message)
}

function Read-CCFAnchorEvent {
    <#
    .SYNOPSIS
        Reads anchor messages from the anchor store, newest first: Message, Time (local) and EventId.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: the callers throw on other systems first.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Source, [int[]]$EventId, [datetime]$Since = [datetime]::MinValue, [int]$MaxEvents = 5000)
    $CCFChain = $script:CCFChain
    if ($CCFChain.AnchorStore -eq 'Memory') {
        $found = @($CCFChain.AnchorMemory | Where-Object { $_.Source -eq $Source -and (-not $EventId -or $EventId -contains $_.EventId) -and $_.Time -ge $Since })
        [array]::Reverse($found)
        $found | Select-Object -First $MaxEvents
        return
    }
    # XPath by provider name works whether or not the source is registered.
    $conditions = "Provider[@Name='$Source']"
    if ($EventId) { $conditions += ' and (' + (@($EventId | ForEach-Object { "EventID=$_" }) -join ' or ') + ')' }
    if ($Since -gt [datetime]::MinValue) { $conditions += " and TimeCreated[@SystemTime>='$($Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'))']" }
    $events = @()
    try { $events = @(Get-WinEvent -LogName 'Application' -FilterXPath "*[System[$conditions]]" -MaxEvents $MaxEvents -ErrorAction Stop) }
    catch { if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }
    foreach ($entry in $events) {
        $message = if ($entry.Properties.Count) { "$($entry.Properties[0].Value)" } else { "$($entry.Message)" }
        [pscustomobject]@{ Message = $message; Time = $entry.TimeCreated; EventId = $entry.Id }
    }
}

function Set-CCFAnchorStore {
    <#
    .SYNOPSIS
        Chooses where anchors go: the Windows Application log (the default) or memory, for tests.

    .DESCRIPTION
        With -Store Memory, Write-CCFAnchor, Register-CCFChainAnchor -EventLogSource and the commands that read
        anchors (Get-CCFAnchor, Get-CCFChainAnchor, Test-CCFLogChain -EventLogSource) use a list in memory instead of
        the event log, for this session only. Switching to Memory, or -Clear, empties the list.

    .PARAMETER Store
        EventLog or Memory.

    .PARAMETER Clear
        Empty the anchors kept in memory.

    .EXAMPLE
        Set-CCFAnchorStore -Store Memory

        The tests of a program write and read anchors without touching the event log.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Changes a setting in memory only.')]
    [CmdletBinding()]
    param(
        [ValidateSet('EventLog', 'Memory')][string]$Store = 'EventLog',
        [switch]$Clear
    )
    $CCFChain = $script:CCFChain
    if ($Clear -or ($Store -eq 'Memory' -and $CCFChain.AnchorStore -ne 'Memory')) { $CCFChain.AnchorMemory = [System.Collections.Generic.List[object]]::new() }
    $CCFChain.AnchorStore = $Store
}

function Write-CCFAnchor {
    <#
    .SYNOPSIS
        Writes an anchor of your own to the Windows Application log: a kind and a text, with your source and event ID.

    .DESCRIPTION
        Writes "<Kind> <Text>" as an information event with the source and event ID you choose, and returns $true when
        the event log accepted it. Use it to keep, out of reach of the program that wrote them, hashes and
        identifiers that are not log heads: the hash of a report, of a settings file, a heartbeat. Get-CCFAnchor
        reads them back. The source does not need to be registered. The text is not redacted: write hashes and
        identifiers, never secrets. Line breaks and control characters are removed. Windows only (or the memory
        store, see Set-CCFAnchorStore).

    .PARAMETER Source
        The event source name, for example 'MyApp'.

    .PARAMETER EventId
        The event ID; one per kind lets readers filter by ID.

    .PARAMETER Kind
        What the anchor is: letters, digits, '.', '-' and '_'.

    .PARAMETER Text
        The text: a hash, a name, a time.

    .EXAMPLE
        Write-CCFAnchor -Source 'MyApp' -EventId 1001 -Kind 'report' -Text "20261126-101500 $hash"

        Keeps the hash of a report in the Application log.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')][string]$Source,
        [Parameter(Mandatory = $true)][ValidateRange(1, 65535)][int]$EventId,
        [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9._-]{1,64}$')][string]$Kind,
        [AllowEmptyString()][ValidateLength(0, 30000)][string]$Text = ''
    )
    $CCFChain = $script:CCFChain
    if (($IsLinux -or $IsMacOS) -and $CCFChain.AnchorStore -ne 'Memory') { throw 'Anchors in the event log need Windows.' }
    $clean = ConvertTo-CCFLogText -Text $Text
    $message = if ($clean) { "$Kind $clean" } else { $Kind }
    try { return [bool](Write-CCFAnchorEvent -Source $Source -EventId $EventId -Message $message) }
    catch { Write-Verbose "The anchor was not written: $($_.Exception.Message)"; return $false }
}

function Get-CCFAnchor {
    <#
    .SYNOPSIS
        Reads anchors written with Write-CCFAnchor (or in its "<kind> <text>" format by any program).

    .DESCRIPTION
        Returns Time (local), Kind, Text, EventId and Source for each event of the source, oldest first. Anchors
        written by other programs in the same format, one word for the kind and the text after a space, are read too.
        Remember that any program can write events with any source name: compare anchors with what they anchor.

    .PARAMETER Source
        The event source name.

    .PARAMETER EventId
        Only these event IDs.

    .PARAMETER Kind
        Only these kinds.

    .PARAMETER Since
        Only anchors written at or after this time.

    .PARAMETER MaxEvents
        The most recent events to read. Defaults to 5000.

    .EXAMPLE
        Get-CCFAnchor -Source 'MyApp' -EventId 1001 -Kind 'report' -Since (Get-Date).AddDays(-30)

        The report anchors of the last 30 days.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')][string]$Source,
        [ValidateRange(1, 65535)][int[]]$EventId,
        [string[]]$Kind,
        [datetime]$Since = [datetime]::MinValue,
        [ValidateRange(1, 1000000)][int]$MaxEvents = 5000
    )
    $CCFChain = $script:CCFChain
    if (($IsLinux -or $IsMacOS) -and $CCFChain.AnchorStore -ne 'Memory') { throw 'Anchors in the event log need Windows.' }
    $anchors = foreach ($entry in @(Read-CCFAnchorEvent -Source $Source -EventId $EventId -Since $Since -MaxEvents $MaxEvents)) {
        $parts = "$($entry.Message)".Trim() -split ' ', 2
        if ($Kind -and $Kind -notcontains $parts[0]) { continue }
        $text = if ($parts.Count -gt 1) { $parts[1] } else { '' }
        [pscustomobject]@{ Time = $entry.Time; Kind = $parts[0]; Text = $text; EventId = $entry.EventId; Source = $Source }
    }
    $anchors | Sort-Object Time
}

function Write-CCFEventLogEntry {
    <#
    .SYNOPSIS
        Writes an information event to the Application log with a source name that may not be registered.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Source, [int]$EventId, [string]$Message)
    $CCFChain = $script:CCFChain
    if ($null -eq $CCFChain.EventLogType) {
        $CCFChain.EventLogType = Add-Type -PassThru -Namespace 'ArgosCCF' -Name 'EventLogApi' -MemberDefinition @'
[DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr RegisterEventSourceW(string server, string source);
[DllImport("advapi32.dll", SetLastError = true)] public static extern bool DeregisterEventSource(IntPtr handle);
[DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool ReportEventW(IntPtr handle, ushort type, ushort category, uint eventId, IntPtr sid, ushort count, uint size, string[] strings, IntPtr data);
'@
    }
    $handle = $CCFChain.EventLogType::RegisterEventSourceW($null, $Source)
    if ($handle -eq [IntPtr]::Zero) { return $false }
    try { return [bool]$CCFChain.EventLogType::ReportEventW($handle, 4, 0, [uint32]$EventId, [IntPtr]::Zero, 1, 0, [string[]]@($Message), [IntPtr]::Zero) }
    finally { $null = $CCFChain.EventLogType::DeregisterEventSource($handle) }
}

function Get-CCFChainAnchor {
    <#
    .SYNOPSIS
        Reads the chain anchors that Register-CCFChainAnchor -EventLogSource wrote to the Windows Application log.

    .DESCRIPTION
        Returns one object per anchor, oldest first, with File, Folder, Category, Hash, ChainId and Time (UTC). Pass
        them to Test-CCFLogChain -ExpectedLastHash: with their time, anchors of copies that rotation or Remove-CCFOldLog
        deleted are not required. Filter by -Path (the log file: its name and its folder), -Category, -ChainId and
        -File, so the anchors of one log are checked against it, and not those of a log with the same name in another
        folder. Events with the same source and ID that are not anchors are ignored.

    .PARAMETER EventLogSource
        The source name passed to Register-CCFChainAnchor.

    .PARAMETER EventId
        The event ID passed to Register-CCFChainAnchor. Defaults to 1100.

    .PARAMETER Path
        Only anchors of this log file. Anchors written before version 2.2.0 carry the file name but not the folder,
        and are matched by name.

    .PARAMETER Category
        Only anchors of this log category, for example Audit.

    .PARAMETER ChainId
        Only anchors with this chain identifier (Initialize-CCFLogger -ChainId).

    .PARAMETER File
        Only anchors of this log file name, for example CCF_Audit.log, in any folder.

    .PARAMETER MaxEvents
        The most recent events to read. Defaults to 5000.

    .EXAMPLE
        $anchors = Get-CCFChainAnchor -EventLogSource 'MyApp' -Path $auditLog
        Test-CCFLogChain -Path $auditLog -IncludeRotated -ExpectedLastHash $anchors

        Checks the audit log and that no anchored line is missing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleCommands', '', Justification = 'Windows only: it throws on other systems first.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')]
        [string]$EventLogSource,
        [ValidateRange(1, 65535)][int]$EventId = 1100,
        [string]$Path,
        [string]$Category,
        [string]$ChainId,
        [string]$File,
        [ValidateRange(1, 1000000)][int]$MaxEvents = 5000
    )
    $CCFChain = $script:CCFChain
    if (($IsLinux -or $IsMacOS) -and $CCFChain.AnchorStore -ne 'Memory') { throw 'Anchors in the event log need Windows.' }
    $folder = ''
    if ($Path) {
        $full = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
        $File = [System.IO.Path]::GetFileName($full)
        $folder = Get-CCFFolderKey -Path $full
    }
    $anchors = foreach ($entry in @(Read-CCFAnchorEvent -Source $EventLogSource -EventId $EventId -MaxEvents $MaxEvents)) {
        $a = ConvertFrom-CCFAnchorMessage -Message $entry.Message -Time $entry.Time
        if ($null -eq $a) { continue }
        if ($Category -and $a.Category -ne $Category) { continue }
        if ($PSBoundParameters.ContainsKey('ChainId') -and $a.ChainId -ne $ChainId) { continue }
        if ($File -and $a.File -ne $File) { continue }
        if ($folder -and $a.Folder -and $a.Folder -ne $folder) { continue }
        $a
    }
    $anchors | Sort-Object Time
}

function Invoke-CCFChainAnchor {
    <#
    .SYNOPSIS
        Passes a new chain head to the Register-CCFChainAnchor registration of its category.
    #>
    [CmdletBinding()]
    param([string]$Path, [string]$Category, [string]$Hash, [switch]$Force)
    $CCFChain = $script:CCFChain
    $registration = Get-CCFChainAnchorTarget -Category $Category
    if ($null -eq $registration -or -not $Hash) { return }
    $now = [DateTime]::UtcNow
    $last = $CCFChain.AnchorLast[$Path]
    if (-not $Force -and $registration.Seconds -gt 0 -and $null -ne $last -and ($now - $last).TotalSeconds -lt $registration.Seconds) { return }
    try {
        $anchor = [pscustomobject]@{ Path = $Path; Category = $Category; Hash = $Hash; ChainId = $CCFChain.Id; Time = $now }
        $null = Invoke-Command -ScriptBlock $registration.ScriptBlock -ArgumentList $anchor, $registration.EventLog -ErrorAction Stop
        $CCFChain.AnchorLast[$Path] = $now
    }
    catch {
        $CCFChain.AnchorFailures++
        Write-Verbose "The chain anchor failed: $($_.Exception.Message)"
    }
}

# Marks a verification result invalid. Code is stable (see Docs/Verification-Codes.md) so a caller can write its own
# message; Reason is the English text; Data holds the details the code describes; BrokenAt is where the break is.
function Set-CCFChainFailure {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Changes the result object it is given only.')]
    [CmdletBinding()]
    param([System.Collections.IDictionary]$Result, [string]$Code, [string]$Reason, [hashtable]$Data = @{}, [string]$BrokenAt)

    $Result.Valid = $false
    $Result.ReasonCode = $Code
    $Result.Reason = $Reason
    $Result.ReasonData = [pscustomobject]$Data
    if ($BrokenAt) { $Result.BrokenAt = $BrokenAt }
}

function Test-CCFLogChain {
    <#
    .SYNOPSIS
        Checks that nobody has changed, inserted or deleted lines of a log written with Initialize-CCFLogger -Chain.

    .DESCRIPTION
        Recomputes the hash of every chained line from the one before. Returns Path, Entries (chained lines),
        Valid, BrokenAt (the first line number that does not match, or $null), Reason, ReasonCode and ReasonData
        (a stable code for the reason and its details, to write your own message; see Docs/Verification-Codes.md),
        LastHash and ChainId (the
        identifier of the last line), ArchivedUntil, MissingHashes, ExternalHashes, KeyedEntries (lines signed with a
        chain key) and ClockWarnings (lines whose time is earlier than the line before by more than
        -ClockToleranceSeconds: the clock was set back, which can hide when something happened; they do not make the
        log invalid, since clocks are also corrected legitimately). Lines written
        before the chain was enabled are skipped; an unchained line after a chained one breaks the chain.
        With -IncludeRotated the rotated copies (.N down to .1) are checked first and the chain must run across
        them from the start; otherwise the first chained line of the file is taken as given, because the line
        before it is in a rotated copy. When rotation deleted the oldest copy, the copy left starts from the hash
        recorded in its first line, and ArchivedUntil is the time of the last line deleted.
        The chain only proves something together with hashes kept where the log's writer cannot change them: whoever
        can write the file can also rewrite it and compute new hashes. ExternalHashes is how many were checked;
        with 0, Valid only means the file is consistent. Deleting the last lines is not visible either: compare LastHash with a
        copy kept elsewhere (-ExpectedLastHash).

    .PARAMETER Path
        The log file, for example the path of CCF_Audit.log.

    .PARAMETER IncludeRotated
        Also check the rotated copies and the link between them.

    .PARAMETER ExpectedLastHash
        Last hashes saved earlier (Get-CCFLogChainHead), one or several: strings, or objects with Hash and Time (when the
        hash was saved). A hash saved before the last line of a copy that rotation deleted is not required any more.
        With plain strings, every hash must still be in the log. If the chain no longer contains any of
        them, lines were deleted or the log was rewritten. With hashes saved over time, a forged later copy
        cannot hide that an earlier one is gone.

    .PARAMETER EventLogSource
        Also check the anchors that Register-CCFChainAnchor -EventLogSource wrote for this file (Get-CCFChainAnchor,
        filtered by the file, its folder and -ChainId when given). Windows only.

    .PARAMETER EventId
        The event ID of those anchors. Defaults to 1100.

    .PARAMETER ChainKeyPath
        The key file the log was signed with (New-CCFChainKey). Without it, the key given to Initialize-CCFLogger
        in this session is used. A log with signed lines cannot be checked without the key. With the key, the last
        line must be signed and no unsigned line may follow a signed one, so the log cannot be rewritten without it.

    .PARAMETER PublicKeyPath
        Public key files (New-CCFSigningKey) that check the signed lines. Only the public key is needed: anyone can
        check, and no one can sign with it. Without it, the public part of this session's signing key is used. A
        signed log cannot be checked without a public key, and a log whose last lines are not signed fails (as with a
        chain key). The copy of the public key you check with must come from a place the writer cannot change:
        administrators are the only ones who can change the file (see Docs/Security.md).

    .PARAMETER PublicKeyFingerprint
        The SHA-256 of the public key you trust (New-CCFSigningKey returns it). Only a key with this fingerprint checks
        the log, so a replaced public key file is detected.

    .PARAMETER ClockToleranceSeconds
        How far back the time of a line may be from the line before without a clock warning. Defaults to 5: lines
        from several processes can reach the file a little out of order.

    .PARAMETER ChainId
        The identifier this log must carry (Initialize-CCFLogger -ChainId). From the first line that has one,
        every line must have this one: a line written by another program, or by another copy of the same
        program, breaks the chain. Keep the identifier where the log's writer cannot change it, and pass only
        the saved hashes that belong to it: an identifier read from the log itself proves nothing.

    .EXAMPLE
        Test-CCFLogChain -Path (Join-Path (Get-CCFPath -Target Logs) 'CCF_Audit.log') -IncludeRotated

        Checks the whole audit history.

    .EXAMPLE
        Test-CCFLogChain -Path $auditLog -IncludeRotated -EventLogSource 'MyApp' -ChainKeyPath 'C:\ProgramData\MyApp\chain.key'

        Checks the signed audit log and that none of the heads kept in the event log is missing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$IncludeRotated,
        [object[]]$ExpectedLastHash,
        [ValidatePattern('^[A-Za-z0-9._-]{1,64}$')]
        [string]$ChainId,
        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')]
        [string]$EventLogSource,
        [ValidateRange(1, 65535)][int]$EventId = 1100,
        [string]$ChainKeyPath,
        [string[]]$PublicKeyPath,
        [string]$PublicKeyFingerprint,
        [ValidateRange(0, 86400)][int]$ClockToleranceSeconds = 5
    )
    $CCFChain = $script:CCFChain
    $key = if ($ChainKeyPath) { Unprotect-CCFChainKey -Path $ChainKeyPath } else { $CCFChain.Key }
    # Signed lines are checked with the public keys given, or with the public part of this session's signing key.
    $publicKeys = @(if ($PublicKeyPath) { $PublicKeyPath | ForEach-Object { Read-CCFPublicKey -Path $_ } } elseif ($CCFChain.Signer) { $CCFChain.Signer })
    if ($PublicKeyFingerprint) {
        $publicKeys = @($publicKeys | Where-Object { (Get-CCFPublicKeyFingerprint -Key $_) -eq $PublicKeyFingerprint.ToLowerInvariant() })
        if (-not $publicKeys.Count) { throw 'No public key has the expected fingerprint (see New-CCFSigningKey).' }
    }
    if ($EventLogSource) {
        $filter = @{ EventLogSource = $EventLogSource; EventId = $EventId; Path = $Path }
        if ($ChainId) { $filter.ChainId = $ChainId }
        $ExpectedLastHash = @($ExpectedLastHash) + @(Get-CCFChainAnchor @filter)
    }
    $files = @()
    if ($IncludeRotated) {
        for ($i = 100; $i -ge 1; $i--) { if ([System.IO.File]::Exists("$Path.$i")) { $files += "$Path.$i" } }
    }
    if ([System.IO.File]::Exists($Path)) { $files += $Path }
    $result = [ordered]@{ Path = $Path; Entries = 0; Valid = $true; BrokenAt = $null; Reason = ''; ReasonCode = ''; ReasonData = $null; LastHash = $null; ChainId = ''; ArchivedUntil = $null; MissingHashes = @(); ExternalHashes = 0; KeyedEntries = 0; ClockWarnings = @(); ClockWarningData = @() }
    # Copies deleted by rotation: the oldest copy left may start from the last hash of one of them.
    $starts = @{}
    Read-CCFArchivedUntil -Files $files -Signed:([bool]($ChainKeyPath -or $publicKeys.Count)) -Starts $starts -Result $result
    $clock = [System.Collections.Generic.List[string]]::new()
    $clockData = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $chain = Test-CCFChainSequence -Files $files -Key $key -PublicKeys $publicKeys -ChainId $ChainId -ClockToleranceSeconds $ClockToleranceSeconds -IncludeRotated:$IncludeRotated -Starts $starts -Seen $seen -Clock $clock -ClockData $clockData -Result $result
    if (-not $chain.Completed) { return [pscustomobject]$result }
    $missing = @(Get-CCFMissingHash -ExpectedLastHash $ExpectedLastHash -Seen $seen -Starts $starts -ArchivedUntil $result.ArchivedUntil)
    $result.MissingHashes = $missing
    $result.ExternalHashes = @($ExpectedLastHash | Where-Object { $_ }).Count
    $result.ClockWarnings = $clock.ToArray()
    $result.ClockWarningData = $clockData.ToArray()
    if (($ChainKeyPath -or $publicKeys.Count) -and $result.Entries -gt 0 -and -not $chain.LastKeyed) {
        Set-CCFChainFailure -Result $result -Code 'LastLinesNotSigned' -Reason 'The last lines are not signed with the chain key: the log was rewritten without it.'
    }
    if ($ChainId -and $result.Entries -gt 0 -and -not $result.ChainId) {
        Set-CCFChainFailure -Result $result -Code 'ChainIdMissing' -Reason 'No line carries the expected identifier.' -Data @{ ExpectedChainId = $ChainId }
    }
    if ($missing.Count) {
        Set-CCFChainFailure -Result $result -Code 'MissingAnchoredHash' -Reason 'The saved last hash is no longer in the log: lines were deleted or the log was rewritten.' -Data @{ MissingHashes = $missing }
    }
    return [pscustomobject]$result
}

# Reads the archive lines of the rotated copies: where each copy starts, and the time of the last line that rotation deleted.
function Read-CCFArchivedUntil {
    [CmdletBinding()]
    param([string[]]$Files, [bool]$Signed, [hashtable]$Starts, [System.Collections.IDictionary]$Result)

    $CCFChain = $script:CCFChain
    foreach ($file in $Files) {
        foreach ($line in [System.IO.File]::ReadAllLines($file, [System.Text.Encoding]::UTF8)) {
            if (-not $line.Contains('[CHAIN] Archived ')) { continue }
            $part = Split-CCFChainLine -Line $line
            # Only chained lines count (and signed ones when a key is required).
            if (-not $part.Hash -or ($Signed -and -not $part.Keyed)) { continue }
            $m = $CCFChain.ArchiveRegex.Match($part.Text)
            if (-not $m.Success) { continue }
            $Starts[$m.Groups['hash'].Value] = $true
            $until = [datetime]::MinValue
            if ([datetime]::TryParse($m.Groups['time'].Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$until)) {
                if ($null -eq $Result.ArchivedUntil -or $until -gt $Result.ArchivedUntil) { $Result.ArchivedUntil = $until }
            }
        }
    }
}

# Checks every chained line in order: its hash against the one before, the identifier, the signature and the clock.
# Stops at the first line that breaks the chain (Result says where and why) and then returns Completed = $false.
function Test-CCFChainSequence {
    <#
    .SYNOPSIS
        Checks every chained line in order, each with the key that applies to it: the chain key for HMAC lines, the
        public keys for signed lines.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Files,
        [object]$Key,
        [object[]]$PublicKeys,
        [string]$ChainId,
        [int]$ClockToleranceSeconds,
        [switch]$IncludeRotated,
        [hashtable]$Starts,
        [hashtable]$Seen,
        [System.Collections.Generic.List[string]]$Clock,
        [System.Collections.Generic.List[object]]$ClockData,
        [System.Collections.IDictionary]$Result
    )

    $CCFChain = $script:CCFChain
    $lastTime = $null
    $lastKeyed = $false
    $keyKind = $null
    $previous = if ($IncludeRotated) { $CCFChain.Genesis } else { $null }
    foreach ($file in $Files) {
        $number = 0
        foreach ($line in [System.IO.File]::ReadAllLines($file, [System.Text.Encoding]::UTF8)) {
            $number++
            if ($line -eq '') { continue }
            $part = Split-CCFChainLine -Line $line
            $where = "${file}:$number"
            $place = @{ File = $file; Line = $number }
            if (-not $part.Hash) {
                if ($null -ne $Result.LastHash) {
                    Set-CCFChainFailure -Result $Result -Code 'LineWithoutHash' -Reason 'A line without a chain hash follows chained lines: it was added or changed.' -BrokenAt $where -Data $place
                    return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
                }
                continue
            }
            if ($part.Kind -eq 'mac' -and -not $Key) {
                Set-CCFChainFailure -Result $Result -Code 'ChainKeyRequired' -Reason 'The log is signed with a chain key: pass -ChainKeyPath (only the account that created the key can read it).' -BrokenAt $where -Data $place
                return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
            }
            if ($part.Kind -eq 'sig' -and -not $PublicKeys) {
                Set-CCFChainFailure -Result $Result -Code 'PublicKeyRequired' -Reason 'The log is signed with a signing key: pass -PublicKeyPath (the public key is enough to check it).' -BrokenAt $where -Data $place
                return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
            }
            if ($part.Keyed -and $null -ne $keyKind -and $part.Kind -ne $keyKind) {
                Set-CCFChainFailure -Result $Result -Code 'MixedSigningKinds' -Reason 'The log mixes lines signed with a chain key and lines signed with a signing key: two different setups wrote it.' -BrokenAt $where -Data $place
                return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
            }
            if (-not $part.Keyed -and $Result.KeyedEntries -gt 0) {
                Set-CCFChainFailure -Result $Result -Code 'UnsignedLineAfterSigned' -Reason 'An unsigned line follows signed lines: it was written by someone without the chain key.' -BrokenAt $where -Data $place
                return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
            }
            $lineKey = if ($part.Kind -eq 'mac') { $Key } else { $null }
            $first = $IncludeRotated -and $Result.Entries -eq 0 -and $null -eq $Result.LastHash
            $fromArchive = $first -and @($Starts.Keys | Where-Object { (Get-CCFChainHash -Previous $_ -Line $part.Text -Key $lineKey) -eq $part.Hash }).Count
            $computed = if ($null -ne $previous) { Get-CCFChainHash -Previous $previous -Line $part.Text -Key $lineKey } else { $null }
            if (-not $fromArchive -and $null -ne $previous -and $computed -ne $part.Hash) {
                Set-CCFChainFailure -Result $Result -Code 'HashMismatch' -Reason 'The hash does not match the line and the one before it: this line, or one before it, was changed, inserted or deleted.' -BrokenAt $where -Data @{ File = $file; Line = $number; StoredHash = $part.Hash; ComputedHash = $computed }
                return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
            }
            # A signed line whose hash was recomputed by someone without the signing key: the signature does not match.
            if ($part.Kind -eq 'sig' -and -not (Test-CCFLineSignature -Hash $part.Hash -Text $part.Text -Signature $part.Signature -PublicKeys $PublicKeys)) {
                Set-CCFChainFailure -Result $Result -Code 'SignatureInvalid' -Reason 'The signature of the line does not match the public key: it was not written with the signing key, or it was changed.' -BrokenAt $where -Data @{ File = $file; Line = $number; Hash = $part.Hash }
                return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
            }
            $lineId = Get-CCFChainLineId -Text $part.Text
            if ($ChainId -and $lineId -ne $ChainId -and ($lineId -or $Result.ChainId)) {
                Set-CCFChainFailure -Result $Result -Code 'ChainIdMismatch' -Reason 'The line does not carry the expected identifier: it was written by another program or another copy.' -BrokenAt $where -Data @{ File = $file; Line = $number; ExpectedChainId = $ChainId; FoundChainId = $lineId }
                return [pscustomobject]@{ Completed = $false; LastKeyed = $lastKeyed }
            }
            $Result.ChainId = $lineId
            $time = Get-CCFLineTime -Line $part.Text
            if ($null -ne $time) {
                if ($null -ne $lastTime -and ($lastTime - $time).TotalSeconds -gt $ClockToleranceSeconds) {
                    $seconds = [int]($lastTime - $time).TotalSeconds
                    $Clock.Add("${file}:${number}: $seconds seconds earlier than the line before")
                    $ClockData.Add([pscustomobject]@{ Code = 'ClockBackwards'; File = $file; Line = $number; Seconds = $seconds })
                }
                if ($null -eq $lastTime -or $time -gt $lastTime) { $lastTime = $time }
            }
            if ($part.Keyed) {
                $Result.KeyedEntries++
                if ($null -eq $keyKind) { $keyKind = $part.Kind }
            }
            $lastKeyed = $part.Keyed
            $previous = $part.Hash
            $Seen[$part.Hash] = $true
            $Result.LastHash = $part.Hash
            $Result.Entries++
        }
    }
    return [pscustomobject]@{ Completed = $true; LastKeyed = $lastKeyed }
}

# The saved last hashes that the log no longer contains. Hashes of rotated copies that were deleted do not count.
function Get-CCFMissingHash {
    [CmdletBinding()]
    param([object[]]$ExpectedLastHash, [hashtable]$Seen, [hashtable]$Starts, [object]$ArchivedUntil)

    foreach ($expected in @($ExpectedLastHash | Where-Object { $_ })) {
        $hash = if ($expected -is [string]) { $expected } else { "$($expected.Hash)" }
        # The last hash of a deleted copy is recorded in its archive line: it was there.
        if ($Seen.ContainsKey($hash) -or $Starts.ContainsKey($hash)) { continue }
        # Saved before the end of a copy that rotation deleted: it went with that copy.
        # Line times have milliseconds: a hash saved within the same millisecond is compared at that precision.
        if ($expected -isnot [string] -and $null -ne $expected.Time -and $null -ne $ArchivedUntil) {
            $savedAt = ([datetime]$expected.Time).ToUniversalTime()
            if ($savedAt.AddTicks(-($savedAt.Ticks % [timespan]::TicksPerMillisecond)) -le $ArchivedUntil) { continue }
        }
        $hash
    }
}

function Get-CCFLogChainHead {
    <#
    .SYNOPSIS
        The last chain hash of a log, to keep where the log's writer cannot change it.

    .DESCRIPTION
        Returns the hash of the last chained line (of the newest rotated copy when the log was just rotated),
        or $null when the log has no chained lines. Keep it somewhere the program that writes the log cannot
        change: another machine, an event log, a message. Test-CCFLogChain -ExpectedLastHash then shows whether
        lines were deleted from the end afterwards, which the chain alone cannot show.

    .PARAMETER Path
        The log file.

    .PARAMETER AsObject
        Returns an object with Path, Hash and ChainId instead of the hash, to save whose log the hash belongs to.

    .EXAMPLE
        $head = Get-CCFLogChainHead -Path $auditLog
        Test-CCFLogChain -Path $auditLog -ExpectedLastHash $head

        Saves the head now and later checks that no line was removed since.
    #>
    [CmdletBinding()]
    [OutputType([string], [pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$AsObject
    )
    $CCFChain = $script:CCFChain
    $line = [ref]''
    $hash = Get-CCFLastChainHash -Path $Path -LineText $line
    if ($hash -eq $CCFChain.Genesis) { return $null }
    if ($AsObject) { return [pscustomobject]@{ Path = $Path; Hash = $hash; ChainId = (Get-CCFChainLineId -Text $line.Value) } }
    return $hash
}

# --- Background writer ---
#
# With Initialize-CCFLogger -Background, Write-CCFLog puts each file line in a bounded queue and
# returns; one worker runspace per module instance takes the lines in order and appends them in
# batches (one lock and one write per file per batch). The worker runs copies of the three file
# helpers above, so it writes with the same lock, rotation and retries as direct writes.
# A wait marker (a ManualResetEventSlim) put in the queue is set once every line before it has
# been written; Wait-CCFLogWriter and the entries that must reach the disk use it.

$script:CCFLog.Writer = $null
$script:CCFLog.WriterCapacity = 10000

$script:CCFLog.WriterScript = {
    param($Queue, $Status)
    $batch = [System.Collections.Generic.List[object]]::new()
    while ($true) {
        $item = $null
        try {
            if (-not $Queue.TryTake([ref]$item, 250)) {
                if ($Queue.IsCompleted) { break }
                continue
            }
        }
        catch [System.ObjectDisposedException] { break }
        catch [System.InvalidOperationException] { break }

        $batch.Clear()
        $batch.Add($item)
        while ($batch.Count -lt 1000 -and $Queue.TryTake([ref]$item)) { $batch.Add($item) }

        $i = 0
        while ($i -lt $batch.Count) {
            $first = $batch[$i]
            if ($first -is [System.Threading.ManualResetEventSlim]) {
                try { $first.Set() } catch { $null = $_ }
                $i++
                continue
            }
            # Consecutive lines for the same file are written together.
            $text = [System.Text.StringBuilder]::new()
            $count = 0
            while ($i -lt $batch.Count -and $batch[$i] -isnot [System.Threading.ManualResetEventSlim] -and $batch[$i][0] -ceq $first[0]) {
                $null = $text.Append($batch[$i][1])
                $count++
                $i++
            }
            try {
                Add-CCFLogText -Path $first[0] -Text $text.ToString() -MaxMB $first[2] -MaxRolling $first[3]
                $Status.Written += $count
            }
            catch {
                $Status.Failed += $count
                $Status.LastError = "$($first[0]): $($_.Exception.Message)"
            }
        }
    }
}

function Initialize-CCFLogWriter {
    <#
    .SYNOPSIS
        Starts the background writer of this module instance, if it is not running.
    #>
    [CmdletBinding()]
    param()

    $CCFLog = $script:CCFLog
    $CCFMutex = $script:CCFMutex
    if ($null -ne $CCFLog.Writer) { return }

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    foreach ($name in 'Get-CCFFileMutexName', 'Get-CCFFileMutex', 'New-CCFFileMutex', 'Invoke-CCFLogRotation', 'Add-CCFLogText') {
        $definition = (Get-Item -LiteralPath "function:$name").ScriptBlock.ToString()
        $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, $definition))
    }
    # The functions above run in the writer's own runspace, where the module state does not exist. They get the same
    # mutex names and encoding as this session, and a mutex cache of their own (a hashtable is not safe to share).
    $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('CCFMutex', @{ Names = $CCFMutex.Names; Cache = @{} }, ''))
    $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('CCFLog', @{ Encoding = $CCFLog.Encoding }, ''))

    $queue = [System.Collections.Concurrent.BlockingCollection[object]]::new($CCFLog.WriterCapacity)
    $status = [hashtable]::Synchronized(@{ Written = [long]0; Failed = [long]0; LastError = $null })
    $runspace = [runspacefactory]::CreateRunspace($iss)
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    $null = $ps.AddScript($CCFLog.WriterScript.ToString()).AddArgument($queue).AddArgument($status)
    $handle = $ps.BeginInvoke()

    # Write what is still queued when PowerShell exits normally.
    $exitJob = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action { Close-CCFLogWriter -TimeoutSeconds 10 -Exiting }

    $CCFLog.Writer = @{
        Queue = $queue; Status = $status; Runspace = $runspace; PowerShell = $ps; Handle = $handle; ExitJob = $exitJob
    }
}

function Add-CCFQueuedLogText {
    <#
    .SYNOPSIS
        Puts text for a log file in the background writer's queue; false when it cannot (the caller then writes it directly).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    $CCFLog = $script:CCFLog
    $writer = $CCFLog.Writer
    if ($null -eq $writer) { return $false }
    if ($writer.PowerShell.InvocationStateInfo.State -ne 'Running') {
        Write-Warning 'ArgosCCF: the background log writer stopped; log entries are written directly from now on.'
        Stop-CCFLogWriter -TimeoutSeconds 0 -WarningAction SilentlyContinue
        return $false
    }
    try {
        # A full queue makes the caller wait (no entry is dropped); after 5 seconds it writes directly.
        return $writer.Queue.TryAdd(@($Path, $Text, $CCFLog.MaxLogSizeMB, $CCFLog.MaxLogRolling), 5000)
    }
    catch {
        return $false
    }
}

function Get-CCFLogWriter {
    <#
    .SYNOPSIS
        Shows whether log files are written in the background and how many entries are waiting, written or failed.

    .DESCRIPTION
        Returns an object with Mode ("Background" after Initialize-CCFLogger -Background,
        otherwise "Direct"), Running (whether the background writer is working), Queued (file
        entries waiting to be written), Written and Failed (entries the background writer
        wrote or could not write since it started), LastError (the last write error, if any)
        and Capacity (the size of the queue; when it is full, Write-CCFLog waits).

    .EXAMPLE
        Get-CCFLogWriter

        Shows the state of the background writer.

    .EXAMPLE
        if ((Get-CCFLogWriter).Failed) { Write-Warning (Get-CCFLogWriter).LastError }

        Warns when some entries could not be written to disk.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $CCFLog = $script:CCFLog
    $writer = $CCFLog.Writer
    if ($null -eq $writer) {
        return [pscustomobject]@{ Mode = 'Direct'; Running = $false; Queued = 0; Written = 0; Failed = 0; LastError = $null; Capacity = $CCFLog.WriterCapacity }
    }
    return [pscustomobject]@{
        Mode      = 'Background'
        Running   = ($writer.PowerShell.InvocationStateInfo.State -eq 'Running')
        Queued    = $writer.Queue.Count
        Written   = $writer.Status.Written
        Failed    = $writer.Status.Failed
        LastError = $writer.Status.LastError
        Capacity  = $CCFLog.WriterCapacity
    }
}

function Wait-CCFLogWriter {
    <#
    .SYNOPSIS
        Waits until every log entry queued so far has been written to disk.

    .DESCRIPTION
        With Initialize-CCFLogger -Background, Write-CCFLog returns before the entry is in the
        file. Wait-CCFLogWriter blocks until every entry logged before the call is written,
        for example before reading or copying the log file, or before a step that may stop
        the process. The background writer keeps running. Without a background writer it
        returns at once. Write-CCFLog already waits by itself for ERROR and CRITICAL entries,
        Security and Audit records and entries logged with -NoBuffer.

    .PARAMETER TimeoutSeconds
        Longest wait. A warning is written when the entries are not written in time. Defaults to 30.

    .EXAMPLE
        Write-CCFLogInfo 'Report generated'; Wait-CCFLogWriter; Copy-Item (Get-CCFPath -Target Logs) \\server\logs -Recurse

        Makes sure the entry is in the file before the logs are copied.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(0, 3600)]
        [int]$TimeoutSeconds = 30
    )

    $CCFLog = $script:CCFLog
    $writer = $CCFLog.Writer
    if ($null -eq $writer) { return }

    $marker = [System.Threading.ManualResetEventSlim]::new($false)
    $queued = $false
    try { $queued = $writer.Queue.TryAdd($marker, $TimeoutSeconds * 1000) } catch { $queued = $false }
    if (-not $queued -or -not $marker.Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) {
        Write-Warning "ArgosCCF: $($writer.Queue.Count) log entries were still waiting to be written after $TimeoutSeconds seconds."
    }
}

function Stop-CCFLogWriter {
    <#
    .SYNOPSIS
        Writes the queued log entries and stops the background writer; later entries are written directly.

    .DESCRIPTION
        Waits up to -TimeoutSeconds for the queued entries to be written, then stops the worker
        and frees it. Write-CCFLog then writes each entry before returning, as without
        -Background. It also runs by itself when PowerShell exits normally, when the module is
        removed or imported again, and when Initialize-CCFLogger runs without -Background.
        A warning is written when some entries could not be written.

    .PARAMETER TimeoutSeconds
        Longest wait for the queued entries. Entries still queued after it are lost, and a
        warning says how many. Defaults to 30.

    .EXAMPLE
        Stop-CCFLogWriter

        Writes what is queued and returns to direct writing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Stops an in-memory worker of the current session; queued entries are written first.')]
    [CmdletBinding()]
    param(
        [ValidateRange(0, 3600)]
        [int]$TimeoutSeconds = 30
    )

    Close-CCFLogWriter -TimeoutSeconds $TimeoutSeconds
}

function Close-CCFLogWriter {
    <#
    .SYNOPSIS
        Writes the queued entries and stops the background writer (for Stop-CCFLogWriter, the exit handler and OnRemove).
    #>
    [CmdletBinding()]
    param(
        [int]$TimeoutSeconds = 30,
        [switch]$Exiting
    )

    $CCFLog = $script:CCFLog
    $writer = $CCFLog.Writer
    if ($null -eq $writer) { return }
    $CCFLog.Writer = $null

    try { $writer.Queue.CompleteAdding() } catch { $null = $_ }
    $finished = $writer.Handle.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))
    $lost = $writer.Queue.Count
    if ($finished) {
        try { $null = $writer.PowerShell.EndInvoke($writer.Handle) } catch { $null = $_ }
    }
    else {
        $null = $writer.PowerShell.BeginStop($null, $null)
    }
    if ($lost -gt 0) { Write-Warning "ArgosCCF: $lost queued log entries were not written within $TimeoutSeconds seconds." }
    if ($writer.Status.Failed -gt 0) { Write-Warning "ArgosCCF: $($writer.Status.Failed) log entries could not be written. Last error: $($writer.Status.LastError)" }

    if ($finished) {
        $writer.PowerShell.Dispose()
        $writer.Runspace.Dispose()
        $writer.Queue.Dispose()
    }
    # Called from the PowerShell.Exiting handler, PowerShell removes the subscription itself
    # afterwards; removing it here makes the engine fail when it closes.
    if ($writer.ExitJob -and -not $Exiting) {
        Get-EventSubscriber -SourceIdentifier PowerShell.Exiting -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Action -eq $writer.ExitJob } | Unregister-Event -Force -ErrorAction SilentlyContinue
        Remove-Job -Job $writer.ExitJob -Force -ErrorAction SilentlyContinue
    }
}

# --- Level and providers ---

function Set-CCFLogLevel {
    <#
    .SYNOPSIS
        Sets the minimum level of the messages that are logged.

    .DESCRIPTION
        Messages below this level are ignored by Write-CCFLog and the level shortcuts. The order
        is DEBUG, INFO, WARN (SUCCESS has the same weight as WARN), ERROR, CRITICAL.
        The default level is INFO. The setting lasts for the current session.

    .PARAMETER Level
        The minimum level to log: DEBUG, INFO, WARN, ERROR or CRITICAL.

    .EXAMPLE
        Set-CCFLogLevel -Level DEBUG

        Logs everything, including Write-CCFLogDebug messages.

    .EXAMPLE
        Set-CCFLogLevel -Level ERROR

        Logs only errors and critical messages.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Changes an in-memory setting of the current session only.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('DEBUG', 'INFO', 'WARN', 'ERROR', 'CRITICAL')]
        [string]$Level
    )

    $CCFLog = $script:CCFLog
    $CCFLog.CurrentLogLevel = $CCFLog.LogLevels[$Level]
}

function Register-CCFLogProvider {
    <#
    .SYNOPSIS
        Sends log entries to your own script block instead of the default console output.

    .DESCRIPTION
        Once registered, Write-CCFLog calls the script block for every entry instead of writing
        it with Write-Host. The script block receives one hashtable argument with two keys:
        Entry (the log entry: Timestamp, Level, Category, Message, Data, Context) and Color.
        Use it to route logs to a UI module such as HermesConsoleUI. If the provider throws,
        the entry is written to the console instead. Log files are not affected.

    .PARAMETER ProviderScript
        Script block that receives @{ Entry = ...; Color = ... } for each log entry.

    .EXAMPLE
        Register-CCFLogProvider -ProviderScript {
            param($e)
            Write-ConsoleStatus -Message $e.Entry.Message -Type Info
        }

        Shows every log message with HermesConsoleUI.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$ProviderScript
    )

    $CCFLog = $script:CCFLog
    $CCFLog.LogProvider = $ProviderScript
    Write-CCFLog 'Log provider registered.' -Level 'SUCCESS'
}

function Register-CCFSIEMProvider {
    <#
    .SYNOPSIS
        Forwards every log entry to a script block, for example to send it to a SIEM.

    .DESCRIPTION
        After console output, Write-CCFLog calls the script block with one hashtable argument
        whose Entry key holds the log entry, with secrets already redacted. Errors in the
        provider are ignored so that logging never stops the script.

    .PARAMETER ProviderScript
        Script block that receives @{ Entry = ... } for each log entry.

    .EXAMPLE
        Register-CCFSIEMProvider -ProviderScript {
            param($e)
            $e.Entry | ConvertTo-Json -Compress | Add-Content -Path C:\siem\outbox.jsonl
        }

        Appends every entry, as JSON, to a file a SIEM agent collects.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$ProviderScript
    )

    $CCFLog = $script:CCFLog
    $CCFLog.SIEMProvider = $ProviderScript
    Write-CCFLog 'SIEM provider registered.' -Level 'SUCCESS'
}

# --- Health ---

function Test-CCFHealth {
    <#
    .SYNOPSIS
        Checks that the Logs folder is writable, and that the chain anchor and the background writer have not failed.

    .DESCRIPTION
        Returns an object with Timestamp, Status ("OK" or "DEGRADED") and Checks: one for the
        Logs folder, one for the chain anchor when one is registered (no failures) and, with background writing,
        one for the writer (running, with no failed writes). With -VerifyChain, one per chained category
        (Chain:<Category>) with the result of Test-CCFLogChain -IncludeRotated, using the identifier, the key and the
        event log anchors given to Initialize-CCFLogger and Register-CCFChainAnchor.
        Status is DEGRADED when any check fails. Use it at the start of a script, or in a
        monitoring job, to fail early when the environment is not usable.

    .EXAMPLE
        (Test-CCFHealth).Status

        Returns "OK" when everything is available.

    .EXAMPLE
        Test-CCFHealth | Select-Object -ExpandProperty Checks | Where-Object { -not $_.Pass }

        Lists the checks that failed.

    .EXAMPLE
        (Test-CCFHealth -VerifyChain).Checks | Where-Object Target -like 'Chain:*'

        Checks that no line of the chained logs was changed or deleted, also against the anchors in the event log.

    .PARAMETER VerifyChain
        Also check the chained logs (Initialize-CCFLogger -Chain). It reads the whole logs, so it takes longer.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch]$VerifyChain)

    $CCFChain = $script:CCFChain
    $CCFLog = $script:CCFLog
    $report = [ordered]@{
        Timestamp = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        Status    = 'OK'
        Checks    = @()
    }

    $logsWritable = Test-CCFWritableDirectory -Path (Get-CCFPath -Target 'Logs')
    $report.Checks += @{ Target = 'LogsWritable'; Pass = $logsWritable }
    if (-not $logsWritable) { $report.Status = 'DEGRADED' }

    if ($CCFChain.Anchors.Count -gt 0) {
        $report.Checks += @{ Target = 'ChainAnchor'; Pass = ($CCFChain.AnchorFailures -eq 0); Failures = $CCFChain.AnchorFailures }
        if ($CCFChain.AnchorFailures -gt 0) { $report.Status = 'DEGRADED' }
    }

    $writer = Get-CCFLogWriter
    if ($writer.Mode -eq 'Background') {
        $writerOk = $writer.Running -and $writer.Failed -eq 0
        $report.Checks += @{ Target = 'LogWriter'; Pass = $writerOk }
        if (-not $writerOk) { $report.Status = 'DEGRADED' }
    }

    if ($VerifyChain) {
        foreach ($category in @($CCFChain.Categories)) {
            $file = if ($category -eq 'System') { $CCFLog.CurrentLogFile } else { Join-Path (Get-CCFPath -Target 'Logs') "CCF_${category}.log" }
            if (-not $file -or -not ([System.IO.File]::Exists($file) -or [System.IO.File]::Exists("$file.1"))) { continue }
            $check = @{ IncludeRotated = $true; Path = $file }
            if ($CCFChain.Id) { $check.ChainId = $CCFChain.Id }
            if ($CCFChain.KeyPath) { $check.ChainKeyPath = $CCFChain.KeyPath }
            $registration = Get-CCFChainAnchorTarget -Category $category
            if ($null -ne $registration -and $null -ne $registration.EventLog) { $check.EventLogSource = $registration.EventLog.Source; $check.EventId = $registration.EventLog.EventId }
            try { $result = Test-CCFLogChain @check; $pass = $result.Valid; $reason = $result.Reason; $code = $result.ReasonCode }
            catch { $pass = $false; $reason = $_.Exception.Message; $code = 'CheckFailed' }
            $report.Checks += @{ Target = "Chain:$category"; Pass = $pass; Reason = $reason; ReasonCode = $code }
            if (-not $pass) { $report.Status = 'DEGRADED' }
        }
    }

    return [PSCustomObject]$report
}

# --- Logging ---

$script:CCFLog.NoConsole = $false
$script:CCFLog.WriterInfo = $null

function Get-CCFWriterInfo {
    <#
    .SYNOPSIS
        Who this process writes as: account, elevation and process ID (Initialize-CCFLogger -WriterInfo).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    if ($IsLinux -or $IsMacOS) {
        $user = [Environment]::UserName
        $elevated = $user -eq 'root'
    }
    else {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $user = $identity.Name
        $elevated = ([System.Security.Principal.WindowsPrincipal]$identity).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    $processId = [System.Diagnostics.Process]::GetCurrentProcess().Id
    # Spaces and separators in the account name are escaped, so the tag stays one field.
    $account = [uri]::EscapeDataString($user).Replace('%5C', '\')
    $state = if ($elevated) { 'elevated' } else { 'standard' }
    return @{
        Tag   = "$account;$state;pid=$processId"
        Entry = [ordered]@{ User = $user; Elevated = $elevated; ProcessId = $processId }
    }
}

function Initialize-CCFLogger {
    <#
    .SYNOPSIS
        Sets the log file for the session and rotates it when it is too large.

    .DESCRIPTION
        Until this runs, Write-CCFLog writes System messages to the console only. Afterwards
        they also go to the given file in the Logs folder: the folder given with -Path, or
        Logs in the per-user data folder (see Get-CCFPath -Target Logs). Logs are never written
        into the folder the module is installed in, so updating the module keeps them.
        Before every write, a file larger than -MaxMB is renamed to .1 (older copies shift to
        .2, .3 and so on, keeping -MaxRolling files) and a new file is started; this applies to
        the session file and to the category files, and also when the logger starts.
        Messages with another category (Security, Audit, Errors...) always go to their own
        CCF_<Category>.log file in the same folder.

    .PARAMETER FileName
        Name of the log file, without a folder. Letters, digits, dot, dash and underscore only.
        Defaults to CCF_Session.log.

    .PARAMETER Path
        Folder for the log files of this session, for example your script's own logs folder.
        It is created if it does not exist; an error is thrown if it cannot be written.
        Without it, the per-user data folder is used.

    .PARAMETER MaxMB
        Size in MB above which the file is rotated. Defaults to 10.

    .PARAMETER MaxRolling
        Number of rotated files to keep. Defaults to 5.

    .PARAMETER JsonOutput
        Write each entry as one JSON object per line (including Data), instead of plain text.

    .PARAMETER Background
        Write log files from a background worker, so Write-CCFLog returns without waiting
        for the disk. Entries keep their order and are written in batches with the same lock
        and rotation. The queue holds 10,000 entries; when it is full, Write-CCFLog waits,
        so no entry is dropped. ERROR and CRITICAL entries, Security and Audit records and
        entries logged with -NoBuffer wait until they are in the file. The queue is written
        out when PowerShell exits normally, when the module is removed, by Stop-CCFLogWriter
        and when Initialize-CCFLogger runs again without -Background; entries still queued
        when the process is killed are lost. See Get-CCFLogWriter and Wait-CCFLogWriter.

    .PARAMETER Chain
        Categories whose log files are tamper-evident, for example 'Audit' and 'Security': every line ends
        with a hash of itself and of the line before, so Test-CCFLogChain finds a line that was changed,
        inserted or deleted. Use the category name, or 'System' for the session file. These entries are
        always written directly, also with -Background.
    .PARAMETER ChainId
        Identifier of who writes the chain (letters, digits, '.', '-' and '_'), added to every chained line inside
        what is hashed. With it, Test-CCFLogChain -ChainId tells lines of another program or another copy apart.

    .PARAMETER ChainKeyPath
        Sign the chained categories with the key in this file (New-CCFChainKey), so only who can read the key can
        write valid lines. Windows only.

    .PARAMETER SigningKeyPath
        Sign the chained categories with the private key in this file (New-CCFSigningKey): each chained line then carries
        an ECDSA signature of its chain hash, so whoever cannot read the private key cannot write or change a line without
        Test-CCFLogChain -PublicKeyPath noticing. Checking needs only the public key. Windows only. Not with -ChainKeyPath.

    .PARAMETER WriterInfo
        Add to every line who wrote it: the account, whether the process was elevated and its process ID, as
        " #by=<account>;<elevated|standard>;pid=<id>" (a "Writer" property in JSON). In chained logs it is part of what
        is hashed, so it cannot be changed afterwards.

    .PARAMETER AnchorEventLogSource
        Anchor the heads of every chained category to the Windows Application log with this source name, as
        Register-CCFChainAnchor -EventLogSource does. Put it on the line that starts the logger in every process that
        writes those logs (a scheduled task, a console and a tray icon each start their own): the registration lives in
        the process, so the other processes need this line too. Windows only, or the memory store.

    .PARAMETER AnchorEventId
        The event ID of those anchors. Defaults to 1100.

    .PARAMETER AnchorMinimumSeconds
        Anchor at most once in this many seconds for each log (see Register-CCFChainAnchor). Defaults to 0: every line.

    .PARAMETER NoConsole
        Do not write the entries to the console (providers still receive them). For scheduled tasks and services,
        where nobody reads the console and writing to a redirected one is slow.

    .PARAMETER Strict
        Entries of the chained categories, and Security and Audit records, that cannot be written throw an error
        instead of a warning, so a script can stop before doing something it could not record.

    .EXAMPLE
        Initialize-CCFLogger -Chain Audit, Security
        Audit and Security records can be checked later with Test-CCFLogChain.
    .EXAMPLE
        Initialize-CCFLogger -FileName 'Backup.log' -MaxMB 20

        Logs to Backup.log, rotated at 20 MB.

    .EXAMPLE
        Initialize-CCFLogger -JsonOutput

        Logs JSON lines to CCF_Session.log, for collection by a log shipper.

    .EXAMPLE
        Initialize-CCFLogger -Path (Join-Path $PSScriptRoot 'logs') -FileName 'Deploy.log'

        Writes this script's logs, and its Security and Audit records, next to the script.

    .EXAMPLE
        Initialize-CCFLogger -FileName 'Import.log' -Background

        Logs to Import.log from a background worker, for scripts that log many entries.

    .EXAMPLE
        Initialize-CCFLogger -Chain Audit -ChainKeyPath 'C:\ProgramData\MyApp\chain.key' -WriterInfo -NoConsole

        A scheduled task: signed audit log, with who wrote each line, and nothing on the console.
    #>
    [CmdletBinding()]
    param(
        [ValidateScript({ if (Test-CCFLogName -Name $_) { $true } else { throw "FileName must be a plain file name (letters, digits, '.', '-', '_'), not a path: $_" } })]
        [string]$FileName = 'CCF_Session.log',

        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [ValidateRange(1, 10240)]
        [int]$MaxMB = 10,

        [ValidateRange(1, 100)]
        [int]$MaxRolling = 5,

        [switch]$JsonOutput,

        [switch]$Background,
        [ValidateScript({ foreach ($c in $_) { if (-not (Test-CCFLogName -Name $c)) { throw "Chain categories must contain only letters, digits, '.', '-' and '_': $c" } }; $true })]
        [string[]]$Chain = @(),

        [ValidatePattern('^[A-Za-z0-9._-]{1,64}$')]
        [string]$ChainId,

        [string]$ChainKeyPath,

        [string]$SigningKeyPath,

        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')]
        [string]$AnchorEventLogSource,

        [ValidateRange(1, 65535)]
        [int]$AnchorEventId = 1100,

        [ValidateRange(0, 86400)]
        [int]$AnchorMinimumSeconds = 0,

        [switch]$WriterInfo,

        [switch]$NoConsole,

        [switch]$Strict
    )

    # Read before anything changes: a key this account cannot read stops here.
    $CCFChain = $script:CCFChain
    $CCFLog = $script:CCFLog
    $CCFPaths = $script:CCFPaths
    if ($ChainKeyPath -and $SigningKeyPath) { throw 'Use either -ChainKeyPath (HMAC) or -SigningKeyPath (signatures), not both.' }
    $key = if ($ChainKeyPath) { Unprotect-CCFChainKey -Path $ChainKeyPath } else { $null }
    $signer = if ($SigningKeyPath) { Read-CCFSigningKey -Path $SigningKeyPath } else { $null }
    $CCFChain.Key = $key
    $previousSigner = $CCFChain.Signer
    $CCFChain.Signer = $signer
    if ($null -ne $previousSigner) { $previousSigner.Dispose() }
    $CCFChain.KeyPath = if ($ChainKeyPath) { $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ChainKeyPath) } else { $null }
    $CCFLog.NoConsole = [bool]$NoConsole
    $CCFLog.WriterInfo = if ($WriterInfo) { Get-CCFWriterInfo } else { $null }
    $CCFChain.Categories = @($Chain)
    $CCFLog.Strict = [bool]$Strict
    $CCFChain.Id = "$ChainId"
    # Entries queued under the previous settings are written first.
    if ($Background) { Wait-CCFLogWriter } else { Stop-CCFLogWriter }

    $CCFLog.JsonOutput = [bool]$JsonOutput
    $CCFLog.SystemMeta = [ordered]@{
        Hostname = [Environment]::MachineName
        Version  = "$($MyInvocation.MyCommand.Module.Version)"
        Engine   = 'ArgosCCF'
    }

    if ($Path) {
        $folder = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path))
        if (-not (Test-CCFWritableDirectory -Path $folder)) { throw "The log folder cannot be created or written: $folder" }
        $CCFPaths.LogsPathOverride = $folder
    }

    $logDir = Get-CCFPath -Target 'Logs'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

    $CCFLog.CurrentLogFile = Join-Path $logDir $FileName
    $CCFLog.MaxLogSizeMB = $MaxMB
    $CCFLog.MaxLogRolling = $MaxRolling

    # The size is also checked before every write, so long sessions rotate too.
    Invoke-CCFLogRotation -Path $CCFLog.CurrentLogFile -MaxMB $MaxMB -MaxRolling $MaxRolling

    # The anchors of the chained categories, set here so that every process that starts the logger anchors its heads.
    if ($AnchorEventLogSource) { Register-CCFChainAnchor -EventLogSource $AnchorEventLogSource -EventId $AnchorEventId -MinimumSeconds $AnchorMinimumSeconds }

    if ($Background) { Initialize-CCFLogWriter }
}

function Write-CCFLog {
    <#
    .SYNOPSIS
        Writes a log entry to the console, the registered providers and the log file.

    .DESCRIPTION
        Ignores the message if its level is below the one set with Set-CCFLogLevel. Otherwise
        it redacts secrets from the message and data (Protect-CCFSensitiveData) and then:
        writes the entry to the console, or passes it to the provider registered with
        Register-CCFLogProvider; passes it to the SIEM provider, if any; and appends it to the
        log file. Entries in the System category go to the file set with Initialize-CCFLogger;
        other categories go to CCF_<Category>.log in the Logs folder.
        Line breaks in the message are written as "\n" and control characters are removed, so
        a message cannot add fake entries to the log or restyle the console.
        Files are written as UTF-8 without BOM. Each write locks the file with a named mutex,
        so runspaces and processes (of the same user session) that log to the same file at the
        same time neither lose nor interleave entries.
        After Initialize-CCFLogger -Background the file line is queued and written by a
        background worker, so the call returns sooner; console output and providers are not
        affected. ERROR and CRITICAL entries, Security and Audit records and entries logged
        with -NoBuffer wait until they are in the file.

    .PARAMETER Message
        The message to log.

    .PARAMETER Level
        INFO (the default), SUCCESS, WARN, ERROR, CRITICAL or DEBUG.

    .PARAMETER Color
        Console color for INFO messages when no provider is registered. Defaults to White.

    .PARAMETER Data
        Optional structured data. It is redacted, passed to the providers and written to the
        file in JSON mode (Initialize-CCFLogger -JsonOutput).

    .PARAMETER Category
        Log category, which also names the log file. Letters, digits, dot, dash and underscore.
        Defaults to System.

    .PARAMETER Strict
        Throw an error when the entry cannot be written to its file, instead of a warning. Initialize-CCFLogger
        -Strict does this for the chained categories and for Security and Audit records.

    .PARAMETER NoBuffer
        With background writing (Initialize-CCFLogger -Background), wait until this entry is
        in the file before returning. Without background writing every entry is written
        before Write-CCFLog returns, so it has no effect.

    .EXAMPLE
        Write-CCFLog -Message 'Backup started' -Level INFO

        Logs an informational message.

    .EXAMPLE
        Write-CCFLog -Message 'Login failed' -Level WARN -Category Security -Data @{ User = 'admin' }

        Logs a warning to CCF_Security.log with the user name as data.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The console is a log target; output must not mix with the pipeline.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS', 'CRITICAL', 'DEBUG')]
        [string]$Level = 'INFO',

        [string]$Color = 'White',

        [hashtable]$Data = @{},

        [ValidateScript({ if (Test-CCFLogName -Name $_) { $true } else { throw "Category must contain only letters, digits, '.', '-' and '_': $_" } })]
        [string]$Category = 'System',

        [switch]$NoBuffer,

        [switch]$Strict
    )

    $CCFLog = $script:CCFLog
    if ($CCFLog.LogLevels[$Level] -lt $CCFLog.CurrentLogLevel) { return }

    $cleanMessage = ConvertTo-CCFLogText -Text (Protect-CCFSensitiveData -InputData $Message)
    $cleanData = Protect-CCFSensitiveData -InputData $Data
    $timestamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $rsId = if ($null -ne [runspace]::DefaultRunspace) { [runspace]::DefaultRunspace.Id } else { 1 }

    $logEntry = [ordered]@{
        Timestamp = $timestamp
        Level     = $Level
        Category  = $Category
        Message   = $cleanMessage
        Data      = $cleanData
        Context   = @{ RSID = $rsId }
    }
    $line = "[$timestamp] [$Level] [$Category] $cleanMessage"
    if ($null -ne $CCFLog.WriterInfo) {
        $line += " #by=$($CCFLog.WriterInfo.Tag)"
        $logEntry.Writer = $CCFLog.WriterInfo.Entry
    }

    # 1. Console or UI provider
    Write-CCFLogToConsole -Entry $logEntry -Level $Level -Line $line -Message $cleanMessage -Color $Color

    # 2. SIEM export: failures are ignored so logging never stops the caller.
    if ($null -ne $CCFLog.SIEMProvider) {
        try {
            Invoke-Command -ScriptBlock $CCFLog.SIEMProvider -ArgumentList @{ Entry = $logEntry } -ErrorAction Stop
        }
        catch {
            Write-Verbose "SIEM provider failed: $($_.Exception.Message)"
        }
    }

    # 3. File
    $targetFile = $CCFLog.CurrentLogFile
    if ($Category -ne 'System') {
        $targetFile = Join-Path (Get-CCFPath -Target 'Logs') "CCF_${Category}.log"
    }

    if ($null -ne $targetFile) {
        $outMsg = if ($CCFLog.JsonOutput) { $logEntry | ConvertTo-Json -Depth 5 -Compress } else { $line }
        $text = $outMsg + [Environment]::NewLine
        Write-CCFLogToFile -Path $targetFile -Text $text -Category $Category -Level $Level -Strict:$Strict -NoBuffer:$NoBuffer
    }
}

# Writes the entry to the registered UI provider or, when there is none, to the console.
function Write-CCFLogToConsole {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The console is a log target; output must not mix with the pipeline.')]
    [CmdletBinding()]
    param([object]$Entry, [string]$Level, [string]$Line, [string]$Message, [string]$Color)

    $CCFLog = $script:CCFLog
    if ($null -ne $CCFLog.LogProvider) {
        try {
            Invoke-Command -ScriptBlock $CCFLog.LogProvider -ArgumentList @{ Entry = $Entry; Color = $Color } -ErrorAction Stop
        }
        catch {
            Write-Host "[FALLBACK] [$Level] $Message" -ForegroundColor Yellow
        }
    }
    else {
        $consoleColor = switch ($Level) {
            'SUCCESS' { 'Green' }
            'WARN' { 'Yellow' }
            'ERROR' { 'Red' }
            'CRITICAL' { 'Magenta' }
            'DEBUG' { 'Gray' }
            default { $Color }
        }
        if (-not $CCFLog.NoConsole) { Write-Host $Line -ForegroundColor $consoleColor }
    }
}

# Appends the entry to its file: queued for the background writer when it runs, otherwise written now.
function Write-CCFLogToFile {
    [CmdletBinding()]
    param([string]$Path, [string]$Text, [string]$Category, [string]$Level, [switch]$Strict, [switch]$NoBuffer)

    # Background writing: queue the line; entries that must not be lost wait until they are on disk.
    # Audit and Security records, and errors, must not be lost without anyone noticing.
    $CCFChain = $script:CCFChain
    $CCFLog = $script:CCFLog
    $mustReport = $Category -eq 'Security' -or $Category -eq 'Audit' -or $CCFLog.LogLevels[$Level] -ge 3
    # Chained categories are written directly: the chain needs the line the file ends with.
    $chained = @($CCFChain.Categories) -contains $Category
    $strictWrite = $Strict -or ($CCFLog.Strict -and ($chained -or $Category -eq 'Security' -or $Category -eq 'Audit'))
    $queued = $false
    if ($null -ne $CCFLog.Writer -and -not $chained -and -not $strictWrite) {
        $writer = $CCFLog.Writer
        $failedBefore = $writer.Status.Failed
        $queued = Add-CCFQueuedLogText -Path $Path -Text $Text
        if ($queued -and ($NoBuffer -or $mustReport)) {
            Wait-CCFLogWriter -TimeoutSeconds 10
            if ($mustReport -and $writer.Status.Failed -gt $failedBefore) {
                Write-Warning "ArgosCCF: a $Category $Level entry could not be written to ${Path}: $($writer.Status.LastError)"
            }
        }
    }
    if (-not $queued) {
        try {
            $head = Add-CCFLogText -Path $Path -Text $Text -MaxMB $CCFLog.MaxLogSizeMB -MaxRolling $CCFLog.MaxLogRolling -Chain:$chained -ChainId $CCFChain.Id
            if ($chained) { Invoke-CCFChainAnchor -Path $Path -Category $Category -Hash $head }
        }
        catch {
            $message = "Could not write to ${Path}: $($_.Exception.Message)"
            if ($strictWrite) { throw "ArgosCCF: a $Category $Level entry was not saved. $message" }
            if ($mustReport) { Write-Warning "ArgosCCF: a $Category $Level entry was not saved. $message" }
            else { Write-Verbose $message }
        }
    }
}

function Write-CCFErrorRecord {
    <#
    .SYNOPSIS
        Logs an error record from a catch block to CCF_Errors.log.

    .DESCRIPTION
        Writes the exception message at ERROR level in the Errors category, with the exception
        type and the script stack trace as data. Use it in catch blocks to keep a trace of
        failures without stopping the script.

    .PARAMETER ErrorRecord
        The error record, usually $_ inside a catch block.

    .PARAMETER Context
        Short text identifying where the error happened. Defaults to "General".

    .EXAMPLE
        try { Get-Item C:\missing -ErrorAction Stop } catch { Write-CCFErrorRecord -ErrorRecord $_ -Context 'Startup' }

        Logs "[Startup] Cannot find path ..." with the stack trace.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord,

        [string]$Context = 'General'
    )

    $data = [ordered]@{ Exception = $ErrorRecord.Exception.GetType().Name; StackTrace = $ErrorRecord.ScriptStackTrace }
    Write-CCFLog -Message "[$Context] $($ErrorRecord.Exception.Message)" -Level 'ERROR' -Category 'Errors' -Data $data
}

function Write-CCFLogInfo {
    <#
    .SYNOPSIS
        Logs a message at INFO level.

    .DESCRIPTION
        Shortcut for Write-CCFLog -Level INFO. It does the same as Write-CCFLog -Level INFO and is kept for existing scripts:
        in new code, use Write-CCFLog -Level, which also takes a level from a variable.
        Message and Data can be passed by position.

    .PARAMETER Message
        The message to log.

    .PARAMETER Data
        Optional structured data, redacted before it is logged.

    .EXAMPLE
        Write-CCFLogInfo 'Configuration loaded'

        Logs an informational message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][AllowEmptyString()][string]$Message,
        [Parameter(Position = 1)][hashtable]$Data = @{}
    )
    Write-CCFLog $Message -Level 'INFO' -Data $Data
}

function Write-CCFLogSuccess {
    <#
    .SYNOPSIS
        Logs a message at SUCCESS level.

    .DESCRIPTION
        Shortcut for Write-CCFLog -Level SUCCESS, shown in green on the console. It does the same and is kept for existing
        scripts; in new code, use Write-CCFLog -Level. Message and Data can be passed by position.

    .PARAMETER Message
        The message to log.

    .PARAMETER Data
        Optional structured data, redacted before it is logged.

    .EXAMPLE
        Write-CCFLogSuccess 'Backup completed'

        Logs a success message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][AllowEmptyString()][string]$Message,
        [Parameter(Position = 1)][hashtable]$Data = @{}
    )
    Write-CCFLog $Message -Level 'SUCCESS' -Data $Data
}

function Write-CCFLogWarn {
    <#
    .SYNOPSIS
        Logs a message at WARN level.

    .DESCRIPTION
        Shortcut for Write-CCFLog -Level WARN, shown in yellow on the console. It does the same and is kept for existing
        scripts; in new code, use Write-CCFLog -Level. Message and Data can be passed by position.

    .PARAMETER Message
        The message to log.

    .PARAMETER Data
        Optional structured data, redacted before it is logged.

    .EXAMPLE
        Write-CCFLogWarn 'Disk space below 10%' @{ Drive = 'C:' }

        Logs a warning with the drive as data.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][AllowEmptyString()][string]$Message,
        [Parameter(Position = 1)][hashtable]$Data = @{}
    )
    Write-CCFLog $Message -Level 'WARN' -Data $Data
}

function Write-CCFLogError {
    <#
    .SYNOPSIS
        Logs a message at ERROR level.

    .DESCRIPTION
        Shortcut for Write-CCFLog -Level ERROR, shown in red on the console. It only logs: it
        does not write to the error stream or stop the script. It does the same as Write-CCFLog -Level ERROR and is kept
        for existing scripts; in new code, use Write-CCFLog -Level. Message and Data can be passed by position.

    .PARAMETER Message
        The message to log.

    .PARAMETER Data
        Optional structured data, redacted before it is logged.

    .EXAMPLE
        Write-CCFLogError 'Could not reach the database'

        Logs an error message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][AllowEmptyString()][string]$Message,
        [Parameter(Position = 1)][hashtable]$Data = @{}
    )
    Write-CCFLog $Message -Level 'ERROR' -Data $Data
}

function Write-CCFLogCritical {
    <#
    .SYNOPSIS
        Logs a message at CRITICAL level.

    .DESCRIPTION
        Shortcut for Write-CCFLog -Level CRITICAL, shown in magenta on the console, for
        failures that need immediate attention. It does the same and is kept for existing scripts; in new code, use
        Write-CCFLog -Level. Message and Data can be passed by position.

    .PARAMETER Message
        The message to log.

    .PARAMETER Data
        Optional structured data, redacted before it is logged.

    .EXAMPLE
        Write-CCFLogCritical 'Security policy could not be applied'

        Logs a critical message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][AllowEmptyString()][string]$Message,
        [Parameter(Position = 1)][hashtable]$Data = @{}
    )
    Write-CCFLog $Message -Level 'CRITICAL' -Data $Data
}

function Write-CCFLogDebug {
    <#
    .SYNOPSIS
        Logs a message at DEBUG level.

    .DESCRIPTION
        Shortcut for Write-CCFLog -Level DEBUG. Debug messages are only logged after
        Set-CCFLogLevel -Level DEBUG. It does the same as Write-CCFLog -Level DEBUG and is kept for existing scripts;
        in new code, use Write-CCFLog -Level.
        Message and Data can be passed by position.

    .PARAMETER Message
        The message to log.

    .PARAMETER Data
        Optional structured data, redacted before it is logged.

    .EXAMPLE
        Set-CCFLogLevel -Level DEBUG; Write-CCFLogDebug 'Cache hit for ccf_core'

        Logs a debug message.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][AllowEmptyString()][string]$Message,
        [Parameter(Position = 1)][hashtable]$Data = @{}
    )
    Write-CCFLog $Message -Level 'DEBUG' -Data $Data
}

function Write-CCFLogHeader {
    <#
    .SYNOPSIS
        Logs a section header at INFO level, shown in cyan.

    .DESCRIPTION
        Shortcut for Write-CCFLog -Level INFO -Color Cyan, to mark the start of a phase of a
        script in the log.

    .PARAMETER Message
        The header text.

    .EXAMPLE
        Write-CCFLogHeader 'Phase 2: applying settings'

        Logs the header.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)][AllowEmptyString()][string]$Message
    )
    Write-CCFLog $Message -Level 'INFO' -Color 'Cyan'
}

# --- Security and audit records ---

function Write-CCFSecurityRecord {
    <#
    .SYNOPSIS
        Records a security event, such as an attack attempt or a blocked action, in CCF_Security.log.

    .DESCRIPTION
        Logs "[SECURITY] <Type> from <Source>" in the Security category, with the type, source,
        payload and metadata as data (redacted like any other log data). Use it when the
        script detects or blocks something suspicious.

    .PARAMETER Type
        Kind of event, for example PathTraversal or BruteForce.

    .PARAMETER Source
        Where it came from, for example an IP address or an input name.

    .PARAMETER Payload
        Optional offending value. It is logged as data, after redaction.

    .PARAMETER Severity
        WARN (the default), ERROR or CRITICAL.

    .PARAMETER Metadata
        Optional extra data.
    .PARAMETER Strict
        Throw an error if the record cannot be written, instead of a warning.

    .EXAMPLE
        Write-CCFSecurityRecord -Type 'PathTraversal' -Source 'UserInput' -Payload '../../etc/passwd'

        Records a blocked path traversal attempt.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Type,
        [Parameter(Mandatory = $true)][string]$Source,
        [string]$Payload = '',
        [ValidateSet('WARN', 'ERROR', 'CRITICAL')][string]$Severity = 'WARN',
        [hashtable]$Metadata = @{},
        [switch]$Strict
    )

    $data = @{ Type = $Type; Source = $Source; Payload = $Payload; Metadata = $Metadata }
    Write-CCFLog -Message "[SECURITY] $Type from $Source" -Level $Severity -Category 'Security' -Data $data -Strict:$Strict
}

function Write-CCFAuditRecord {
    <#
    .SYNOPSIS
        Records who did what, on which resource, in CCF_Audit.log.

    .DESCRIPTION
        Logs "[AUDIT] <User> <Action> <Resource>" at INFO level in the Audit category, with the
        outcome and metadata as data. Use it for actions that must be traceable, such as
        deletions or configuration changes.

    .PARAMETER Action
        What was done, for example FileDeletion.

    .PARAMETER User
        Who did it.

    .PARAMETER Resource
        Optional target of the action, for example a file path.

    .PARAMETER Outcome
        Success (the default) or Failure.

    .PARAMETER Metadata
        Optional extra data.
    .PARAMETER Strict
        Throw an error if the record cannot be written, instead of a warning.

    .EXAMPLE
        Write-CCFAuditRecord -Action 'FileDeletion' -User $env:USERNAME -Resource 'C:\Data\db.bak'

        Records that the current user deleted the file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)][string]$User,
        [string]$Resource = '',
        [ValidateSet('Success', 'Failure')][string]$Outcome = 'Success',
        [hashtable]$Metadata = @{},
        [switch]$Strict
    )

    $data = @{ Action = $Action; User = $User; Resource = $Resource; Outcome = $Outcome; Metadata = $Metadata }
    Write-CCFLog -Message ("[AUDIT] $User $Action $Resource".Trim()) -Level 'INFO' -Category 'Audit' -Data $data -Strict:$Strict
}

# --- Log maintenance ---

function Remove-CCFOldLog {
    <#
    .SYNOPSIS
        Deletes log files older than -DaysToKeep from the Logs folder, optionally zipping them first.

    .DESCRIPTION
        Finds *.log files (and rotated *.log.N files) in the Logs folder whose last write is older
        than -DaysToKeep days, optionally compresses them into CCF_Archive_<date>.zip in the same
        folder, deletes them and returns their names. Supports -WhatIf and -Confirm.
        A chained log (Initialize-CCFLogger -Chain) keeps its current file, and loses only its oldest rotated copies,
        oldest first: the deletion is recorded in the current file, so Test-CCFLogChain still checks what is left.
        Copies of a signed log are deleted only when the session has its key (Initialize-CCFLogger -ChainKeyPath).

    .PARAMETER DaysToKeep
        Age in days of the newest files to keep. Defaults to 30.

    .PARAMETER CompressBeforeDelete
        Zip the files before deleting them. If compressing is declined or fails, nothing is deleted.

    .EXAMPLE
        Remove-CCFOldLog -DaysToKeep 30 -CompressBeforeDelete

        Archives and deletes logs older than 30 days.

    .EXAMPLE
        Remove-CCFOldLog -DaysToKeep 7 -WhatIf

        Shows which logs would be deleted.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([string[]])]
    param(
        [ValidateRange(0, 3650)][int]$DaysToKeep = 30,
        [switch]$CompressBeforeDelete
    )

    $logDir = Get-CCFPath -Target 'Logs'
    if (-not (Test-Path -LiteralPath $logDir)) { return [string[]]@() }

    $cutoff = (Get-Date).AddDays(-$DaysToKeep)
    $candidates = @(Get-ChildItem -LiteralPath $logDir -File |
            Where-Object { $_.Name -match '\.log(\.\d+)?$' -and $_.LastWriteTime -lt $cutoff })
    $plan = Get-CCFOldLogPlan -LogDir $logDir -Candidates $candidates
    $oldFiles = @($plan.Files)
    $archives = $plan.Archives

    if ($oldFiles.Count -eq 0) { return [string[]]@() }

    if ($CompressBeforeDelete) {
        # The files are only deleted once they are safely in the archive: if compressing is declined
        # or fails, nothing is deleted.
        if (-not $PSCmdlet.ShouldProcess($logDir, "Compress $($oldFiles.Count) log file(s)")) {
            if (-not $WhatIfPreference) { return [string[]]@() }
        }
        else {
            $archive = Join-Path $logDir ('CCF_Archive_{0}.zip' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            try { Compress-Archive -LiteralPath $oldFiles.FullName -DestinationPath $archive -Force -ErrorAction Stop }
            catch {
                Write-CCFLogError "Old logs were not deleted because they could not be compressed: $($_.Exception.Message)"
                return [string[]]@()
            }
        }
    }

    $removed = @(foreach ($file in $oldFiles) {
            if ($PSCmdlet.ShouldProcess($file.FullName, 'Delete')) {
                Remove-Item -LiteralPath $file.FullName -Force
                $file.FullName
            }
        })
    Write-CCFArchiveRecord -LogDir $logDir -Archives $archives -Removed $removed
    return [string[]]@($removed | ForEach-Object { Split-Path $_ -Leaf })
}

# Decides which old files may go: the oldest rotated copies of each log, and only where its chain allows it.
# Returns the files and, for each chained log, the archive lines of the copies that will be deleted.
function Get-CCFOldLogPlan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$LogDir, [System.IO.FileInfo[]]$Candidates)

    # A chained log loses only its oldest rotated copies, oldest first, and never the current file: deleting a copy in
    # the middle, or the end of the chain, would look like tampering.
    $CCFChain = $script:CCFChain
    $oldFiles = @(); $archives = [ordered]@{}
    foreach ($group in @($Candidates | Group-Object { $_.Name -replace '\.\d+$', '' })) {
        $base = Join-Path $LogDir $group.Name
        $all = @(Get-ChildItem -LiteralPath $LogDir -File | Where-Object { $_.Name -eq $group.Name -or $_.Name -match ('^' + [regex]::Escape($group.Name) + '\.\d+$') })
        $chained = @($all | Where-Object { (Get-CCFLastChainHash -Path $_.FullName) -ne $script:CCFChain.Genesis }).Count -gt 0
        if (-not $chained) { $oldFiles += $group.Group; continue }
        $headText = [ref]''
        $headHash = Get-CCFLastChainHash -Path $base -LineText $headText
        $signed = $headHash -ne $CCFChain.Genesis -and @(@($base, "$base.1") | Where-Object { [System.IO.File]::Exists($_) } | Where-Object { Select-String -LiteralPath $_ -Pattern ('(?: #mac=|,"Mac":")' + $headHash) -Quiet }).Count -gt 0
        if ($signed -and -not $CCFChain.Key) {
            Write-Warning "ArgosCCF: the copies of $($group.Name) were kept. The log is signed: run Initialize-CCFLogger -ChainKeyPath first, so their deletion is recorded with the key."
            continue
        }
        $old = @{}; foreach ($f in $group.Group) { $old[$f.Name] = $f }
        $numbers = @($all | Where-Object { $_.Name -match '\.(\d+)$' } | ForEach-Object { [int]($_.Name -replace '^.*\.', '') } | Sort-Object -Descending)
        foreach ($n in $numbers) {
            $file = $old["$($group.Name).$n"]
            if (-not $file) { break }
            $oldFiles += $file
            if (-not $archives.Contains($base)) { $archives[$base] = [System.Collections.Generic.List[string]]::new() }
            $line = Get-CCFArchiveLine -Path $file.FullName
            if ($line) { $archives[$base].Add($line) }
        }
    }
    return [pscustomobject]@{ Files = $oldFiles; Archives = $archives }
}

# Records the deleted copies of each chained log in its current file, so Test-CCFLogChain -IncludeRotated starts after them.
function Write-CCFArchiveRecord {
    [CmdletBinding()]
    param([string]$LogDir, [System.Collections.IDictionary]$Archives, [string[]]$Removed)

    $CCFChain = $script:CCFChain
    $CCFLog = $script:CCFLog
    foreach ($base in $Archives.Keys) {
        $lines = @($Archives[$base] | Where-Object { $Removed -contains (Join-Path $LogDir (($_ -replace '^.*\[CHAIN\] Archived ', '') -replace ':.*$', '')) })
        if ($lines.Count) { $null = Add-CCFLogText -Path $base -Text (($lines -join [Environment]::NewLine) + [Environment]::NewLine) -MaxMB $CCFLog.MaxLogSizeMB -MaxRolling $CCFLog.MaxLogRolling -Chain -ChainId $CCFChain.Id }
    }
}

function Export-CCFEvidence {
    <#
    .SYNOPSIS
        Packs logs, their rotated copies, their anchors and the result of checking them into one zip file.

    .DESCRIPTION
        For each log in -Path, copies the file and its rotated copies (with the file locked, so rotation cannot move
        them halfway), checks the copies with Test-CCFLogChain -IncludeRotated and writes into the zip: the copies,
        evidence.json (when, where and by whom it was made, the ArgosCCF version, the SHA-256 of every file and the
        result of each check) and, with -EventLogSource, anchors.json with the anchors that were checked. Returns
        Path, Sha256 (of the zip; keep it somewhere else to show the package was not changed later), Valid (every
        log checked out) and Logs. The logs are copied as they are: ArgosCCF already redacted them when it wrote
        them. Supports -WhatIf and -Confirm.

    .PARAMETER Path
        The log files, for example the path of CCF_Audit.log. Their rotated copies are included.

    .PARAMETER Destination
        The zip file to create.

    .PARAMETER EventLogSource
        Also check, and include, the anchors written by Register-CCFChainAnchor -EventLogSource.

    .PARAMETER EventId
        The event ID of those anchors. Defaults to 1100.

    .PARAMETER ChainId
        The identifier the logs must carry (see Test-CCFLogChain -ChainId).

    .PARAMETER ChainKeyPath
        The key file the logs were signed with (New-CCFChainKey).

    .PARAMETER PublicKeyPath
        Public key files that check logs signed with a signing key (New-CCFSigningKey), see Test-CCFLogChain.

    .PARAMETER Folder
        Folders to include as they are, for example report folders, with their hash (Get-CCFFolderHash).

    .PARAMETER FolderLog
        The folder chain log (Add-CCFFolderHash): each folder in -Folder is compared with the hash recorded last.

    .PARAMETER Force
        Replace the zip file if it exists.

    .EXAMPLE
        Export-CCFEvidence -Path $auditLog -Destination .\audit-evidence.zip -EventLogSource 'MyApp'

        Packs the audit log, its anchors and the result of checking them.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param(
        [string[]]$Path = @(),
        [Parameter(Mandatory = $true)][string]$Destination,
        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')]
        [string]$EventLogSource,
        [ValidateRange(1, 65535)][int]$EventId = 1100,
        [ValidatePattern('^[A-Za-z0-9._-]{1,64}$')]
        [string]$ChainId,
        [string]$ChainKeyPath,
        [string[]]$PublicKeyPath,
        [string[]]$Folder = @(),
        [string]$FolderLog,
        [switch]$Force
    )

    $CCFLog = $script:CCFLog
    if (-not $Path.Count -and -not $Folder.Count) { throw 'Give the logs (-Path) or the folders (-Folder) to pack.' }
    $zip = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Destination))
    if ([System.IO.File]::Exists($zip) -and -not $Force) { throw "The file already exists: $zip. Use -Force to replace it." }
    if (-not $PSCmdlet.ShouldProcess($zip, "Pack $($Path.Count) log(s) and $($Folder.Count) folder(s) with their check")) { return }

    $staging = Join-Path ([System.IO.Path]::GetTempPath()) ('ArgosCCF-evidence-' + [guid]::NewGuid().ToString('N'))
    $null = [System.IO.Directory]::CreateDirectory($staging)
    try {
        $logs = @(); $allAnchors = @(); $index = 0
        foreach ($item in @($Path | Where-Object { $_ })) {
            $index++
            $log = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($item))
            $evidence = Export-CCFEvidenceLog -Log $log -LogFolder (Join-Path $staging ('{0:d2}' -f $index)) -Index $index -ChainId $ChainId -ChainKeyPath $ChainKeyPath -PublicKeyPath $PublicKeyPath -EventLogSource $EventLogSource -EventId $EventId
            $logs += $evidence.Entry
            $allAnchors += @($evidence.Anchors)
        }
        $folders = @(Export-CCFEvidenceFolder -Folder $Folder -Staging $staging -FolderLog $FolderLog)
        $valid = @($logs | Where-Object { -not $_.Check.Valid }).Count -eq 0 -and @($folders | Where-Object { -not $_.CopyMatches -or $_.Matches -eq $false }).Count -eq 0
        $manifest = [ordered]@{
            Format = 'ArgosCCF evidence v1'; CreatedUtc = [DateTime]::UtcNow.ToString('o'); Computer = [Environment]::MachineName
            User = [Environment]::UserName; ArgosCCF = "$($MyInvocation.MyCommand.Module.Version)"; Valid = $valid; Logs = $logs; Folders = $folders
        }
        [System.IO.File]::WriteAllText((Join-Path $staging 'evidence.json'), ($manifest | ConvertTo-Json -Depth 8), $CCFLog.Encoding)
        if ($EventLogSource) { [System.IO.File]::WriteAllText((Join-Path $staging 'anchors.json'), (ConvertTo-Json -InputObject @($allAnchors) -Depth 4), $CCFLog.Encoding) }
        if ([System.IO.File]::Exists($zip)) { [System.IO.File]::Delete($zip) }
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($zip))
        Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zip -ErrorAction Stop
        return [pscustomobject]@{
            Path = $zip; Sha256 = (Get-CCFFileSha256 -Path $zip); Valid = $valid
            Logs = @($logs | ForEach-Object { [pscustomobject]@{ Path = $_.Path; Valid = $_.Check.Valid; Entries = $_.Check.Entries; Reason = $_.Check.Reason } })
            Folders = @($folders | ForEach-Object { [pscustomobject]$_ })
        }
    }
    finally { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
}

# Copies a log and its rotated copies into the evidence folder. The lock keeps rotation and writers out while they are copied.
function Write-CCFEvidenceLogFile {
    [CmdletBinding()]
    param([string]$Log, [string]$LogFolder)

    $sources = @(for ($i = 100; $i -ge 1; $i--) { if ([System.IO.File]::Exists("$Log.$i")) { "$Log.$i" } })
    if ([System.IO.File]::Exists($Log)) { $sources += $Log }
    if ($sources.Count -eq 0) { throw "The log does not exist: $Log" }
    $mutex = Get-CCFFileMutex -Path $Log
    $locked = $false
    try {
        if ($null -ne $mutex) { try { $locked = $mutex.WaitOne(10000) } catch [System.Threading.AbandonedMutexException] { $locked = $true } }
        foreach ($source in $sources) {
            $target = Join-Path $LogFolder ([System.IO.Path]::GetFileName($source))
            $in = [System.IO.File]::Open($source, 'Open', 'Read', 'ReadWrite')
            try { $out = [System.IO.File]::Create($target); try { $in.CopyTo($out) } finally { $out.Dispose() } }
            finally { $in.Dispose() }
        }
    }
    finally { if ($locked) { $mutex.ReleaseMutex() } }
}

# Packs one log into the evidence folder and checks the copy. Returns the manifest entry of the log and the anchors it used.
function Export-CCFEvidenceLog {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Log, [string]$LogFolder, [int]$Index, [string]$ChainId, [string]$ChainKeyPath, [string[]]$PublicKeyPath, [string]$EventLogSource, [int]$EventId)

    $null = [System.IO.Directory]::CreateDirectory($LogFolder)
    $copy = Join-Path $LogFolder ([System.IO.Path]::GetFileName($Log))
    Write-CCFEvidenceLogFile -Log $Log -LogFolder $LogFolder
    $check = @{ Path = $copy; IncludeRotated = $true }
    if ($ChainId) { $check.ChainId = $ChainId }
    if ($ChainKeyPath) { $check.ChainKeyPath = $ChainKeyPath }
    if ($PublicKeyPath) { $check.PublicKeyPath = $PublicKeyPath }
    $anchors = @()
    $allAnchors = @()
    if ($EventLogSource) {
        $filter = @{ EventLogSource = $EventLogSource; EventId = $EventId; Path = $Log }
        if ($ChainId) { $filter.ChainId = $ChainId }
        $anchors = @(Get-CCFChainAnchor @filter)
        $check.ExpectedLastHash = $anchors
        $allAnchors = @($anchors | ForEach-Object { [ordered]@{ Log = $Log; File = $_.File; Category = $_.Category; Hash = $_.Hash; ChainId = $_.ChainId; Time = $_.Time.ToString('o') } })
    }
    $result = Test-CCFLogChain @check
    $files = @(Get-ChildItem -LiteralPath $LogFolder -File | Sort-Object Name | ForEach-Object {
            [ordered]@{ Name = "$('{0:d2}' -f $Index)/$($_.Name)"; Length = $_.Length; Sha256 = (Get-CCFFileSha256 -Path $_.FullName) }
        })
    $entry = [ordered]@{
        Path = $Log; Files = $files; Anchors = $anchors.Count
        Check = [ordered]@{
            Valid = $result.Valid; Entries = $result.Entries; KeyedEntries = $result.KeyedEntries; BrokenAt = if ($result.BrokenAt) { $result.BrokenAt.Replace($LogFolder, [System.IO.Path]::GetDirectoryName($Log)) } else { $null }
            Reason = $result.Reason; ReasonCode = $result.ReasonCode; LastHash = $result.LastHash; ChainId = $result.ChainId; ExternalHashes = $result.ExternalHashes
            MissingHashes = $result.MissingHashes; ClockWarnings = @($result.ClockWarnings | ForEach-Object { $_.Replace($LogFolder, [System.IO.Path]::GetDirectoryName($Log)) })
            ArchivedUntil = if ($result.ArchivedUntil) { $result.ArchivedUntil.ToString('o') } else { $null }
        }
    }
    return [pscustomobject]@{ Entry = $entry; Anchors = $allAnchors }
}

# Copies each folder into the evidence package and hashes the copy. Returns one manifest entry per folder.
function Export-CCFEvidenceFolder {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([string[]]$Folder, [string]$Staging, [string]$FolderLog)

    $recorded = @{}
    if ($FolderLog) { foreach ($entry in @(Get-CCFFolderEntry -LogPath (Get-CCFFolderLogPath -LogPath $FolderLog) -IncludeRotated)) { $recorded[$entry.Path] = $entry.Hash } }
    $index = 0
    foreach ($item in $Folder) {
        $index++
        $source = Get-CCFFolderHash -Path $item
        $target = Join-Path (Join-Path $Staging 'folders') ('{0:d2}-{1}' -f $index, [System.IO.Path]::GetFileName($source.Path))
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
        Copy-Item -LiteralPath $source.Path -Destination $target -Recurse -Force
        $copy = Get-CCFFolderHash -Path $target
        $last = $recorded[$source.Path]
        [ordered]@{
            Path = $source.Path; Copy = "folders/$([System.IO.Path]::GetFileName($target))"; Hash = $source.Hash; Files = $source.Files
            CopyMatches = $copy.Hash -eq $source.Hash; Recorded = $last; Matches = if ($FolderLog) { $last -eq $source.Hash } else { $null }
        }
    }
}

function Get-CCFFolderHash {
    <#
    .SYNOPSIS
        The SHA-256 of a folder and everything in it: the hash of each file with its relative path, in order.

    .DESCRIPTION
        Returns Path, Hash and Files. The hash covers every file under the folder (hidden ones too) by relative path,
        with '/' as separator, in ordinal order, as "<path>=<sha256>" lines: renaming, changing, adding or removing
        a file changes it. Empty folders do not count.

    .PARAMETER Path
        The folder.

    .EXAMPLE
        (Get-CCFFolderHash -Path .\reports\20261126-101500).Hash
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)][string]$Path)
    $root = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)).TrimEnd('\', '/')
    if (-not [System.IO.Directory]::Exists($root)) { throw "The folder does not exist: $root" }
    $entries = @{}
    foreach ($file in [System.IO.Directory]::GetFiles($root, '*', [System.IO.SearchOption]::AllDirectories)) {
        $entries[$file.Substring($root.Length + 1).Replace('\', '/')] = $file
    }
    $names = [string[]]@($entries.Keys)
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $lines = foreach ($name in $names) { "$name=$(Get-CCFFileSha256 -Path $entries[$name])" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($lines -join "`n")))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
    return [pscustomobject]@{ Path = $root; Hash = $hash; Files = $names.Count }
}

function Get-CCFFolderLogPath {
    <#
    .SYNOPSIS
        The log of the folder chain: the one given, or CCF_Folders.log in the Logs folder.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$LogPath)
    if ($LogPath) { return [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($LogPath)) }
    return Join-Path (Get-CCFPath -Target 'Logs') 'CCF_Folders.log'
}

$script:CCFChain.FolderLineRegex = [regex]'^\[(?<t>\d{4}-\d{2}-\d{2}T[0-9:.]+Z)\] \[INFO\] \[Folders\] \[FOLDER\] (?<h>[0-9a-f]{64}) files=(?<n>\d+) (?<p>.+)$'

function Get-CCFFolderEntry {
    <#
    .SYNOPSIS
        The folders recorded in a folder chain log, oldest first: Time, Hash, Files and Path. Only chained lines count.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory = $true)][string]$LogPath, [switch]$IncludeRotated)
    $CCFChain = $script:CCFChain
    $files = @()
    if ($IncludeRotated) { for ($i = 100; $i -ge 1; $i--) { if ([System.IO.File]::Exists("$LogPath.$i")) { $files += "$LogPath.$i" } } }
    if ([System.IO.File]::Exists($LogPath)) { $files += $LogPath }
    foreach ($file in $files) {
        foreach ($line in [System.IO.File]::ReadAllLines($file, [System.Text.Encoding]::UTF8)) {
            $part = Split-CCFChainLine -Line $line
            if (-not $part.Hash) { continue }
            $text = $part.Text -replace ' #id=[A-Za-z0-9._-]{1,64}$', '' -replace ' #by=\S+$', ''
            # Folders recorded by version 3.2 and later carry the folder's creation time (' #created=<time>'); older ones do not.
            $created = $null
            $tag = [regex]::Match($text, ' #created=([0-9T:.Z-]+)$')
            if ($tag.Success) {
                $created = [datetime]::Parse($tag.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
                $text = $text.Substring(0, $tag.Index)
            }
            $m = $CCFChain.FolderLineRegex.Match($text)
            if (-not $m.Success) { continue }
            [pscustomobject]@{ Time = Get-CCFLineTime -Line $text; Hash = $m.Groups['h'].Value; Files = [int]$m.Groups['n'].Value; Path = $m.Groups['p'].Value; Created = $created }
        }
    }
}

# The last recorded entry of each folder, with Basis: the time that -KeepDays counts from. LastRecord is the time of
# the last record (the default of earlier versions), FirstRecord the time the folder was first recorded, and Created
# the folder's creation time as recorded (folders recorded before that was kept fall back to FirstRecord).
function Get-CCFFolderBasis {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([object[]]$Entries, [string]$KeepFrom)

    $first = @{}
    $last = [ordered]@{}
    foreach ($entry in $Entries) {
        if (-not $first.ContainsKey($entry.Path)) { $first[$entry.Path] = $entry }
        $last[$entry.Path] = $entry
    }
    foreach ($path in $last.Keys) {
        $entry = $last[$path]
        $basis = switch ($KeepFrom) {
            'FirstRecord' { $first[$path].Time }
            'Created' {
                $withCreated = @($Entries | Where-Object { $_.Path -eq $path -and $null -ne $_.Created } | Select-Object -First 1)
                if ($withCreated.Count) { $withCreated[0].Created } else { $first[$path].Time }
            }
            default { $entry.Time }
        }
        [pscustomobject]@{ Path = $entry.Path; Hash = $entry.Hash; Time = $entry.Time; Basis = $basis }
    }
}

function Add-CCFFolderHash {
    <#
    .SYNOPSIS
        Records the hash of a folder (Get-CCFFolderHash) as a chained line of a folder chain log.

    .DESCRIPTION
        Appends "[FOLDER] <hash> files=<n> <path>" to the log (CCF_Folders.log in the Logs folder by default),
        chained like the chained categories: with the identifier, the key and, when Initialize-CCFLogger -WriterInfo
        was used, who wrote it. The new head goes to the Register-CCFChainAnchor registration of the Folders
        category. Test-CCFFolderChain checks the log and that the folders still have the hash recorded last.
        Returns Folder, Hash, Files, Log, Head and Anchored. Head is the new chain hash of the log, always. Anchored is $null
        unless -AnchorEventLogSource is given: then it says whether the event log accepted the head. The head is anchored
        by this call alone, so no Register-CCFChainAnchor is needed in the process that records the folder.

    .PARAMETER Folder
        The folder, for example a report folder that will not change any more.

    .PARAMETER LogPath
        The folder chain log. Defaults to CCF_Folders.log in the Logs folder.

    .PARAMETER AnchorEventLogSource
        Also write the new head to the Windows Application log with this source name (see Save-CCFChainAnchor). Windows only,
        or the memory store (Set-CCFAnchorStore).

    .PARAMETER AnchorEventId
        The event ID of that anchor. Defaults to 1100.

    .EXAMPLE
        Add-CCFFolderHash -Folder .\reports\20261126-101500

        Records the report folder, so changes to it show later.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][string]$Folder,
        [string]$LogPath,
        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')]
        [string]$AnchorEventLogSource,
        [ValidateRange(1, 65535)]
        [int]$AnchorEventId = 1100
    )
    $CCFChain = $script:CCFChain
    $CCFLog = $script:CCFLog
    if ($AnchorEventLogSource -and ($IsLinux -or $IsMacOS) -and $CCFChain.AnchorStore -ne 'Memory') { throw 'Anchors in the event log need Windows.' }
    $log = Get-CCFFolderLogPath -LogPath $LogPath
    $folderHash = Get-CCFFolderHash -Path $Folder
    $line = '[{0}] [INFO] [Folders] [FOLDER] {1} files={2} {3}' -f [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ'), $folderHash.Hash, $folderHash.Files, (ConvertTo-CCFLogText -Text $folderHash.Path)
    # The folder's creation time, kept in the line: Test-CCFFolderChain -KeepFrom Created counts from it. Moving the
    # folder can change its creation time on disk, so the time recorded when the folder was first seen is the one kept.
    $created = [System.IO.Directory]::GetCreationTimeUtc($folderHash.Path).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $line += " #created=$created"
    if ($null -ne $CCFLog.WriterInfo) { $line += " #by=$($CCFLog.WriterInfo.Tag)" }
    $head = Add-CCFLogText -Path $log -Text ($line + [Environment]::NewLine) -MaxMB $CCFLog.MaxLogSizeMB -MaxRolling $CCFLog.MaxLogRolling -Chain -ChainId $CCFChain.Id
    Invoke-CCFChainAnchor -Path $log -Category 'Folders' -Hash $head
    # Anchored is $null when no event log source was given; otherwise whether the event log accepted the head.
    $anchored = $null
    if ($AnchorEventLogSource) {
        $anchor = [pscustomobject]@{ Path = $log; Category = 'Folders'; Hash = $head; ChainId = $CCFChain.Id; Time = [DateTime]::UtcNow }
        $anchored = [bool](Write-CCFAnchorEvent -Source $AnchorEventLogSource -EventId $AnchorEventId -Message (ConvertTo-CCFAnchorMessage -Anchor $anchor))
    }
    return [pscustomobject]@{ Folder = $folderHash.Path; Hash = $folderHash.Hash; Files = $folderHash.Files; Log = $log; Head = $head; Anchored = $anchored }
}

function Test-CCFFolderChain {
    <#
    .SYNOPSIS
        Checks a folder chain log (Add-CCFFolderHash) and that the folders still have the hash recorded last.

    .DESCRIPTION
        Runs Test-CCFLogChain on the log (with -IncludeRotated, -ExpectedLastHash, -EventLogSource, -ChainKeyPath and
        -ChainId as given), then compares each folder with the last hash recorded for it. Returns Valid, Reason,
        Entries, Folders, Changed (folders whose content changed), Missing (folders that no longer exist),
        DeletedEarly (missing folders whose -KeepFrom time is less than -KeepDays ago), ReasonCode and ReasonData (see
        Docs/Verification-Codes.md), and Chain (the Test-CCFLogChain result).
        Folders deleted on purpose, for example by age, are listed in Missing but do not make the result invalid,
        unless they were recorded less than -KeepDays ago.

    .PARAMETER LogPath
        The folder chain log. Defaults to CCF_Folders.log in the Logs folder.

    .PARAMETER Root
        Look for each folder by its name in this folder, instead of at the path recorded (the folders were moved).

    .PARAMETER KeepDays
        Folders are kept at least this many days: a missing folder recorded more recently makes the result invalid.

    .PARAMETER KeepFrom
        What KeepDays counts from. LastRecord (the default, as in earlier versions): the last time the folder was recorded,
        so a folder recorded again after a year and then deleted at 180 days is reported as deleted early. Created: the
        folder's creation time, as recorded with the folder (folders recorded before version 3.2 fall back to FirstRecord).
        FirstRecord: the first time the folder was recorded. Created is the one that matches a rule like "delete reports
        180 days after they were made". Missing folders are still listed in Missing whichever is used.

    .PARAMETER IncludeRotated
        Also check the rotated copies of the log.

    .PARAMETER ExpectedLastHash
        Heads of the log kept elsewhere (see Test-CCFLogChain).

    .PARAMETER EventLogSource
        Check the anchors of the log in the event log (see Test-CCFLogChain).

    .PARAMETER EventId
        The event ID of those anchors. Defaults to 1100.

    .PARAMETER ChainKeyPath
        The key the log was signed with (see Test-CCFLogChain).

    .PARAMETER ChainId
        The identifier the log must carry (see Test-CCFLogChain).

    .PARAMETER PublicKeyPath
        Public key files that check the signed lines (see Test-CCFLogChain).

    .EXAMPLE
        Test-CCFFolderChain -IncludeRotated -KeepDays 180 -EventLogSource 'MyApp'

        Checks the report folders, which are deleted after 180 days.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$LogPath,
        [string]$Root,
        [ValidateRange(1, 36500)][int]$KeepDays,
        [ValidateSet('LastRecord', 'FirstRecord', 'Created')][string]$KeepFrom = 'LastRecord',
        [switch]$IncludeRotated,
        [object[]]$ExpectedLastHash,
        [ValidatePattern('^[A-Za-z0-9 ._-]{1,64}$')][string]$EventLogSource,
        [ValidateRange(1, 65535)][int]$EventId = 1100,
        [string]$ChainKeyPath,
        [ValidatePattern('^[A-Za-z0-9._-]{1,64}$')][string]$ChainId,
        [string[]]$PublicKeyPath
    )

    $log = Get-CCFFolderLogPath -LogPath $LogPath
    $check = @{ Path = $log; IncludeRotated = $IncludeRotated }
    foreach ($name in 'ExpectedLastHash', 'EventLogSource', 'EventId', 'ChainKeyPath', 'ChainId', 'PublicKeyPath') { if ($PSBoundParameters.ContainsKey($name)) { $check[$name] = $PSBoundParameters[$name] } }
    $chain = Test-CCFLogChain @check
    $entries = @(Get-CCFFolderEntry -LogPath $log -IncludeRotated:$IncludeRotated)
    $last = [ordered]@{}
    foreach ($entry in $entries) { $last[$entry.Path] = $entry }
    $since = if ($KeepDays) { [DateTime]::UtcNow.AddDays(-$KeepDays) } else { $null }
    $state = Compare-CCFFolderState -Entries @(Get-CCFFolderBasis -Entries $entries -KeepFrom $KeepFrom) -Root $Root -Since $since
    $changed = $state.Changed
    $missing = $state.Missing
    $early = $state.DeletedEarly
    $reason = $chain.Reason
    $code = $chain.ReasonCode
    $data = $chain.ReasonData
    if (-not $reason -and $changed.Count) {
        $reason = "The content of $($changed.Count) folder(s) changed after it was recorded."
        $code = 'FolderChanged'; $data = [pscustomobject]@{ Paths = @($changed.Path) }
    }
    if (-not $reason -and $early.Count) {
        $reason = "$($early.Count) folder(s) were deleted before $KeepDays days."
        $code = 'FolderDeletedEarly'; $data = [pscustomobject]@{ Paths = @($early.Path); KeepDays = $KeepDays; KeepFrom = $KeepFrom }
    }
    return [pscustomobject]@{
        Valid = $chain.Valid -and $changed.Count -eq 0 -and $early.Count -eq 0; Reason = $reason; ReasonCode = $code; ReasonData = $data
        Entries = $entries.Count; Folders = $last.Count; Changed = $changed; Missing = $missing; DeletedEarly = $early; Chain = $chain
    }
}

# Compares each recorded folder with what is on disk now: folders whose content changed, folders that are missing,
# and the missing ones recorded after the -KeepDays cutoff (deleted early).
function Compare-CCFFolderState {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([object[]]$Entries, [string]$Root, [object]$Since)

    $changed = @(); $missing = @(); $early = @()
    foreach ($entry in $Entries) {
        $target = if ($Root) { Join-Path $Root ([System.IO.Path]::GetFileName($entry.Path)) } else { $entry.Path }
        if ([System.IO.Directory]::Exists($target)) {
            $now = Get-CCFFolderHash -Path $target
            if ($now.Hash -ne $entry.Hash) { $changed += [pscustomobject]@{ Path = $target; Recorded = $entry.Hash; Now = $now.Hash; Time = $entry.Time } }
        }
        else {
            $missing += [pscustomobject]@{ Path = $target; Recorded = $entry.Hash; Time = $entry.Time; Basis = $entry.Basis }
            if ($null -ne $Since -and $null -ne $entry.Basis -and $entry.Basis -gt $Since) { $early += $missing[-1] }
        }
    }
    return [pscustomobject]@{ Changed = $changed; Missing = $missing; DeletedEarly = $early }
}

function Get-CCFFileSha256 {
    <#
    .SYNOPSIS
        SHA-256 (lowercase hex) of a file.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try { return [System.BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $sha.Dispose() }
}
