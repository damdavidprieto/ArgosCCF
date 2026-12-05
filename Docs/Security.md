# Security

What ArgosCCF does to protect the scripts that use it, what it does not do, and how to use it safely.
To report a vulnerability, see [SECURITY.md](../SECURITY.md).

## Secret redaction

Every message and data object passed to `Write-CCFLog` (and the level shortcuts, and the security,
audit and error records) goes through `Protect-CCFSensitiveData` before it reaches the console, a
provider, the SIEM provider or a file. Text is checked in this order
(`Get-CCFRedactionPattern` lists the rules):

| Step | What is redacted | Example result |
|---|---|---|
| 1. Registered values | Every occurrence of a value passed to `Register-CCFSecret` (and its URL-encoded form) | `login failed for [REDACTED]` |
| 2. Private keys | PEM blocks from `-----BEGIN ... PRIVATE KEY-----` to the END line | `[REDACTED-PRIVATE-KEY]` |
| 3. URLs | The password in `scheme://user:password@host` | `https://admin:[REDACTED]@host` |
| 4. Authorization | `Authorization` and `Proxy-Authorization` headers; the scheme is kept | `Authorization: Basic [REDACTED]` |
| 5. Bearer tokens | `Bearer <token>` anywhere | `Bearer [REDACTED]` |
| 6. Connection strings | `Password`, `Pwd`, `AccountKey` and shared access keys, up to the next `;` (spaces included) | `User Id=sa;Password=[REDACTED];` |
| 7. Known token formats | JSON web tokens; GitHub (`ghp_`, `github_pat_`...), AWS access key IDs (`AKIA`...), Slack (`xoxb-`...), Stripe (`sk_live_`...), Google (`AIza`...), npm (`npm_`) and `sk-` keys | `token [REDACTED]` |
| 7b. XML and command lines | Elements such as `<password>`; `-Password x`, `--token x`, `/pass:x` in any program; the password options of `net`, `rasdial`, `schtasks` and other Windows tools, PsTools, `sqlcmd`, `mysql`, `curl -u`, container logins, `sshpass`, 7-Zip, RAR, `zip`, `openssl`, `certutil` and `netsh`; literals of `ConvertTo-SecureString` | `net user bob [REDACTED] /add` |
| 7c. Encoded commands | PowerShell `-EncodedCommand`: 32 bits of its SHA-256 and its length. The same command gives the same fingerprint; someone who already suspects the exact content could check the guess. With `Set-CCFRedactionOption -EncodedCommand Decode`, the decoded command with its secrets redacted (the encoded text is never kept: a password inside it would escape every rule) | `-EncodedCommand [ENCODED 1a2b3c4d 120 chars]` |
| 8. Your patterns | Regular expressions added with `Register-CCFRedactionPattern` | `[REDACTED]` |
| 9. Key/value pairs | `key=value`, `key: value`, `"key": "value"` and quoted values with spaces, when the key names a secret: password, passwd, passphrase, contrasena (with or without the tilde), secret, token, api key, access key, private key, account key, shared key, credential, cookie, session id, signature, connection string (also inside longer keys such as `db_password` or `ClientSecret`), keys that end in signature, and the exact keys pwd, pass, pw, pin, sig, sas, pat, clave. Keys that describe a secret (`MinimumPasswordLength`, `PasswordLastSet`, `credential.helper`) and unquoted values that cannot be one (true, false, null, `{`, and code such as `$x = $y` or `$x = Read-Host`) are kept | `{"password":"[REDACTED]"}` |
| 10. Random-looking words | 20 or more characters mixing upper case, lower case and digits (see `Test-CCFEntropyContent`). GUIDs, SIDs, hashes, paths, URLs, host names, command names, Store app packages and words joined to hexadecimal parts are left alone | `key [REDACTED-ENTROPY]` |

Hashtables, objects and arrays are copied and checked recursively: values whose key names a secret
become `[REDACTED]` (true/false values are kept), `SecureString` values become `[REDACTED]`, and
`PSCredential` and `NetworkCredential` objects keep only the user name. Other objects are replaced by
their text form, redacted, so a password stored in one of their properties is never serialized.
Values nested more than five levels deep become `[DEPTH-LIMIT]` instead of being written unchecked.

