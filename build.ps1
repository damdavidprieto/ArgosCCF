<#
.SYNOPSIS
    Builds ArgosCCF into output/ArgosCCF, ready to install or publish.

.DESCRIPTION
    Runs PSScriptAnalyzer with PSScriptAnalyzerSettings.psd1 and the Pester tests, then copies
    only the files the module needs at runtime into output/ArgosCCF and validates the
    result. Publish that folder, never the repository root, so tests, docs and .git never reach
    the PowerShell Gallery.

.PARAMETER InstallDependencies
    Install the Pester and PSScriptAnalyzer versions below for the current user first, when they are missing.

.PARAMETER SkipAnalysis
    Do not run PSScriptAnalyzer.

.PARAMETER SkipTests
    Do not run the Pester tests.

.PARAMETER SkipBuild
    Stop after the analysis and the tests: do not copy the package into output/.

.PARAMETER TestTag
    Run only the tests with one of these Pester tags, for example CrossPlatform. Without it, every test runs.

.PARAMETER PesterVersion
    The Pester version the tests use. It is installed for the current user when it is missing.

.PARAMETER PSScriptAnalyzerVersion
    The PSScriptAnalyzer version the analysis uses. It is installed for the current user when it is missing.

.EXAMPLE
    ./build.ps1 -InstallDependencies

.EXAMPLE
    ./build.ps1 -SkipTests
#>
[CmdletBinding()]
param(
    [switch]$InstallDependencies,
    [switch]$SkipAnalysis,
    [switch]$SkipTests,
    [switch]$SkipBuild,
    [string[]]$TestTag,
    [string]$PesterVersion = '5.9.1',
    [string]$PSScriptAnalyzerVersion = '1.25.0',
    [string]$TestResultPath
)

$ErrorActionPreference = 'Stop'
$moduleName = 'ArgosCCF'
$testsPath = Join-Path $PSScriptRoot 'Tests'
$outputDir = Join-Path $PSScriptRoot "output/$moduleName"

# Files and folders the module needs at runtime.
$runtimeItems = @(
    "$moduleName.psd1"
    "$moduleName.psm1"
    'LICENSE'
    'README.md'
    'Core'
)

# Each exact version is installed only when it is missing, so a cached module folder costs nothing.
if ($InstallDependencies) {
    foreach ($module in @(@{ Name = 'Pester'; Version = $PesterVersion }, @{ Name = 'PSScriptAnalyzer'; Version = $PSScriptAnalyzerVersion })) {
        if (-not (Get-Module -ListAvailable -Name $module.Name | Where-Object { $_.Version -eq $module.Version })) {
            Install-Module $module.Name -RequiredVersion $module.Version -Force -SkipPublisherCheck -Scope CurrentUser
        }
    }
}

if (-not $SkipAnalysis) {
    Write-Host 'Running PSScriptAnalyzer...' -ForegroundColor Cyan
    Import-Module PSScriptAnalyzer -RequiredVersion $PSScriptAnalyzerVersion
    $settings = Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1'
    $sources = $runtimeItems | ForEach-Object { Join-Path $PSScriptRoot $_ } |
        Get-ChildItem -Recurse -Include '*.ps1', '*.psm1', '*.psd1' -File
    # PSScriptAnalyzer 1.2x sometimes throws a NullReferenceException while it loads its rules
    # (the message depends on the Windows language). The same call succeeds when repeated, so
    # each file gets up to three attempts; a third failure is reported.
    $issues = foreach ($source in $sources) {
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try { Invoke-ScriptAnalyzer -Path $source.FullName -Settings $settings -ErrorAction Stop; break }
            catch { if ($attempt -eq 3) { throw }; Write-Verbose "Retrying $($source.Name): $($_.Exception.Message)"; Start-Sleep -Seconds 1 }
        }
    }
    if ($issues) {
        $issues | Format-Table RuleName, Severity, ScriptName, Line, Message -AutoSize -Wrap | Out-Host
        throw "PSScriptAnalyzer found $(@($issues).Count) issue(s)."
    }
}

if (-not $SkipTests) {
    Write-Host 'Running Pester tests...' -ForegroundColor Cyan
    Import-Module Pester -RequiredVersion $PesterVersion
    $config = New-PesterConfiguration
    $config.Run.Path = $testsPath
    $config.Run.PassThru = $true
    $config.Output.Verbosity = 'Normal'
    if ($TestResultPath) {
        # The results in NUnit XML, for the CI to keep as an artifact.
        New-Item -ItemType Directory -Path (Split-Path -Parent $TestResultPath) -Force | Out-Null
        $config.TestResult.Enabled = $true
        $config.TestResult.OutputPath = $TestResultPath
        $config.TestResult.OutputFormat = 'NUnitXml'
    }
    if ($TestTag) {
        $config.Filter.Tag = $TestTag
        Write-Host "Only the tests tagged $($TestTag -join ', ') run." -ForegroundColor Cyan
    }
    # The tests write logs and user settings to a temporary data folder, never to your own.
    $previousDataPath = $env:CCF_DATA_PATH
    $env:CCF_DATA_PATH = Join-Path ([System.IO.Path]::GetTempPath()) ('ArgosCCF-tests-' + [guid]::NewGuid().ToString('N'))
    try { $result = Invoke-Pester -Configuration $config }
    finally {
        Remove-Item -LiteralPath $env:CCF_DATA_PATH -Recurse -Force -ErrorAction SilentlyContinue
        $env:CCF_DATA_PATH = $previousDataPath
    }
    if ($result.FailedCount -gt 0) {
        throw "$($result.FailedCount) test(s) failed."
    }
}

if ($SkipBuild) {
    Write-Host 'Not building the package (-SkipBuild).' -ForegroundColor Cyan
    return
}

Write-Host "Building $outputDir..." -ForegroundColor Cyan
if (Test-Path $outputDir) { Remove-Item $outputDir -Recurse -Force }
New-Item -ItemType Directory -Path $outputDir -Force | Out-Null

foreach ($item in $runtimeItems) {
    $source = Join-Path $PSScriptRoot $item
    $destination = Join-Path $outputDir $item
    New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
    Copy-Item -Path $source -Destination $destination -Recurse -Force
}

$manifest = Test-ModuleManifest -Path (Join-Path $outputDir "$moduleName.psd1")
$forbidden = '.git', '.github', 'tests', 'docs', 'examples', 'logs', 'output', 'user'
$unexpected = @(Get-ChildItem $outputDir -Force | Where-Object { $_.Name -in $forbidden }) +
    @(Get-ChildItem $outputDir -Recurse -Force -File | Where-Object { $_.Extension -in '.log', '.nupkg' })
if ($unexpected) {
    throw "Build output contains files that must not be published: $($unexpected.FullName -join ', ')"
}

Write-Host "Built $moduleName $($manifest.Version) in $outputDir" -ForegroundColor Green
