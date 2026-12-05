BeforeDiscovery {
    # Used by -Skip, so it is set while the tests are discovered.
    $script:elevated = $IsWindows -and ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

BeforeAll {
    $script:manifest = Join-Path $PSScriptRoot '../../ArgosCCF.psd1'
    Import-Module $script:manifest -Force
    Mock -ModuleName ArgosCCF Write-Host { }

    function New-TestSigningKey {
        [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve]::CreateFromValue('1.2.840.10045.3.1.7'))
    }

    function Write-TestPublicKey([string]$Path, $Key) {
        $base64 = [Convert]::ToBase64String($Key.ExportSubjectPublicKeyInfo())
        Set-Content -LiteralPath $Path -Value ("-----BEGIN PUBLIC KEY-----`n" + $base64 + "`n-----END PUBLIC KEY-----`n")
        return $Path
    }

    # A signed audit log: the logger is set up without a key file (a test key stands in for it), then signed.
    function New-SignedLog([string]$Name, $Key, [int]$Count = 3) {
        $folder = Join-Path $TestDrive $Name
        Initialize-CCFLogger -Path $folder -Chain Audit
        InModuleScope ArgosCCF -Parameters @{ Signer = $Key } { param($Signer) $script:CCFChain.Signer = $Signer }
        for ($i = 1; $i -le $Count; $i++) { Write-CCFAuditRecord -Action "Change$i" -User 'tester' -Resource "item$i" }
        InModuleScope ArgosCCF { $script:CCFChain.Signer = $null }
        return Join-Path $folder 'CCF_Audit.log'
    }

    # The chain hash of a line that continues Previous, computed as the module does.
    function Get-TestChainHash([string]$Previous, [string]$Text) {
        InModuleScope ArgosCCF -Parameters @{ P = $Previous; T = $Text } { param($P, $T) Get-CCFChainHash -Previous $P -Line $T }
    }

    function Split-TestLine([string]$Line) {
        InModuleScope ArgosCCF -Parameters @{ L = $Line } { param($L) Split-CCFChainLine -Line $L }
    }
}

AfterAll {
    InModuleScope ArgosCCF {
        $script:CCFChain.Signer = $null
        $script:CCFChain.Categories = @()
        $script:CCFChain.Id = ''
        $script:CCFPaths.LogsPathOverride = $null
        $script:CCFLog.CurrentLogFile = $null
        $script:CCFLog.JsonOutput = $false
    }
}