**Fail closed.** Every rule, built-in or yours, has a time limit of 500 ms per text. If a rule runs out
of time or fails, the whole text is replaced by `[REDACTED: the text could not be checked for secrets]`:
an entry can lose its content, but never leak a secret because a rule broke.

```powershell
Protect-CCFSensitiveData -InputData 'Server=db01;User Id=sa;Password=P@ss w0rd;Encrypt=True'
# Server=db01;User Id=sa;Password=[REDACTED];Encrypt=True

Protect-CCFSensitiveData -InputData 'Authorization: Basic dXNlcjpwYXNz'
# Authorization: Basic [REDACTED]

Protect-CCFSensitiveData -InputData 'key Xk9fQ2mLp7RtZ4vNw8Bc'
# key [REDACTED-ENTROPY]
```

### Register the secrets your script uses

Rules recognize formats; they cannot know that `Verano2026` is your password. Register the values your
script reads, and they are redacted wherever they appear, even inside an error message from another
module:

```powershell
$cred = Get-Credential
Register-CCFSecret -Credential $cred                      # its password
Register-CCFSecret -Value $env:DEPLOY_TOKEN               # any string of 4 or more characters
Register-CCFRedactionPattern -Name 'ContosoKey' -Pattern '\bCTS-[0-9A-F]{24}\b'   # your own format
```

Registered values and patterns are kept in memory, for the current session only.

### Use it with other loggers and with files

The redaction does not depend on ArgosCCF's own logger:

```powershell
Write-PSFMessage -Message (Protect-CCFSensitiveData "Calling $uri with $body")   # PSFramework
Write-Verbose (Protect-CCFSensitiveData $response)
Protect-CCFLogFile -Path .\transcript.txt          # writes transcript.redacted.txt
```

Redaction is a safety net, not a guarantee. A secret that no rule knows, that was not registered and
that does not look random (for example a long lower-case passphrase after an unrelated word) is not
detected. Do not log secrets on purpose, and register the ones your script handles.

## Log integrity

- **Tamper-evident logs.** `Initialize-CCFLogger -Chain` hashes every line with the one before it.
  `Register-CCFChainAnchor` passes each new head to your code, to keep it out of the writer's reach, and
  `Test-CCFLogChain` checks the chain, also across rotated copies: when rotation deletes the oldest copy, the next
  file records where it ended (also when `Remove-CCFOldLog` deletes it), so retention is not mistaken for
  tampering. `-Strict` makes an entry that cannot be written throw an error.
  The chain alone proves little: whoever can write the file can rewrite it and compute new hashes. Two things
  close that gap:
  - **A key** (`New-CCFChainKey`, then `Initialize-CCFLogger -ChainKeyPath`): every line carries an HMAC with a key
    that Windows DPAPI protects for the account that writes the log, so another account that can write the file
    still cannot write valid lines. A process running as that same account can use the key.
  - **A signing key** (`New-CCFSigningKey`, then `Initialize-CCFLogger -SigningKeyPath`): every line is signed with an
    ECDSA private key that only SYSTEM, the Administrators and the accounts given with `-Signer` can read. Anyone can
    check the log with the public key alone (`Test-CCFLogChain -PublicKeyPath`). See the section below for what this
    does and does not protect.
  - **Anchors** kept where the writer cannot change them, which show lines deleted from the end:
    `Initialize-CCFLogger -AnchorEventLogSource` (in every process that writes the logs),
    `Save-CCFChainAnchor -EventLogSource` and `Add-CCFFolderHash -AnchorEventLogSource` (per call, without a
    registration in the process), or `Register-CCFChainAnchor -EventLogSource` for your own callback.

  `Test-CCFLogChain -EventLogSource ... -ChainKeyPath ...` checks both in one step (it reports `ExternalHashes` and
  `KeyedEntries`), `Test-CCFHealth -VerifyChain` does it for the logs of the session, and `Export-CCFEvidence` packs
  the logs, their anchors and the result into a zip whose SHA-256 you can keep elsewhere. `Test-CCFLogChain` also
  reports `ClockWarnings`, lines dated earlier than the one before, which is how a clock set back to hide when
  something happened shows up.
