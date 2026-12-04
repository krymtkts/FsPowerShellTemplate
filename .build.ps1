<#
.Synopsis
    Invoke-Build tasks
#>

# Build script parameters
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables are used in script blocks and argument completers')]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Init', 'Clean', 'Lint', 'Build', 'UnitTest', 'Stage', 'Import', 'E2ETest', 'GenerateHelp', 'TestAll', 'Release')]
    [string[]] $Tasks = @('Build'),

    [ValidateSet('Debug', 'Release')]
    [string] $Configuration = 'Debug',
    [switch] $UpdateMarkdown,
    [switch] $PushToGallery
)

# If invoked directly (not dot-sourced by Invoke-Build), hand off execution to Invoke-Build.
if ($MyInvocation.InvocationName -ne '.') {
    if (-not (Get-Command -Name Invoke-Build -ErrorAction SilentlyContinue)) {
        throw 'Invoke-Build is required. Install it with Install-PSResource InvokeBuild -Scope CurrentUser and retry.'
    }

    $Tasks = $PSBoundParameters['Tasks'] ?? $Tasks
    $forward = $PSBoundParameters.GetEnumerator() | ForEach-Object -Begin { $acc = @{} } -Process {
        Write-Host "Processing parameter: ${_}" -ForegroundColor Yellow
        if ($_.Key -ne 'Tasks') {
            $acc[$_.Key] = $_.Value
        }
    } -End { $acc }
    Invoke-Build -File $PSCommandPath -Task $Tasks @forward
    exit $LASTEXITCODE
}

# Task-scoped switch validation.
if ($UpdateMarkdown -and ($Tasks -notcontains 'GenerateHelp')) {
    throw "-UpdateMarkdown is only valid when -Tasks includes 'GenerateHelp'. Current Tasks: $($Tasks -join ', ')"
}
if ($PushToGallery -and ($Tasks -notcontains 'Release')) {
    throw "-PushToGallery is only valid when -Tasks includes 'Release'. Current Tasks: $($Tasks -join ', ')"
}
# Template requirement: PowerShell (pwsh) only. Windows PowerShell 5.1 is unsupported.
if ($PSVersionTable.PSVersion -lt [Version]'7.4') {
    throw "This build requires PowerShell 7.4+. Current: $($PSVersionTable.PSVersion). Use 'pwsh' and retry."
}
# Required dependencies validation (fail fast).
$requiredCommands = [ordered]@{
    'Publish-PSResource' = 'Install-Module Microsoft.PowerShell.PSResourceGet'
    'Invoke-Pester' = 'Install-PSResource Pester'
    'Invoke-ScriptAnalyzer' = 'Install-PSResource PSScriptAnalyzer'
    'Measure-PlatyPSMarkdown' = 'Install-PSResource Microsoft.PowerShell.PlatyPS'
}
foreach ($command in $requiredCommands.Keys) {
    if (-not (Get-Command -Name $command -ErrorAction SilentlyContinue)) {
        throw @"
${command} is required.

Install then retry(sample command is CurrentUser scope to avoid requiring admin privileges):
  $($requiredCommands[$command])
"@
    }
}
# --- Setup ---

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ModuleName = Get-ChildItem "${PSScriptRoot}/src/*/*.psd1" | Select-Object -First 1 | Select-Object -ExpandProperty BaseName
$ModuleSrcPath = Resolve-Path "${PSScriptRoot}/src/${ModuleName}"
$ModuleSrcProject = Resolve-Path "$ModuleSrcPath/$ModuleName.fsproj"
$ModuleVersion = ($ModuleSrcProject | Select-Xml '//Version/text()').Node.Value
$ModulePublishPath = "${PSScriptRoot}/publish/${ModuleName}/"
$PublishModuleManifest = Join-Path $ModulePublishPath "${ModuleName}.psd1"

Write-Host "Module: ${ModuleName} ver${ModuleVersion} root=${ModuleSrcProject} publish=${ModulePublishPath}" -ForegroundColor Magenta
Write-Host "Parameters: $($PSBoundParameters | ConvertTo-Json -Compress)" -ForegroundColor Green

function Get-ValidMarkdownCommentHelp {
    $help = Measure-PlatyPSMarkdown "./docs/${ModuleName}/*.md" | Where-Object Filetype -Match CommandHelp
    $validations = $help.FilePath | Test-MarkdownCommandHelp -DetailView
    if (-not $validations.IsValid) {
        $validations.Messages | Where-Object { $_ -notlike 'PASS:*' } | Write-Error
        throw 'Invalid markdown help files.'
    }
    $help
}

function Get-FullModuleVersion {
    param (
        [Parameter(Mandatory, Position = 0, ValueFromPipeline)]
        [ValidateNotNull()]
        [psobject]
        $Module
    )
    $Prerelease = $module.PrivateData.PSData.ContainsKey('Prerelease') ? "-$($Module.PrivateData.PSData.Prerelease)" : ''
    "$($Module.ModuleVersion ? $Module.ModuleVersion : $Module.Version)${Prerelease}"
}

# --- Tasks (Invoke-Build) ---

# Synopsis: Initializes the build environment by restoring NuGet packages and .NET tools.
Task Init {
    dotnet restore
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet restore failed with exit code $LASTEXITCODE"
    }
    dotnet tool restore
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet tool restore failed with exit code $LASTEXITCODE"
    }
}

