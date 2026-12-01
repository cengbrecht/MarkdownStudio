#requires -Version 7.2
<#
.SYNOPSIS
    Build a local self-contained Markdown Studio x64 ZIP from a Git commit.

.DESCRIPTION
    Uses an exported source tree, an existing NuGet lock and trusted configuration,
    and the generated web assets listed in a path/SHA-256 CSV. Writes the ZIP,
    payload manifest, and ZIP checksum under release/standalone by default.
    The payload manifest lists all published files except the manifest itself.
    Worktree edits and generated build files are outside the source snapshot.

.PARAMETER WebAssetRoot
    Repository root containing the prepared MarkdownStudio/Web directories.
    The CSV paths are relative to this root.

.PARAMETER Offline
    Restore from the prepared local package cache only. This mode skips live
    NuGet vulnerability auditing. Review the locked dependencies separately.

.PARAMETER PreflightOnly
    Check the source commit, SDK, input paths, and generated web asset hashes without
    restoring, building, or writing a staging directory. Only a locked restore verifies
    that the package cache contains the dependencies needed for an offline build.

.EXAMPLE
    ./build-standalone.ps1 -Version 1.3.0 -NuGetLockFile ./inputs/packages.x64.lock.json -NuGetConfig ./inputs/NuGet.Config -PackageCache ./inputs/nuget-packages -WebAssetManifest ./inputs/web-files.sha256.csv -Offline
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?$')]
    [string]$Version,

    [Parameter(Mandatory)] [string]$NuGetLockFile,
    [Parameter(Mandatory)] [string]$NuGetConfig,
    [Parameter(Mandatory)] [string]$PackageCache,
    [Parameter(Mandatory)] [string]$WebAssetManifest,
    [string]$WebAssetRoot = $PSScriptRoot,
    [string]$SourceRevision = 'HEAD',
    [string]$SdkVersion = '10.0.404',
    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'release/standalone'),
    [switch]$Offline,
    [switch]$PreflightOnly
)

$ErrorActionPreference = 'Stop'
if (!$IsWindows) { throw 'This build requires Windows.' }

function Resolve-BuildInput([string]$Path, [string]$Kind) {
    if (!(Test-Path -LiteralPath $Path -PathType $Kind)) { throw "Missing build input: $Path" }
    return (Resolve-Path -LiteralPath $Path).ProviderPath
}

function Remove-BuildStage([string]$Stage, [string]$Root) {
    if (!$Stage -or !(Test-Path -LiteralPath $Stage)) { return }
    $item = Get-Item -LiteralPath $Stage -Force
    if ($item.Parent.FullName -ne $Root -or $item.Name -notmatch '^\.markdownstudio-stage-[0-9a-f]{32}$' -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing to remove an unexpected staging path: $Stage"
    }
    Remove-Item -LiteralPath $item.FullName -Recurse -Force
}

$Version = $Version -replace '^v', ''
$lock = Resolve-BuildInput $NuGetLockFile Leaf
$config = Resolve-BuildInput $NuGetConfig Leaf
$packages = Resolve-BuildInput $PackageCache Container
$assetCsv = Resolve-BuildInput $WebAssetManifest Leaf
$assetRoot = Resolve-BuildInput $WebAssetRoot Container
$inputs = [ordered]@{
    NuGetLockSHA256 = $lock
    NuGetConfigSHA256 = $config
    WebAssetManifestSHA256 = $assetCsv
}
$inputHashes = @{}
foreach ($name in $inputs.Keys) {
    $inputHashes[$name] = (Get-FileHash -LiteralPath $inputs[$name] -Algorithm SHA256).Hash
}
$lockDocument = Get-Content -LiteralPath $lock -Raw | ConvertFrom-Json
if (!$lockDocument.version -or !$lockDocument.dependencies) { throw 'The NuGet lock file has no dependency graph.' }
$projectName = 'MarkdownStudio/MarkdownStudio.csproj'
$revision = git -C $PSScriptRoot rev-parse --verify --end-of-options "$SourceRevision^{commit}"
if ($LASTEXITCODE -ne 0 -or $revision -notmatch '^[0-9a-f]{40,64}$') { throw 'Cannot resolve the source commit.' }
$projectText = git -C $PSScriptRoot show "${revision}:$projectName" | Out-String
if ($LASTEXITCODE -ne 0 -or $projectText -notmatch '\$\(MarkdownStudioStandalone\)') {
    throw "Source commit $revision lacks the standalone publish configuration."
}