- **Anchors for what is not a log.** `Write-CCFAnchor` and `Get-CCFAnchor` keep and read your own hashes (a report, a
  settings file, a heartbeat) in the Application log, as `<kind> <text>` events with your source and event IDs.
  `Register-CCFChainAnchor -Category` anchors only some logs, each with its own interval, and `Save-CCFChainAnchor`
  anchors the last head at the end of a task. Chain anchors carry a key of the log's folder, so a copy of the
  program in another folder that writes logs with the same names and the same source causes no false alarm.
  `Set-CCFAnchorStore -Store Memory` keeps tests away from the event log. Any program can write events with any
  source: an anchor that does not match raises an alarm, it never hides a change.
- **Folders that must not change.** `Add-CCFFolderHash` records the hash of a folder (every file and its path) as a
  chained line, and `Test-CCFFolderChain` checks the chain and that the folders still have that hash; folders deleted
  by age are listed, and only count as a problem when they are younger than `-KeepDays`. `-KeepFrom` chooses what
  that counts from: the last record (the default, as before), the first record, or the folder's creation time, which
  each record keeps (`Created` is the one for a rule such as "delete reports 180 days after they were made").
  `Export-CCFEvidence -Folder` includes them in the package.
- **Keys for two accounts.** `New-CCFChainKey -Reader` protects the key for the computer and lets only the accounts
  given (and SYSTEM and Administrators) read the file. Any process of those accounts can sign lines: it protects
  against the other accounts, not against malware running as a reader.
- **Who wrote each line.** `Initialize-CCFLogger -WriterInfo` adds the account, whether it was elevated and the
  process ID to every line; in a chained log they are part of what is hashed.
- **One entry, one line.** Line breaks in messages are written as the text `\n`, and other control
  characters are removed, so a message cannot add fake entries to a log file.
- **No terminal escape sequences.** ANSI escape sequences are removed, so a message cannot recolor
  or hide console output.
- **No lost entries.** Each write locks the file with a named mutex, so runspaces and processes of the
  same user session that log to the same file at the same time neither lose nor interleave entries.
  Files are rotated by size before every write, so a long session cannot fill the disk with one file.
- **Background writing keeps what matters synchronous.** With `Initialize-CCFLogger -Background`,
  `Write-CCFLog` returns before the entry is on disk. ERROR and CRITICAL entries, Security and Audit
  records and entries logged with `-NoBuffer` still wait until they are written, together with every
  entry queued before them. A full queue makes the caller wait rather than drop entries, and the queue
  is written out when PowerShell exits normally or the module is removed. Entries still queued when
  the process is killed or crashes are lost, so leave it off where every entry must survive a crash,
  and check `Get-CCFLogWriter` (or `Test-CCFHealth`) for writes that failed.
- **Log files stay in the Logs folder.** `-Category` and `Initialize-CCFLogger -FileName` accept only
  letters, digits, `.`, `-` and `_`. Only the script itself can choose another folder, with
  `Initialize-CCFLogger -Path`.
- **Every account can take the write lock.** On Windows the lock of a log file is created so that any account can
  open it, so a program running as administrator and the same program without elevation can write the same files.
  If a lock cannot be opened, the entry is written without it rather than lost.
- **Logs are kept per user, outside the module.** ArgosCCF never writes into the folder it
  is installed in. Logs go to the data folder: `$env:CCF_DATA_PATH`, or `ArgosCCF`
  under `%LOCALAPPDATA%` (`$XDG_DATA_HOME` or `~/.local/share` on Linux and macOS). Updating or
  removing the module keeps them, and an all-users install works without administrator rights.

Security and audit events have their own commands and files:

```powershell
Write-CCFSecurityRecord -Type 'PathTraversal' -Source 'UserInput' -Payload '../../etc/passwd'   # CCF_Security.log
Write-CCFAuditRecord -Action 'ConfigChange' -User $env:USERNAME -Resource 'ccf_core'           # CCF_Audit.log
try { ... } catch { Write-CCFErrorRecord -ErrorRecord $_ -Context 'Backup' }                   # CCF_Errors.log
```

To review them, read the files in `Get-CCFPath -Target Logs`. With `Initialize-CCFLogger -JsonOutput`
each line is a JSON object:

```powershell
Get-Content (Join-Path (Get-CCFPath -Target Logs) 'CCF_Security.log')
```

## Signed logs: model and limits

This section describes the signing of chained logs (`New-CCFSigningKey`, `Initialize-CCFLogger -SigningKeyPath`,
`Test-CCFLogChain -PublicKeyPath`). A signing key is an ECDSA P-256 key pair from .NET, with no extra dependency.

