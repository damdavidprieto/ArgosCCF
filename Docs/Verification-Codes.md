# Verification codes

`Test-CCFLogChain`, `Test-CCFFolderChain`, `Test-CCFHealth` and `Export-CCFEvidence` report why a check failed in three
forms:

- `Reason`: an English sentence. It can change between versions; do not match on it.
- `ReasonCode`: a stable code, listed below. Use it to choose your own message, in any language.
- `ReasonData`: the details the code describes (a file, a line number, hashes, folders). Its fields are listed per code.

`ReasonCode` and `ReasonData` are empty when the check passes. A check that cannot run at all (for example a key that
this account cannot read) throws, and `Test-CCFHealth` reports it with the code `CheckFailed`.

`BrokenAt` (`<file>:<line>`) is kept for compatibility; `ReasonData.File` and `ReasonData.Line` carry the same place.

## Codes of the log chain

| Code | Returned by | Meaning | `ReasonData` |
|---|---|---|---|
| `HashMismatch` | `Test-CCFLogChain` | A line, or one before it, was changed, inserted or deleted: its hash does not match the line and the one before. | `File`, `Line`, `StoredHash`, `ComputedHash` |
| `LineWithoutHash` | `Test-CCFLogChain` | A line without a chain hash follows chained lines: it was added or changed by hand. | `File`, `Line` |
| `ChainKeyRequired` | `Test-CCFLogChain` | The log is signed with a chain key and no key was given (`-ChainKeyPath`). | `File`, `Line` |
| `UnsignedLineAfterSigned` | `Test-CCFLogChain` | An unsigned line follows signed lines: it was written without the key. | `File`, `Line` |
| `LastLinesNotSigned` | `Test-CCFLogChain` | With a key, the last lines are not signed: the log was rewritten without it. | none |
| `ChainIdMismatch` | `Test-CCFLogChain` | A line carries another chain identifier (`-ChainId`): another program or another copy wrote it. | `File`, `Line`, `ExpectedChainId`, `FoundChainId` |
| `ChainIdMissing` | `Test-CCFLogChain` | No line carries the expected chain identifier. | `ExpectedChainId` |
| `MissingAnchoredHash` | `Test-CCFLogChain` | A hash saved earlier (`-ExpectedLastHash`) is no longer in the log: lines were deleted, or the log was rewritten. | `MissingHashes` |
| `PublicKeyRequired` | `Test-CCFLogChain` | The log is signed with a signing key and there is no public key to check it (`-PublicKeyPath`, or the session's signing key). | `File`, `Line` |
| `SignatureInvalid` | `Test-CCFLogChain` | The signature of a line does not match its text and chain hash under any public key given: the line was not written with the signing key, or it was changed (its text, or its hash, even if the hashes were recomputed). | `File`, `Line`, `Hash` |
| `MixedSigningKinds` | `Test-CCFLogChain` | The log mixes lines signed with a chain key (HMAC) and lines signed with a signing key: two different setups wrote it. | `File`, `Line` |

## Codes of the folder chain

| Code | Returned by | Meaning | `ReasonData` |
|---|---|---|---|
| `FolderChanged` | `Test-CCFFolderChain` | The content of a recorded folder changed after it was recorded. | `Paths` |
| `FolderDeletedEarly` | `Test-CCFFolderChain` | A recorded folder is missing and the time `-KeepDays` counts from (`-KeepFrom`) is less than `-KeepDays` ago. | `Paths`, `KeepDays`, `KeepFrom` |

When the log chain itself fails, `Test-CCFFolderChain` returns the chain's code and data.

## Codes that are not failures

| Code | Returned by | Meaning | `ReasonData` |
|---|---|---|---|
| `ClockBackwards` | `Test-CCFLogChain`, in `ClockWarningData` | A line's time is earlier than the line before by more than `-ClockToleranceSeconds`. The log stays valid: the clock may have been corrected. | `Code`, `File`, `Line`, `Seconds` |

## Codes of the health check

| Code | Returned by | Meaning |
|---|---|---|
| `CheckFailed` | `Test-CCFHealth -VerifyChain` | The check could not run; `Reason` holds the message. |

## Using the codes

```powershell
$result = Test-CCFLogChain -Path $auditLog -IncludeRotated
if (-not $result.Valid) {
    $message = switch ($result.ReasonCode) {
        'HashMismatch'      { "Line $($result.ReasonData.Line) was changed." }
        'LineWithoutHash'   { "Line $($result.ReasonData.Line) was added by hand." }
        'MissingAnchoredHash' { 'Lines were deleted from the end.' }
        default             { $result.Reason }
    }
}
```

The codes are kept between versions. A new code may be added; an existing one keeps its meaning.