[xml]$trustedConfig = Get-Content -LiteralPath $config -Raw
if ($null -eq $trustedConfig.SelectSingleNode(
    "/configuration/config/add[@key='signatureValidationMode' and @value='require']")) {
    throw 'The supplied NuGet configuration must require package signature validation.'
}

$assetPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$assets = foreach ($item in Import-Csv -LiteralPath $assetCsv) {
    $relative = ([string]$item.path).Replace('\', '/')
    if ($relative -notmatch '^MarkdownStudio/Web/(editor/monaco|preview/lib)/[A-Za-z0-9_@./-]+$' -or
        ($relative.Split('/') | Where-Object { $_ -in '', '.', '..' }) -or
        $item.sha256 -notmatch '^[0-9a-f]{64}$' -or !$assetPaths.Add($relative)) {
        throw "Invalid or duplicate web asset entry: $relative"
    }
    $path = Resolve-BuildInput (Join-Path $assetRoot $relative) Leaf
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $item.sha256) {
        throw "Web asset hash mismatch: $relative"
    }
    [pscustomobject]@{ RelativePath = $relative; Path = $path; SHA256 = $item.sha256 }
}
foreach ($required in 'editor/monaco/vs/loader.js', 'preview/lib/markdown-it.min.js',
                     'preview/lib/mermaid.min.js', 'preview/lib/katex.min.js') {
    if (!$assetPaths.Contains("MarkdownStudio/Web/$required")) { throw "Web asset missing from manifest: $required" }
}

$stem = "MarkdownStudio-$Version-win-x64-$($revision.Substring(0, 12))"
$tempRoot = [IO.Path]::TrimEndingDirectorySeparator((Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).ProviderPath)
$stageName = ".markdownstudio-stage-$([guid]::NewGuid().ToString('N'))"
$buildStage = Join-Path $tempRoot $stageName
$zipStage = $null
$output = $null
$envSettings = @{
    DOTNET_NOLOGO = '1'
    DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    DOTNET_GENERATE_ASPNET_CERTIFICATE = 'false'
    DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = '0'
    DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE = 'true'
}
$oldEnv = @{}