**The model.** Each chained line gets `#chain=<hash> #sig=<signature>`. The hash is the chain hash, which depends on
the line and on the line before it. The signature is made with the private key over a digest of the chain hash and
the line's own text, so it binds the text too, including the text of the first line of a file. Checking a line means
recomputing its hash and verifying the signature with a public key. The checker never needs the private key.

**What it protects against.**

- Someone who cannot read the private key cannot write a valid line, change a signed line or insert one. Recomputing
  the hashes does not help: the signatures then fail (`SignatureInvalid`), and a line added after the signed ones is
  reported as unsigned (`UnsignedLineAfterSigned`).
- Every account can check the logs: the public key file is readable by everyone, and only administrators can change
  it. `Test-CCFLogChain -PublicKeyFingerprint` pins the key you trust, so a replaced public key file is detected.
- The private key is protected by its permissions, which allow only SYSTEM, the Administrators and the accounts given
  with `-Signer`, and by DPAPI for the computer, so a copy of the file does not work on another computer.
- Changing the text of a signed line, the first line of a file included, breaks its signature even if its hash is
  kept. `-IncludeRotated` is not needed for this.

**What it does not protect against.**

- **Administrators.** They can read the private key, change its permissions and sign anything. Lines written by an
  administrator, or by a process running as one, are not protected against administrators. Keep anchors where they
  cannot change them.
- **The signing account.** A process running as an account that can read the private key signs whatever it writes.
  A compromised service writes valid forged lines.
- **Deleted lines and old copies.** A signature cannot show what is no longer in the file: lines removed from the end,
  the whole file deleted, or the file replaced by an older valid copy. Anchors (see above) and the last hash kept
  elsewhere (`Get-CCFLogChainHead`, `-ExpectedLastHash`) show those.
- **Lines written before the signing key was in use.** They are checked as chained lines only. A log that starts
  unsigned and is signed later verifies; one whose last lines are not signed does not (`LastLinesNotSigned`).
- **Replacing the key.** `New-CCFSigningKey -Force` makes logs signed with the old key checkable only with the old
  public key. Keep every public key you used.
- **Malware running as the signing account**, and the clock of the machine: lines carry the time the writer had.

**Not verified yet.** These parts are written and reviewed, but were not run under the conditions they are for:

- sin verificar en sesión elevada: creating the key with `New-CCFSigningKey`, including its owner (Administrators), its
  permissions (only SYSTEM, the Administrators and the `-Signer` accounts can read the private key) and the DPAPI
  protection for the computer. Two tests of these paths run only in an elevated Windows session and are skipped otherwise.
- sin verificar en sesión elevada: a service account such as `NT AUTHORITY\LOCAL SERVICE` reading the key with `-Signer`,
  and an ordinary account being refused.
- sin verificar en PowerShell 7.0: the module declares PowerShell 7.0; the tests ran on PowerShell 7.6.10.

**Practical rules.** Create the key from an elevated session, and keep its folder writable only by administrators, so
that no ordinary account can replace the key file or the public key file. Give the signing service's account with
`-Signer`, keep the public key file and its fingerprint where the checkers can read them, and anchor the heads with an
event log source. Always check with `-PublicKeyPath` (or from a session that has the signing key): a check that is
given no public key accepts a log that was rewritten without signatures. Run
`Test-CCFLogChain -IncludeRotated -PublicKeyPath ... -PublicKeyFingerprint ... -EventLogSource ...` to check all of it
in one step. The codes it returns are listed in [Verification-Codes.md](Verification-Codes.md).

## Checklist

- [ ] Keep the module folder writable only by administrators.
- [ ] Register the secrets your script reads with `Register-CCFSecret` (or `-Credential`), right after
      reading them.
- [ ] Add `Register-CCFRedactionPattern` rules for secret formats specific to your organization.
- [ ] Run `Protect-CCFLogFile` on transcripts and on logs written by other tools before sharing them.
- [ ] Keep secrets out of log messages.
- [ ] Use `Write-CCFSecurityRecord` and `Write-CCFAuditRecord` for events that must be traceable, and
      review `CCF_Security.log` and `CCF_Audit.log`.
- [ ] Keep ArgosCCF up to date: `Update-Module ArgosCCF`.
