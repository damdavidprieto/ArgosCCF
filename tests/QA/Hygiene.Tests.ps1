Describe 'Repository hygiene' {
    It 'no tracked file names an application that consumes the module' -Tag 'CrossPlatform' {
        # The names come from the environment, never from this repository: the file names no application.
        $forbidden = @($env:FORBIDDEN_APP_NAMES -split '[,;\r\n]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($forbidden.Count -eq 0) {
            # In CI the variable must exist, so the check can never be skipped there by mistake.
            if ($env:GITHUB_ACTIONS -eq 'true') {
                throw 'FORBIDDEN_APP_NAMES is not set. Create the repository variable of that name (Settings > Variables).'
            }
            Write-Warning 'FORBIDDEN_APP_NAMES is not set: the repository hygiene check is skipped on this machine.'
            Set-ItResult -Skipped -Because 'FORBIDDEN_APP_NAMES is not set'
            return
        }

        $root = Resolve-Path (Join-Path $PSScriptRoot '../..')
        $self = [IO.Path]::GetFullPath($PSCommandPath)
        $listed = & git -C $root ls-files -z
        if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed: the check needs a git checkout.' }

        $found = foreach ($relative in ($listed -split [char]0 | Where-Object { $_ })) {
            $path = Join-Path $root $relative
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            if ([IO.Path]::GetFullPath($path) -eq $self) { continue }
            $text = [IO.File]::ReadAllText($path)
            foreach ($name in $forbidden) {
                if ($text.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    # Only the file is reported, never the name, so the log does not repeat it.
                    $relative
                    break
                }
            }
        }

        @($found) | Should -BeNullOrEmpty
    }
}