try {
    foreach ($name in $envSettings.Keys) {
        $oldEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $envSettings[$name], 'Process')
    }

    $installed = dotnet --list-sdks
    if ($LASTEXITCODE -ne 0 -or !($installed -match "^$([regex]::Escape($SdkVersion)) ")) {
        throw ".NET SDK $SdkVersion is required."
    }
    if ($PreflightOnly) {
        Write-Output "Source, SDK and web asset preflight passed for $stem, SDK $SdkVersion, $(@($assets).Count) verified assets. Package-cache coverage is checked by locked restore."
        return
    }

    $output = [IO.Path]::TrimEndingDirectorySeparator(
        (New-Item -ItemType Directory -Path $OutputDirectory -Force).FullName)
    $destination = Join-Path $output $stem
    if (Test-Path -LiteralPath $destination) { throw "Output already exists: $destination" }

    New-Item -ItemType Directory -Path $buildStage | Out-Null
    $source = Join-Path $buildStage 'source'
    $sourceZip = Join-Path $buildStage 'source.zip'
    $payload = Join-Path $buildStage 'payload'
    git -C $PSScriptRoot archive --format=zip "--output=$sourceZip" $revision
    if ($LASTEXITCODE -ne 0) { throw 'Could not export the source commit.' }
    Expand-Archive -LiteralPath $sourceZip -DestinationPath $source
    @{ sdk = @{ version = $SdkVersion; rollForward = 'disable' } } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $buildStage 'global.json') -Encoding utf8
    foreach ($asset in $assets) {
        $copy = Join-Path $source $asset.RelativePath
        if (!(Test-Path -LiteralPath $copy)) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $copy) -Force | Out-Null
            Copy-Item -LiteralPath $asset.Path -Destination $copy
        }
        if ((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ne $asset.SHA256) {
            throw "Exported web asset hash mismatch: $($asset.RelativePath)"
        }
    }

    $productVersion = "$Version+$revision"
    $buildArgs = @('-p:Configuration=Release', '-p:MarkdownStudioStandalone=true', '-p:Platform=x64',
        '-p:RuntimeIdentifier=win-x64', "-p:Version=$Version", "-p:SourceRevisionId=$revision",
        "-p:InformationalVersion=$productVersion", '-p:IncludeSourceRevisionInInformationalVersion=false')
    $restoreArgs = @('--locked-mode', '--lock-file-path', $lock, '--configfile', $config, '--packages', $packages)
    if ($Offline) { $restoreArgs += @('--source', $packages, '--no-http-cache', '-p:NuGetAudit=false') }

    Push-Location -LiteralPath $source
    try {
        $sdk = dotnet --version
        if ($LASTEXITCODE -ne 0 -or $sdk -ne $SdkVersion) { throw "Expected .NET SDK $SdkVersion but selected $sdk." }
        dotnet restore $projectName @buildArgs @restoreArgs --disable-build-servers
        if ($LASTEXITCODE -ne 0) { throw "Locked NuGet restore failed: $LASTEXITCODE" }
        dotnet publish $projectName @buildArgs --no-restore --disable-build-servers --output $payload
        if ($LASTEXITCODE -ne 0) { throw "Standalone publish failed: $LASTEXITCODE" }
    }
    finally { Pop-Location }

    foreach ($file in 'MarkdownStudio.exe', 'MarkdownStudio.dll', 'hostfxr.dll', 'Microsoft.UI.Xaml.dll',
                     'WebView2Loader.dll', 'Samples/Sample.md') {
        if (!(Test-Path -LiteralPath (Join-Path $payload $file) -PathType Leaf)) { throw "Missing payload: $file" }
    }
    foreach ($asset in $assets) {
        $published = Join-Path $payload $asset.RelativePath.Substring('MarkdownStudio/'.Length)
        if ((Get-FileHash -LiteralPath $published -Algorithm SHA256).Hash -ne $asset.SHA256) {
            throw "Published web asset hash mismatch: $($asset.RelativePath)"
        }
    }
    if ([Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $payload 'MarkdownStudio.dll')).ProductVersion -ne $productVersion) {
        throw 'The built application does not report the requested version and source revision.'
    }

    $files = @(Get-ChildItem -LiteralPath $payload -Recurse -File -Force | Sort-Object FullName)
    foreach ($name in $inputs.Keys) {
        if ((Get-FileHash -LiteralPath $inputs[$name] -Algorithm SHA256).Hash -ne $inputHashes[$name]) {
            throw "A build input changed while staging the package: $($inputs[$name])"
        }
    }
    $manifestName = 'payload-manifest.json'
    $manifestPath = Join-Path $payload $manifestName
    [ordered]@{
        SchemaVersion = 1
        Version = $Version
        SourceRevision = $revision
        ProductVersion = $productVersion
        RuntimeIdentifier = 'win-x64'
        Configuration = 'Release'
        DotNetSdkVersion = $sdk
        OfflineRestore = [bool]$Offline
        NuGetLockSHA256 = $inputHashes.NuGetLockSHA256
        NuGetConfigSHA256 = $inputHashes.NuGetConfigSHA256
        WebAssetManifestSHA256 = $inputHashes.WebAssetManifestSHA256
        Files = @($files | ForEach-Object {
            [ordered]@{
                Path = [IO.Path]::GetRelativePath($payload, $_.FullName).Replace('\', '/')
                Bytes = $_.Length
                SHA256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            }
        })
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifestPath -Encoding utf8

    $zipStage = (New-Item -ItemType Directory -Path (Join-Path $output $stageName)).FullName
    $zipName = "$stem.zip"
    $zipPath = Join-Path $zipStage $zipName
    $zip = [IO.Compression.ZipFile]::Open($zipPath, 'Create')
    try {
        $zipTimestamp = [DateTimeOffset]::new(2000, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
        foreach ($file in @($files.FullName) + $manifestPath) {
            $entryPath = [IO.Path]::GetRelativePath($payload, $file).Replace('\', '/')
            $entry = $zip.CreateEntry($entryPath, 'Optimal')
            $entry.LastWriteTime = $zipTimestamp
            $sourceStream = [IO.File]::OpenRead($file)
            try {
                $entryStream = $entry.Open()
                try { $sourceStream.CopyTo($entryStream) }
                finally { $entryStream.Dispose() }
            }
            finally { $sourceStream.Dispose() }
        }
    }
    finally { $zip.Dispose() }
    Copy-Item -LiteralPath $manifestPath -Destination $zipStage
    "$((Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash)  $zipName" |
        Set-Content -LiteralPath (Join-Path $zipStage "$zipName.sha256") -Encoding ascii
    [IO.Directory]::Move($zipStage, $destination)
    Write-Output (Join-Path $destination $zipName)
}
finally {
    foreach ($name in $oldEnv.Keys) {
        [Environment]::SetEnvironmentVariable($name, $oldEnv[$name], 'Process')
    }
    try { Remove-BuildStage $buildStage $tempRoot }
    finally { Remove-BuildStage $zipStage $output }
}
