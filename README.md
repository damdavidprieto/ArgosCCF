# ArgosCCF

[![CI](https://github.com/damdavidprieto/ArgosCCF/actions/workflows/ci.yml/badge.svg)](https://github.com/damdavidprieto/ArgosCCF/actions/workflows/ci.yml)
[![PowerShell Gallery](https://img.shields.io/powershellgallery/v/ArgosCCF.svg)](https://www.powershellgallery.com/packages/ArgosCCF)
[![PowerShell 7](https://img.shields.io/badge/PowerShell-7.0%2B-blue.svg)](https://learn.microsoft.com/powershell/scripting/install/installing-powershell)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

Secure logging for PowerShell 7 scripts. Passwords, tokens and keys are removed **before** anything is written,
so a deployment, backup or sync script cannot leak them into a log file, the console or a SIEM.

```powershell
Initialize-CCFLogger -Path (Join-Path $PSScriptRoot 'logs') -FileName 'Deploy.log'
Register-CCFSecret -Credential (Get-Credential)
Write-CCFLogInfo 'Connecting: Server=db01;User Id=sa;Password=P@ss w0rd;Encrypt=True'
Write-CCFLog -Message 'Calling the API' -Data @{ Uri = $uri; ApiKey = $key }
Write-CCFAuditRecord -Action 'Deploy' -User $env:USERNAME -Resource 'web01'
# The first entry is written as: ... Connecting: Server=db01;User Id=sa;Password=[REDACTED];Encrypt=True
```

## What it does

- **Redaction that knows the formats**: key/value pairs and JSON (`"password": "..."`, values with spaces),
  connection strings, credentials in URLs, `Authorization` headers, bearer tokens, private key blocks, JSON web
  tokens, and GitHub, AWS, Slack, Stripe, Google, npm and `sk-` keys. Random-looking strings are caught too, while
  GUIDs, SIDs, hashes, paths and host names are left alone.
- **Command lines**: `net user`, `schtasks /rp`, `curl -u`, `-Password x`, `--token x` and more. A PowerShell
  `-EncodedCommand` is replaced by a short fingerprint.
- **Your own secrets, wherever they appear**: `Register-CCFSecret` takes the values your script reads (or a
  `PSCredential`) and redacts them in any format, even inside an error message from another module.
  `Register-CCFRedactionPattern` adds formats specific to your organization.
- **Fails closed**: every rule has a time limit. If one runs out or fails, the whole text is replaced rather than
  written unchecked.
- **Works with any logger**: `Protect-CCFSensitiveData` redacts text, hashtables, objects and arrays for
  PSFramework, `Write-Verbose` or your own code, and `Protect-CCFLogFile` cleans transcripts and logs that were
  already written.
- **Logs you can check**: one entry is always one line, so messages cannot forge entries or hide text with terminal
  escapes. Chained logs show a changed or deleted line, also across rotation. Signed logs (ECDSA P-256) can be checked
  with a public key alone. Security and audit records go to their own files, and entries can also go to a SIEM.
- **Logs stay yours**: they are kept per user, outside the module folder, so updating or removing the module keeps
  them and an all-users install works without administrator rights.

## What it does not do

- It does not encrypt logs. Protect the folder with file permissions, or with BitLocker.
- Redaction matches the formats it knows and the values you register. A secret in a format it does not know, and not
  registered, is not caught by the pattern rules (the random-string check is a heuristic).
- A signature proves that a signed line has not changed since it was written with the key. It does not prove who
  wrote it or that the writer was honest. The limits are in [docs/Security.md](docs/Security.md).
- It runs on PowerShell 7.0 or later only. Windows PowerShell 5.1 is not supported.

## Installation

```powershell
Install-Module -Name ArgosCCF -Scope CurrentUser
```

The module loads automatically the first time you call one of its commands. Every command has full help:
`Get-Help Protect-CCFSensitiveData -Full`.

## Quick start

```powershell
Initialize-CCFLogger -Path (Join-Path $PSScriptRoot 'logs') -FileName 'Deploy.log'

$cred = Get-Credential
Register-CCFSecret -Credential $cred                 # its password is redacted everywhere from now on

Write-CCFLogInfo "Deploying as $($cred.UserName)"
Write-CCFLog -Message 'Calling the API' -Data @{ Uri = $uri; ApiKey = $key }   # ApiKey: [REDACTED]
Write-CCFAuditRecord -Action 'Deploy' -User $env:USERNAME -Resource 'web01'    # CCF_Audit.log
Write-CCFSecurityRecord -Type 'PathTraversal' -Source 'UserInput' -Payload '../../etc/passwd'
try { Invoke-Deployment } catch { Write-CCFErrorRecord -ErrorRecord $_ -Context 'Deploy' }
```

Without `-Path`, logs go to `ArgosCCF\Logs` under `%LOCALAPPDATA%` (`$XDG_DATA_HOME` or `~/.local/share` on Linux
and macOS), or under `$env:CCF_DATA_PATH` when it is set. `Get-CCFPath -Target Logs` shows where.
`Initialize-CCFLogger -JsonOutput` writes one JSON object per line for a log shipper.

For scripts that log a lot, `Initialize-CCFLogger -Background` writes the files from a background worker. Errors,
critical entries and security and audit records still wait until they are on disk, and nothing queued is lost when
PowerShell exits.

### With another logger, or on existing files

```powershell
Write-PSFMessage -Message (Protect-CCFSensitiveData "Calling $uri with $body")   # PSFramework
$safe = Protect-CCFSensitiveData @{ User = 'bob'; Password = 'x'; Items = @('token=abc') }

Start-Transcript -Path .\deploy.txt; .\Deploy.ps1; Stop-Transcript
Protect-CCFLogFile -Path .\deploy.txt                # writes deploy.redacted.txt
```

`Get-CCFRedactionPattern` lists every rule in the order it is applied. See [Security](docs/Security.md) for exactly
what is redacted and what is not. More in [`examples/`](examples/); each example runs as part of the tests.

## Commands

| Area | Commands |
|---|---|
| Redaction | `Protect-CCFSensitiveData`, `Protect-CCFLogFile`, `Register-CCFSecret`, `Unregister-CCFSecret`, `Register-CCFRedactionPattern`, `Unregister-CCFRedactionPattern`, `Get-CCFRedactionPattern`, `Test-CCFEntropyContent`, `Set-CCFRedactionOption` |
| Logging | `Initialize-CCFLogger`, `Write-CCFLog`, `Write-CCFLogInfo`, `Write-CCFLogSuccess`, `Write-CCFLogWarn`, `Write-CCFLogError`, `Write-CCFLogCritical`, `Write-CCFLogDebug`, `Write-CCFLogHeader`, `Set-CCFLogLevel`, `Register-CCFLogProvider`, `Register-CCFSIEMProvider`, `Remove-CCFOldLog`, `Get-CCFLogWriter`, `Wait-CCFLogWriter`, `Stop-CCFLogWriter` |
| Security and audit records | `Write-CCFSecurityRecord`, `Write-CCFAuditRecord`, `Write-CCFErrorRecord`, `Test-CCFLogChain`, `Get-CCFLogChainHead`, `Register-CCFChainAnchor`, `Save-CCFChainAnchor`, `Get-CCFChainAnchor`, `New-CCFChainKey`, `New-CCFSigningKey`, `Export-CCFEvidence` |
| Anchors and folders | `Write-CCFAnchor`, `Get-CCFAnchor`, `Set-CCFAnchorStore`, `Get-CCFFolderHash`, `Add-CCFFolderHash`, `Test-CCFFolderChain` |
| Reading other programs' output | `Read-CCFLogTail` (new lines of logs another program writes), `Read-CCFWinEvent` (Windows events, empty when none match), `ConvertTo-CCFSafeText` (text from outside, as one safe line), `Update-CCFInventory` (what appeared, disappeared or changed) |
| Environment | `Get-CCFPath`, `Initialize-CCFEnvironment`, `Test-CCFHealth` |

Which logging command to use: `Write-CCFLog -Level <level>` is the general one. `Write-CCFLogInfo`, `Write-CCFLogSuccess`,
`Write-CCFLogWarn`, `Write-CCFLogError`, `Write-CCFLogCritical` and `Write-CCFLogDebug` do the same for one fixed level;
they are kept, so existing scripts keep working, and new code can use either.

Anchors: a process that writes chained logs can anchor them with one line, `Initialize-CCFLogger -AnchorEventLogSource`,
and `Save-CCFChainAnchor -EventLogSource` or `Add-CCFFolderHash -AnchorEventLogSource` anchor a call without any
registration. `Register-CCFChainAnchor` is still there for your own callback. Checks report a stable `ReasonCode`
with the details in `ReasonData` ([verification codes](docs/Verification-Codes.md)).

See the [API reference](docs/API-Reference.md) for every command.

### Removed in 2.0.0

The configuration (`Get-CCFConfig`...), plugin (`Invoke-CCFPlugin`...) and parallel execution (`Invoke-CCFParallel`)
commands, `Submit-CCFHeartbeat` and the old aliases (`Log-Info`, `Init-CCFLogger`, `Redact-CCFSensitiveData`...) are
gone: ArgosCCF is now only logging and redaction. Alternatives: the
[Configuration](https://www.powershellgallery.com/packages/Configuration) or
[PSFramework](https://www.powershellgallery.com/packages/PSFramework) modules for configuration, ordinary modules for
plugins, and `ForEach-Object -Parallel` or [ThreadJob](https://www.powershellgallery.com/packages/ThreadJob) for
parallel work. Use the full names of the commands; see the [changelog](CHANGELOG.md) for the list.

## Comparison with other modules

Checked on 2026-12-05 by reading each module's README on the PowerShell Gallery and on GitHub. We have not reviewed
their full documentation, so a feature that is not in those READMEs may still exist.

| Module | What the README describes | What ArgosCCF adds |
|---|---|---|
| [PSFramework](https://www.powershellgallery.com/packages/PSFramework) | A general framework for scripts: configuration, logging, utilities | Redaction before output, signed and chained logs, anchors. Use both: `Protect-CCFSensitiveData` works in front of PSFramework's logger |
| [PoShLog](https://www.powershellgallery.com/packages/PoShLog) | Structured events to consoles, files and log servers, through sinks | Redaction of secrets and chained or signed logs. The README does not mention either |
| [PSLogs](https://www.powershellgallery.com/packages/PSLogs) | A logging module, with a short logging section in its README | Redaction of secrets, chained or signed logs and anchors. The README does not mention them |

## Platforms and tests

- **Windows**: the whole test suite, the analyzer, the package, and an `Install-Module` check from a local repository.
- **Linux and macOS**: the tests tagged `CrossPlatform` (they do not need Windows, the event log, or the registry), the
  analyzer, the package, and a check that the package imports and writes one log line.

## Development

```powershell
.\build.ps1 -InstallDependencies   # first time: Pester 5 and PSScriptAnalyzer
.\build.ps1                        # analysis, tests, and the package in output\ArgosCCF
```

`build.ps1` takes `-SkipAnalysis`, `-SkipTests`, `-SkipBuild`, `-TestTag` and `-ExcludeTag`. Tests are tagged
`CrossPlatform`, `Windows` or `Slow` (Slow: more than 2 seconds). No single test may take more than 10 seconds; the suite should take less than
60 seconds locally, and the ten slowest tests are printed after every run. The tests write logs to a temporary data
folder (`$env:CCF_DATA_PATH`), never to yours.

See [CONTRIBUTING](.github/CONTRIBUTING.md), [SECURITY](SECURITY.md) and the [CHANGELOG](CHANGELOG.md).

## Documentation

- [Security](docs/Security.md): what is redacted, what is not, the signed logs and their limits, and a checklist
- [Verification codes](docs/Verification-Codes.md): the stable `ReasonCode` of every failed check
- [Getting started](docs/Getting-Started.md)
- [Module structure](docs/Module-Structure.md)
- [API reference](docs/API-Reference.md)

## License

[MIT](LICENSE)