Task Clean Init, {
    # Clean build outputs.
    'Debug', 'Release' | ForEach-Object {
        dotnet clean -c $_
        if ($LASTEXITCODE -ne 0) {
            throw "dotnet clean failed for configuration $_ with exit code $LASTEXITCODE"
        }
    }
    'bin', 'obj' | ForEach-Object {
        $path = Join-Path $PSScriptRoot 'src/*' $_
        if (Test-Path $path) {
            Get-ChildItem -Path $path -Recurse | Remove-Item -Force -Recurse
        }
    }
    # Clean debug outputs.
    $debugLog = Join-Path $PSScriptRoot 'debug.log'
    if (Test-Path $debugLog) {
        Remove-Item -Path $debugLog -Force
    }
    # Clean publish outputs.
    if (Test-Path $ModulePublishPath) {
        Remove-Item -Path "${ModulePublishPath}/*" -Force -Recurse
    }
}

Task Build Clean, {
    dotnet build -c $Configuration

    if ($LASTEXITCODE -ne 0) {
        throw "dotnet build failed with exit code $LASTEXITCODE"
    }
}

Task Lint Build, {
    # F# formatting and analyzers.
    dnx fantomas check "${PSScriptRoot}/src"
    if ($LASTEXITCODE -ne 0) {
        throw "fantomas check failed with exit code $LASTEXITCODE"
    }
    $analyzerPath = dotnet build $ModuleSrcPath --getProperty:PkgIonide_Analyzers
    Get-ChildItem "${PSScriptRoot}/src/*/*.fsproj" | ForEach-Object {
        dotnet fsharp-analyzers --project $_ --analyzers-path $analyzerPath --report "analysis/$($_.BaseName)-report.sarif" --code-root src --exclude-files '**/obj/**/*' '**/bin/**/*'
        if (-not $?) {
            throw "dotnet fsharp-analyzers for $($_.BaseName) failed."
        }
    }
    # PowerShell script analysis.
    './.build.ps1' | ForEach-Object {
        $warn = Invoke-ScriptAnalyzer -Path $_ -Settings .\PSScriptAnalyzerSettings.psd1
        if ($warn) {
            $warn
            throw "Invoke-ScriptAnalyzer for ${_} failed."
        }
    }
    # Validate markdown help files.
    Get-ValidMarkdownCommentHelp | Out-Null
}

Task UnitTest Lint, {
    dotnet test --verbosity normal --hangdump --hangdump-timeout 5s --hangdump-type full --report-gh
    if (-not $?) {
        throw 'dotnet test failed.'
    }
}

Task Stage Build, {
    dotnet publish $ModuleSrcProject -c $Configuration -o $ModulePublishPath
    if ($LASTEXITCODE -ne 0) {
        throw "dotnet publish failed with exit code $LASTEXITCODE"
    }
    if (-not (Test-Path $PublishModuleManifest)) {
        throw "Publish manifest not found at: $PublishModuleManifest"
    }
    Test-ModuleManifest -Path $PublishModuleManifest -ErrorAction Stop
}

Task Import Stage, {
    Import-Module -Name $PublishModuleManifest -Force
    Get-Module -Name $ModuleName
}

Task E2ETest Import, {
    $result = Invoke-Pester -PassThru
    if ($result.Failed) {
        throw 'Invoke-Pester failed.'
    }
}

Task GenerateHelp Import, {
    $platyHelp = Get-ValidMarkdownCommentHelp
    try {
        # Microsoft.PowerShell.PlatyPS 1.0.1  cmdlets do not work with StrictMode enabled; disable it for the duration of this block.
        # issue: https://github.com/PowerShell/platyPS/issues/800
        Set-StrictMode -Off
        # Regenerating markdown command help sometimes causes unintended modifications.
        if ($UpdateMarkdown) {
            $platyHelp.FilePath | Update-MarkdownCommandHelp -NoBackup
        }
        $platyHelp.FilePath | Import-MarkdownCommandHelp | Export-MamlCommandHelp -OutputFolder ./src/ -Force | Out-Null
    }
    finally {
        # This script runs with StrictMode Latest by default; restore that behavior.
        Set-StrictMode -Version Latest
    }
}

Task TestAll UnitTest, E2ETest

Task Release TestAll, {
    Write-Host "Release ${ModuleName}! version=${ModuleVersion} dryrun=$(-not $PushToGallery)" -ForegroundColor Magenta

    $module = Import-PowerShellDataFile $PublishModuleManifest
    $ManifestModuleVersion = $module | Get-FullModuleVersion
    if ($ManifestModuleVersion -ne $ModuleVersion) {
        throw "Version inconsistency between Module manifest (.psd1) and project (.fsproj). .psd1: ${ManifestModuleVersion}, .fsproj: ${ModuleVersion}"
    }

    $Params = @{
        Path = $ModulePublishPath
        Repository = 'PSGallery'
        ApiKey = (Get-Credential API-key -Message 'Enter your API key as the password').GetNetworkCredential().Password
        WhatIf = -not $PushToGallery
        Verbose = $true
    }
    Publish-PSResource @Params
}

Task . Build