Describe 'Signed chained logs' {
    BeforeAll {
        $script:key = New-TestSigningKey
        $script:publicKey = Write-TestPublicKey (Join-Path $TestDrive 'signing.pub') $script:key
    }

    It 'signs every chained line, and the public key alone checks the log' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'signed' $script:key
        $lines = @(Get-Content -LiteralPath $log)
        $lines.Count | Should -Be 3
        $lines | ForEach-Object { $_ | Should -Match ' #chain=[0-9a-f]{64} #sig=[0-9a-f]{128}$' }

        $r = Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey
        $r.Valid | Should -BeTrue
        $r.KeyedEntries | Should -Be 3
        $r.ReasonCode | Should -BeNullOrEmpty
    }

    It 'checks the log without any signing key in the session' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'nokey' $script:key
        InModuleScope ArgosCCF { $script:CCFChain.Signer | Should -BeNullOrEmpty }
        (Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey).Valid | Should -BeTrue
    }

    It 'reports PublicKeyRequired when a signed log is checked without a public key' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'nopublic' $script:key
        $r = Test-CCFLogChain -Path $log
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'PublicKeyRequired'
        $r.ReasonData.Line | Should -Be 1
    }

    It 'reports SignatureInvalid for a line whose hashes were recomputed without the signing key' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'forged' $script:key
        $lines = @(Get-Content -LiteralPath $log)
        $first = Split-TestLine $lines[0]
        # Someone who can write the file rewrites line 2 and recomputes the hashes of lines 2 and 3: the chain fits, the signatures do not.
        $second = Split-TestLine $lines[1]
        $text2 = $second.Text.Replace('Change2', 'Change9')
        $hash2 = Get-TestChainHash -Previous $first.Hash -Text $text2
        $lines[1] = "$text2 #chain=$hash2 #sig=$($second.Signature)"
        $third = Split-TestLine $lines[2]
        $hash3 = Get-TestChainHash -Previous $hash2 -Text $third.Text
        $lines[2] = "$($third.Text) #chain=$hash3 #sig=$($third.Signature)"
        Set-Content -LiteralPath $log -Value $lines

        $r = Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'SignatureInvalid'
        $r.ReasonData.Line | Should -Be 2
    }

    It 'reports HashMismatch for a changed line that was not re-chained' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'changed' $script:key
        $lines = @(Get-Content -LiteralPath $log)
        $lines[1] = $lines[1].Replace('Change2', 'Change9')
        Set-Content -LiteralPath $log -Value $lines

        $r = Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey
        $r.ReasonCode | Should -Be 'HashMismatch'
        $r.ReasonData.Line | Should -Be 2
    }

    It 'reports SignatureInvalid for a changed first line, without -IncludeRotated, because the signature covers the text' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'firstline' $script:key
        $lines = @(Get-Content -LiteralPath $log)
        # The hash and the signature of line 1 are kept; only its text changes. The chain cannot check line 1 alone.
        $lines[0] = $lines[0].Replace('Change1', 'Change9')
        Set-Content -LiteralPath $log -Value $lines

        $r = Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'SignatureInvalid'
        $r.ReasonData.Line | Should -Be 1
    }

    It 'reports SignatureInvalid when another key made the signatures' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'otherkey' $script:key
        $other = New-TestSigningKey
        $otherPublic = Write-TestPublicKey (Join-Path $TestDrive 'other.pub') $other

        $r = Test-CCFLogChain -Path $log -PublicKeyPath $otherPublic
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'SignatureInvalid'
        $r.ReasonData.Line | Should -Be 1
    }

    It 'reports UnsignedLineAfterSigned for a chained line added without the signing key' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'unsigned' $script:key
        $last = (Split-TestLine (@(Get-Content -LiteralPath $log))[-1]).Hash
        $text = '[2026-01-01T10:00:00.000Z] [INFO] [Audit] added by hand'
        $hash = Get-TestChainHash -Previous $last -Text $text
        Add-Content -LiteralPath $log -Value "$text #chain=$hash"

        $r = Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey
        $r.ReasonCode | Should -Be 'UnsignedLineAfterSigned'
        $r.ReasonData.Line | Should -Be 4
    }

    It 'reports LastLinesNotSigned when a log that was not signed is checked with a public key' -Tag 'CrossPlatform' {
        $folder = Join-Path $TestDrive 'plain'
        Initialize-CCFLogger -Path $folder -Chain Audit
        Write-CCFAuditRecord -Action 'Create' -User 'tester' -Resource 'item'
        $r = Test-CCFLogChain -Path (Join-Path $folder 'CCF_Audit.log') -PublicKeyPath $script:publicKey
        $r.Valid | Should -BeFalse
        $r.ReasonCode | Should -Be 'LastLinesNotSigned'
    }

    It 'checks the public key against a fingerprint, and rejects a different one' -Tag 'CrossPlatform' {
        $log = New-SignedLog 'pinned' $script:key
        $fingerprint = InModuleScope ArgosCCF -Parameters @{ K = $script:key } { param($K) Get-CCFPublicKeyFingerprint -Key $K }

        (Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey -PublicKeyFingerprint $fingerprint).Valid | Should -BeTrue
        { Test-CCFLogChain -Path $log -PublicKeyPath $script:publicKey -PublicKeyFingerprint ('0' * 64) } | Should -Throw -ExpectedMessage '*fingerprint*'
    }

    It 'never accepts a malformed signature' -Tag 'CrossPlatform' {
        InModuleScope ArgosCCF -Parameters @{ K = $script:key } {
            param($K)
            Test-CCFLineSignature -Hash ('ab' * 32) -Text 'x' -Signature 'abcd' -PublicKeys @($K) | Should -BeFalse
            Test-CCFLineSignature -Hash ('ab' * 32) -Text 'x' -Signature ('00' * 64) -PublicKeys @($K) | Should -BeFalse
        }
    }

    It 'does not let a chain key and a signing key be used together' -Tag 'CrossPlatform' {
        { Initialize-CCFLogger -Path (Join-Path $TestDrive 'both') -Chain Audit -ChainKeyPath 'x.key' -SigningKeyPath 'x.key' } | Should -Throw -ExpectedMessage '*not both*'
    }
}

Describe 'New-CCFSigningKey' {
    It 'refuses to run without elevation' -Tag 'Disk' -Skip:(-not $IsWindows -or $script:elevated) {
        { New-CCFSigningKey -Path (Join-Path $TestDrive 'p.key') -PublicKeyPath (Join-Path $TestDrive 'p.pub') } | Should -Throw -ExpectedMessage '*elevated*'
    }

    It 'creates a key pair that signs with the logger and checks with the public key' -Tag 'Disk' -Skip:(-not $script:elevated) {
        $private = Join-Path $TestDrive 'signing.key'
        $public = Join-Path $TestDrive 'signing.pub'
        $made = New-CCFSigningKey -Path $private -PublicKeyPath $public

        $made.Fingerprint | Should -Match '^[0-9a-f]{64}$'
        (Get-Content -LiteralPath $public -Raw) | Should -Match '^-----BEGIN PUBLIC KEY-----'

        $folder = Join-Path $TestDrive 'real'
        Initialize-CCFLogger -Path $folder -Chain Audit -SigningKeyPath $private
        Write-CCFAuditRecord -Action 'Create' -User 'tester' -Resource 'item'
        Write-CCFAuditRecord -Action 'Update' -User 'tester' -Resource 'item'
        $log = Join-Path $folder 'CCF_Audit.log'

        $r = Test-CCFLogChain -Path $log -PublicKeyPath $public -PublicKeyFingerprint $made.Fingerprint
        $r.Valid | Should -BeTrue
        $r.KeyedEntries | Should -Be 2
        InModuleScope ArgosCCF { $script:CCFChain.Signer = $null }
    }

    It 'protects the private key with permissions: no ordinary users, and an Administrators owner' -Tag 'Disk' -Skip:(-not $script:elevated) {
        $private = Join-Path $TestDrive 'acl.key'
        $null = New-CCFSigningKey -Path $private -PublicKeyPath (Join-Path $TestDrive 'acl.pub')
        $acl = Get-Acl -LiteralPath $private
        $acl.Owner | Should -Be 'BUILTIN\Administrators'
        $identities = @($acl.Access | ForEach-Object { $_.IdentityReference.Value })
        $identities | Should -Not -Contain 'BUILTIN\Users'
        $identities | Should -Not -Contain 'Everyone'
    }
}
