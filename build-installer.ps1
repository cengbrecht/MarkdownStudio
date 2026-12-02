#requires -Version 7.2
<#
.SYNOPSIS
    Build and inspect a local x64 per-user MSI from an accepted standalone ZIP.

.DESCRIPTION
    Uses the system Windows Installer, MakeCab and Expand. The input archive and
    its source revision must match the supplied values. The cabinet is read back
    from the MSI and every embedded file is checked before the output is saved.
    This script does not run an installation.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$PayloadZip,
    [Parameter(Mandatory)] [ValidatePattern('^[0-9A-Fa-f]{64}$')] [string]$ExpectedZipSha256,
    [Parameter(Mandatory)] [ValidatePattern('^[0-9A-Fa-f]{40}$')] [string]$ExpectedSourceRevision,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'release/installer')
)

$ErrorActionPreference = 'Stop'
if (!$IsWindows -or ![Environment]::Is64BitProcess) { throw 'Run with 64-bit PowerShell on Windows.' }

if (!('MarkdownStudio.InstallerDatabase' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace MarkdownStudio
{
    public static class InstallerDatabase
    {
        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiOpenDatabaseW(string path, IntPtr mode, out uint database);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiDatabaseImportW(uint database, string folder, string file);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiDatabaseExportW(uint database, string table, string folder, string file);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiGetSummaryInformationW(uint database, string path, uint updates, out uint summary);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiSummaryInfoSetPropertyW(uint summary, uint property, uint type,
            int number, IntPtr time, string text);

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiSummaryInfoPersist(uint summary);

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiDatabaseCommit(uint database);

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiCloseHandle(uint handle);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiDatabaseOpenViewW(uint database, string sql, out uint view);

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiCreateRecord(uint fields);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiRecordSetStringW(uint record, uint field, string value);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiRecordSetStreamW(uint record, uint field, string file);

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiViewExecute(uint view, uint args);

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiViewFetch(uint view, out uint record);

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiRecordReadStream(uint record, uint field, [Out] byte[] buffer, ref uint size);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiVerifyPackageW(string path);

        [DllImport("ole32.dll", ExactSpelling = true)]
        private static extern int CoInitializeEx(IntPtr reserved, uint apartment);

        [DllImport("ole32.dll", ExactSpelling = true)]
        private static extern void CoUninitialize();

        [DllImport("msi.dll", ExactSpelling = true)]
        private static extern uint MsiSetInternalUI(uint level, IntPtr owner);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiOpenPackageExW(string path, uint options, out uint package);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiDoActionW(uint package, string action);

        [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint MsiGetFileVersionW(string path, StringBuilder version, ref uint versionSize,
            StringBuilder language, ref uint languageSize);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint ExtractIconExW(string path, int index, IntPtr large, IntPtr small, uint count);

        public static bool HasEmbeddedIcon(string path)
        {
            uint count = ExtractIconExW(path, -1, IntPtr.Zero, IntPtr.Zero, 0);
            if (count == uint.MaxValue)
                throw new InvalidOperationException("Unable to inspect the standalone executable icon.");
            return count != 0;
        }

        public static string[] GetFileVersion(string path)
        {
            const uint Unversioned = 1006;
            uint versionSize = 64;
            uint languageSize = 256;
            var version = new StringBuilder((int)versionSize);
            var language = new StringBuilder((int)languageSize);
            uint result = MsiGetFileVersionW(path, version, ref versionSize, language, ref languageSize);
            if (result == Unversioned)
                return new[] { "", "" };
            Check(result, "Read MSI file version metadata from " + path);
            return new[] { version.ToString(), language.ToString() };
        }

        private static void Check(uint result, string action)
        {
            if (result != 0)
                throw new InvalidOperationException($"{action} failed (Windows Installer error {result}).");
        }

        public static void VerifyAppSearch(string path)
        {
            const uint ApartmentThreaded = 2;
            const int ChangedApartment = unchecked((int)0x80010106);
            const uint UiNone = 2;
            const uint IgnoreMachineState = 1;
            int apartment = CoInitializeEx(IntPtr.Zero, ApartmentThreaded);
            if (apartment < 0 && apartment != ChangedApartment)
                Marshal.ThrowExceptionForHR(apartment);
            uint previousUI = MsiSetInternalUI(UiNone, IntPtr.Zero);
            try
            {
                // A restricted session exercises AppSearch without running an install sequence.
                Check(MsiOpenPackageExW(path, IgnoreMachineState, out uint package), "Open restricted validation session");
                try { Check(MsiDoActionW(package, "AppSearch"), "Run AppSearch"); }
                finally { MsiCloseHandle(package); }
            }
            finally
            {
                MsiSetInternalUI(previousUI, IntPtr.Zero);
                if (apartment >= 0)
                    CoUninitialize();
            }
        }

        public static void Create(string path, string tables, string[] names, string cabinet, string packageCode)
        {
            const int CreateMode = 3;
            Check(MsiOpenDatabaseW(path, new IntPtr(CreateMode), out uint database), "Create database");
            try
            {
                foreach (string name in names)
                    Check(MsiDatabaseImportW(database, tables, name + ".idt"), "Import " + name);
                AddCabinet(database, cabinet);
                SetSummary(database, packageCode);
                Check(MsiDatabaseCommit(database), "Commit database");
            }
            finally
            {
                MsiCloseHandle(database);
            }
        }

        private static void AddCabinet(uint database, string cabinet)
        {
            Check(MsiDatabaseOpenViewW(database, "INSERT INTO `_Streams` (`Name`, `Data`) VALUES (?, ?)",
                out uint view), "Open streams write view");
            uint record = MsiCreateRecord(2);
            try
            {
                Check(MsiRecordSetStringW(record, 1, "payload.cab"), "Name cabinet stream");
                Check(MsiRecordSetStreamW(record, 2, cabinet), "Read cabinet");
                Check(MsiViewExecute(view, record), "Embed cabinet");
            }
            finally
            {
                MsiCloseHandle(record);
                MsiCloseHandle(view);
            }
        }

        private static void SetSummary(uint database, string packageCode)
        {
            const uint Integer = 3;
            const uint Text = 30;
            Check(MsiGetSummaryInformationW(database, null, 9, out uint summary), "Open summary");
            try
            {
                Check(MsiSummaryInfoSetPropertyW(summary, 2, Text, 0, IntPtr.Zero, "Installation Database"), "Set title");
                Check(MsiSummaryInfoSetPropertyW(summary, 3, Text, 0, IntPtr.Zero, "Markdown Studio Standalone"), "Set subject");
                Check(MsiSummaryInfoSetPropertyW(summary, 4, Text, 0, IntPtr.Zero, "cengbrecht"), "Set author");
                Check(MsiSummaryInfoSetPropertyW(summary, 7, Text, 0, IntPtr.Zero, "x64;1033"), "Set platform and language");
                Check(MsiSummaryInfoSetPropertyW(summary, 9, Text, 0, IntPtr.Zero, packageCode), "Set package code");
                Check(MsiSummaryInfoSetPropertyW(summary, 14, Integer, 500, IntPtr.Zero, null), "Set installer version");
                // The source image is compressed and the per-user installation needs no elevation.
                Check(MsiSummaryInfoSetPropertyW(summary, 15, Integer, 10, IntPtr.Zero, null), "Set source flags");
                Check(MsiSummaryInfoSetPropertyW(summary, 18, Text, 0, IntPtr.Zero, "Markdown Studio"), "Set application");
                Check(MsiSummaryInfoPersist(summary), "Persist summary");
            }
            finally
            {
                MsiCloseHandle(summary);
            }
        }

        public static void Inspect(string path, string folder, string[] names, string cabinet)
        {
            Check(MsiVerifyPackageW(path), "Verify package");
            Check(MsiOpenDatabaseW(path, IntPtr.Zero, out uint database), "Open database read-only");
            try
            {
                foreach (string name in names)
                    Check(MsiDatabaseExportW(database, name, folder, name + ".idt"), "Export " + name);
                Check(MsiDatabaseOpenViewW(database, "SELECT `Data` FROM `_Streams` WHERE `Name` = 'payload.cab'",
                    out uint view), "Open streams read view");
                try
                {
                    Check(MsiViewExecute(view, 0), "Read cabinet stream");
                    Check(MsiViewFetch(view, out uint record), "Fetch cabinet stream");
                    try
                    {
                        using var file = File.Create(cabinet);
                        byte[] buffer = new byte[1 << 16];
                        uint size;
                        do
                        {
                            size = (uint)buffer.Length;
                            Check(MsiRecordReadStream(record, 1, buffer, ref size), "Read embedded cabinet");
                            file.Write(buffer, 0, (int)size);
                        }
                        while (size != 0);
                    }
                    finally
                    {
                        MsiCloseHandle(record);
                    }
                }
                finally
                {
                    MsiCloseHandle(view);
                }
            }
            finally
            {
                MsiCloseHandle(database);
            }
        }
    }
}
'@
}

function Get-TextHash([string]$Value) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Value)))
}

function Get-StableGuid([string]$Value) {
    $hex = (Get-TextHash $Value).ToLowerInvariant()
    # Put a version and RFC variant on the namespace-derived identifier.
    $uuid = $hex.Substring(0, 12) + '8' + $hex.Substring(13, 3) + 'a' + $hex.Substring(17, 15)
    [guid]::ParseExact($uuid, 'N').ToString('B').ToUpperInvariant()
}

function Add-Table(
    [string]$Name, [string]$Columns, [string]$Types, [string]$Key,
    [Collections.IEnumerable]$Rows
) {
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add($Columns.Replace(' ', [char]9))
    $lines.Add($Types.Replace(' ', [char]9))
    $lines.Add("$Name$([char]9)$($Key.Replace(' ', [char]9))")
    foreach ($row in $Rows) { $lines.Add([string]::Join([char]9, [string[]]$row)) }
    [IO.File]::WriteAllLines((Join-Path $authoring "$Name.idt"), $lines, [Text.Encoding]::ASCII)
    $tables.Add($Name)
}

function Test-UpgradePolicy([string]$Table, [version]$Current, [string]$Family) {
    $rows = @(Get-Content -LiteralPath $Table | Select-Object -Skip 3)
    $upgrade = "$Family$([char]9)$([char]9)$Current$([char]9)$([char]9)0$([char]9)$([char]9)OLDPRODUCTS"
    $detect = "$Family$([char]9)$Current$([char]9)$([char]9)$([char]9)2$([char]9)$([char]9)NEWERPRODUCTFOUND"
    if ($rows.Count -ne 2 -or $upgrade -cnotin $rows -or $detect -cnotin $rows) {
        throw 'Read-back upgrade rows differ from the exclusive older/newer product policy.'
    }

    foreach ($test in @{
        'Block newer installed product' = [pscustomobject]@{ Comparison = 1; Expected = 'NEWERPRODUCTFOUND' }
        'Replace older product' = [pscustomobject]@{ Comparison = -1; Expected = 'OLDPRODUCTS' }
        'Exclude equal version from both ranges' = [pscustomobject]@{ Comparison = 0; Expected = '' }
    }.GetEnumerator()) {
        $matching = foreach ($row in $rows) {
            $fields = $row.Split([char]9)
            if ((!$fields[1] -or $test.Value.Comparison -gt 0) -and (!$fields[2] -or $test.Value.Comparison -lt 0)) {
                $fields[6]
            }
        }
        if (($matching -join ',') -cne $test.Value.Expected) { throw "Upgrade policy check failed: $($test.Key)" }
    }
}

function Remove-StagingDirectory([string]$Path, [string]$Parent, [string]$Leaf) {
    if (!(Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Parent.FullName -ne $Parent -or $item.Name -cne $Leaf -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected MSI staging directory: $Path"
    }
    Remove-Item -LiteralPath $item.FullName -Recurse -Force
}

$zipPath = (Resolve-Path -LiteralPath $PayloadZip).ProviderPath


# This family identifies the fork's per-user MSI across releases and major upgrades.
$upgradeCode = '{DA64937A-0C6D-4ABE-8D91-B9B8536CB6C3}'
$productName = 'Markdown Studio Standalone'
$markerKey = 'Software\cengbrecht\MarkdownStudioStandalone\WindowsInstaller'
$tempRoot = [IO.Path]::TrimEndingDirectorySeparator((Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).ProviderPath)
$stageLeaf = "markdownstudio-msi-$([guid]::NewGuid().ToString('N'))"
$stage = New-Item -ItemType Directory -Path (Join-Path $tempRoot $stageLeaf)
try {
    $authoring = (New-Item -ItemType Directory -Path (Join-Path $stage.FullName 'authoring')).FullName
    $inspection = (New-Item -ItemType Directory -Path (Join-Path $stage.FullName 'inspection')).FullName
    $cabSource = (New-Item -ItemType Directory -Path (Join-Path $stage.FullName 'files')).FullName
    $cabExtract = (New-Item -ItemType Directory -Path (Join-Path $stage.FullName 'extracted')).FullName
    $tables = [Collections.Generic.List[string]]::new()
    $directories = [Collections.Generic.List[object[]]]::new()
    $components = [Collections.Generic.List[object[]]]::new()
    $features = [Collections.Generic.List[object[]]]::new()
    $files = [Collections.Generic.List[object[]]]::new()
    $registry = [Collections.Generic.List[object[]]]::new()
    $removeDirs = [Collections.Generic.List[object[]]]::new()
    $payload = [Collections.Generic.List[object]]::new()
    $directories.Add(@('TARGETDIR', '', 'SourceDir'))
    $directories.Add(@('LocalAppDataFolder', 'TARGETDIR', '.'))
    $directories.Add(@('ProgramsDir', 'LocalAppDataFolder', 'Programs'))
    $directories.Add(@('StandaloneDir', 'ProgramsDir', 'MDSTAND|Markdown Studio Standalone'))
    $directories.Add(@('ProgramMenuFolder', 'TARGETDIR', '.'))
    $dirKeys = @{ '' = 'StandaloneDir' }
    $keyNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $ddf = [Collections.Generic.List[string]]::new()
    $ddf.AddRange([string[]]@(
        '.OPTION EXPLICIT', '.Set Cabinet=ON', '.Set Compress=ON', '.Set CompressionType=LZX',
        '.Set CabinetNameTemplate=payload.cab', '.Set DiskDirectoryTemplate=.',
        '.Set MaxDiskSize=0', '.Set MaxCabinetSize=0', '.Set UniqueFiles=ON'
    ))

    $zipStream = [IO.File]::Open($zipPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $zip = $null
    try {
        $zipBytes = $zipStream.Length
        $zipHash = (Get-FileHash -InputStream $zipStream -Algorithm SHA256).Hash
        if ($zipHash -ne $ExpectedZipSha256) { throw "Unexpected input ZIP SHA-256: $zipHash" }
        $zipStream.Position = 0
        $zip = [IO.Compression.ZipArchive]::new($zipStream, [IO.Compression.ZipArchiveMode]::Read, $true)
        $manifestEntry = $zip.GetEntry('payload-manifest.json')
        if (!$manifestEntry) { throw 'The input ZIP does not contain payload-manifest.json.' }
        $reader = [IO.StreamReader]::new($manifestEntry.Open())
        try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json }
        finally { $reader.Dispose() }
        $revision = [string]$manifest.SourceRevision
        $versionText = [string]$manifest.Version
        if ($manifest.SchemaVersion -ne 1 -or $manifest.RuntimeIdentifier -cne 'win-x64' -or
            $manifest.Configuration -cne 'Release' -or $revision -ne $ExpectedSourceRevision -or
            $manifest.ProductVersion -cne "$versionText+$revision" -or
            $versionText -notmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$') {
            throw 'The input manifest does not identify the expected x64 Release payload and MSI version.'
        }
        $version = [version]$versionText
        if ($version.Major -gt 255 -or $version.Minor -gt 255 -or $version.Build -gt 65535) {
            throw 'The input version exceeds Windows Installer ProductVersion limits.'
        }
        $productCode = Get-StableGuid "$upgradeCode/product/$versionText"
        $makerHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
        $packageCode = Get-StableGuid "$upgradeCode/package/$versionText/$zipHash/$makerHash"
        $declared = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $manifest.Files) {
            if ($entry.Path -ceq 'payload-manifest.json' -or !$declared.TryAdd($entry.Path, $entry)) {
                throw "Duplicate or recursive manifest path: $($entry.Path)"
            }
        }
        $relativePaths = [Collections.Generic.List[string]]::new()
        $entries = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $zip.Entries) {
            if ($entry.FullName.EndsWith('/')) { continue }
            $path = $entry.FullName
            if ($path -notmatch '^[A-Za-z0-9_@. /+-]+$' -or $path.Split('/') -match '^$|^[. ]+$|[. ]$' -or
                $path.Split('/') -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)' -or
                !$entries.TryAdd($path, $entry)) {
                throw "Invalid or duplicate Windows payload path: $path"
            }
            $relativePaths.Add($path)
        }
        $relativePaths.Sort([StringComparer]::Ordinal)
        if ($entries.Count -ne ($declared.Count + 1) -or !$entries.ContainsKey('MarkdownStudio.exe')) {
            throw 'The ZIP file listing differs from the declared application payload.'
        }
        foreach ($path in $relativePaths) {
            $entry = $entries[$path]
            $name = $entry.Name
            if ($name.Length -gt 240 -or $entry.Length -gt [int]::MaxValue) { throw "Unsupported MSI file: $path" }
            $parent = 'StandaloneDir'
            $relativeDir = ''
            $parts = $path.Split('/')
            foreach ($part in ($parts | Select-Object -SkipLast 1)) {
                $relativeDir = ($relativeDir + '/' + $part).TrimStart('/')
                if (!$dirKeys.ContainsKey($relativeDir)) {
                    $dirId = (Get-TextHash $relativeDir.ToLowerInvariant()).Substring(0, 24)
                    $key = 'D' + $dirId
                    $dirKeys.Add($relativeDir, $key)
                    $directories.Add(@($key, $parent, "D$($dirId.Substring(0, 7))|$part"))
                }
                $parent = $dirKeys[$relativeDir]
            }
            $id = (Get-TextHash $path.ToLowerInvariant()).Substring(0, 24)
            $fileKey = 'F' + $id
            $component = 'C' + $id
            $marker = 'R' + $id
            if (!$keyNames.Add($fileKey)) { throw "Duplicate MSI file key: $path" }
            $staged = Join-Path $cabSource $fileKey
            $inputStream = $entry.Open()
            try {
                $outputStream = [IO.File]::Create($staged)
                try { $inputStream.CopyTo($outputStream) }
                finally { $outputStream.Dispose() }
            }
            finally { $inputStream.Dispose() }
            $info = Get-Item -LiteralPath $staged
            $info.LastWriteTime = $entry.LastWriteTime.LocalDateTime
            $hash = (Get-FileHash -LiteralPath $staged -Algorithm SHA256).Hash
            if ($path -cne 'payload-manifest.json' -and (!$declared.ContainsKey($path) -or
                $declared[$path].Path -cne $path -or $declared[$path].Bytes -ne $info.Length -or
                $declared[$path].SHA256 -ne $hash)) {
                throw "The ZIP contains a file that differs from its payload manifest: $path"
            }
            $componentCode = Get-StableGuid "$upgradeCode/file/$($path.ToLowerInvariant())"
            $components.Add(@($component, $componentCode, $parent, 260, '', $marker))
            $features.Add(@('Studio', $component))
            $fileVersion, $fileLanguage = [MarkdownStudio.InstallerDatabase]::GetFileVersion($staged)
            $files.Add(@($fileKey, $component, "F$($id.Substring(0, 7)).DAT|$name", $info.Length,
                $fileVersion, $fileLanguage, 512, ($files.Count + 1)))
            $registry.Add(@($marker, 1, $markerKey, $component, '#1', $component))
            $payload.Add([pscustomobject]@{ Path = $path; FileKey = $fileKey; Bytes = $info.Length; SHA256 = $hash })
            $ddf.Add("""files\$fileKey"" ""$fileKey""")
            if ($path -ceq 'MarkdownStudio.exe') { $exeKey = $fileKey }
        }
    }
    finally {
        if ($zip) { $zip.Dispose() }
        $zipStream.Dispose()
    }

    if (!$exeKey) { throw 'MarkdownStudio.exe is missing at the root of the archive.' }
    $menuCode = Get-StableGuid "$upgradeCode/start-menu"
    $components.Add(@('StudioMenu', $menuCode, 'ProgramMenuFolder', 260, '', 'StudioMenuMarker'))
    $features.Add(@('Studio', 'StudioMenu'))
    $registry.Add(@('StudioMenuMarker', 1, $markerKey, 'StudioMenu', '#1', 'StudioMenu'))

    $hasAssociationIcon = [MarkdownStudio.InstallerDatabase]::HasEmbeddedIcon((Join-Path $cabSource $exeKey))
    # Older payloads without an executable icon keep their original registration.
    if ($hasAssociationIcon) {
        # A separate handler lets Windows retain the user's default until they choose this app.
        $associationComponent = 'StudioFileAssociations'
        $associationCode = Get-StableGuid "$upgradeCode/file-associations"
        $progId = 'cengbrecht.MarkdownStudio.Standalone'
        $progIdKey = "Software\Classes\$progId"
        $capabilities = 'Software\cengbrecht\MarkdownStudioStandalone\Capabilities'
        $fileIcon = '"[#{0}]",0' -f $exeKey
        $openCommand = '"[#{0}]" "%1"' -f $exeKey
        $components.Add(@($associationComponent, $associationCode, 'StandaloneDir', 260, '', 'StudioRegisteredApp'))
        $features.Add(@('Studio', $associationComponent))
        $registry.Add(@('StudioRegisteredApp', 1, 'Software\RegisteredApplications', $productName, $capabilities, $associationComponent))
        $registry.Add(@('StudioAssociationName', 1, $progIdKey, '', 'Markdown Document', $associationComponent))
        $registry.Add(@('StudioAssociationIcon', 1, "$progIdKey\DefaultIcon", '', $fileIcon, $associationComponent))
        $registry.Add(@('StudioAssociationOpen', 1, "$progIdKey\shell\open\command", '', $openCommand, $associationComponent))
        $registry.Add(@('StudioCapabilityName', 1, $capabilities, 'ApplicationName', $productName, $associationComponent))
        $registry.Add(@('StudioCapabilityDescription', 1, $capabilities, 'ApplicationDescription',
            'A native Windows editor for Markdown files.', $associationComponent))
        $registry.Add(@('StudioCapabilityIcon', 1, $capabilities, 'ApplicationIcon', $fileIcon, $associationComponent))
        # Keep these file types aligned with the MSIX manifest's Markdown association.
        foreach ($extension in '.md', '.markdown', '.mdown', '.mkd', '.mdx') {
            $suffix = $extension.Substring(1)
            $registry.Add(@("StudioOpenWith_$suffix", 1, "Software\Classes\$extension\OpenWithProgids", $progId, '', $associationComponent))
            $registry.Add(@("StudioCapability_$suffix", 1, "$capabilities\FileAssociations", $extension, $progId, $associationComponent))
        }
    }

    foreach ($key in ($dirKeys.Values | Sort-Object)) {
        $removeDirs.Add(@("Remove$key", 'StudioMenu', '', $key, 2))
    }

    Add-Table Property 'Property Value' 's72 l0' Property @(
        ,@('ProductCode', $productCode)
        ,@('UpgradeCode', $upgradeCode)
        ,@('ProductVersion', $versionText)
        ,@('ProductName', $productName)
        ,@('ProductLanguage', '1033')
        ,@('Manufacturer', 'cengbrecht')
        ,@('SecureCustomProperties', 'OLDPRODUCTS;NEWERPRODUCTFOUND')
        ,@('MSIRESTARTMANAGERCONTROL', 'DisableShutdown')
        ,@('REBOOT', 'ReallySuppress')
    )
    Add-Table Directory 'Directory Directory_Parent DefaultDir' 's72 S72 l255' Directory $directories
    Add-Table Component 'Component ComponentId Directory_ Attributes Condition KeyPath' 's72 S38 s72 i2 S255 S72' Component $components
    Add-Table Feature 'Feature Feature_Parent Title Description Display Level Directory_ Attributes' 's38 S38 L64 L255 I2 i2 S72 i2' Feature @(
        ,@('Studio', '', $productName, 'Markdown Studio x64 editor', 1, 1, '', 0)
    )
    Add-Table FeatureComponents 'Feature_ Component_' 's38 s72' 'Feature_ Component_' $features
    Add-Table File 'File Component_ FileName FileSize Version Language Attributes Sequence' 's72 s72 l255 i4 S72 S20 I2 i2' File $files
    Add-Table Registry 'Registry Root Key Name Value Component_' 's72 i2 l255 L255 L0 s72' Registry $registry
    Add-Table Shortcut 'Shortcut Directory_ Name Component_ Target Arguments Description Hotkey Icon_ IconIndex ShowCmd WkDir DisplayResourceDLL DisplayResourceId DescriptionResourceDLL DescriptionResourceId' 's72 s72 l128 s72 s72 S255 L255 I2 S72 I2 I2 S72 S255 I2 S255 I2' Shortcut @(
        ,@('StudioLink', 'ProgramMenuFolder', "MDSTAND|$productName", 'StudioMenu', "[#$exeKey]", '',
            'Open Markdown Studio Standalone', '', '', '', 1, 'StandaloneDir', '', '', '', '')
    )
    Add-Table RemoveFile 'FileKey Component_ FileName DirProperty InstallMode' 's72 s72 L255 s72 i2' FileKey $removeDirs
    Add-Table Media 'DiskId LastSequence DiskPrompt Cabinet VolumeLabel Source' 'i2 i2 L64 S255 S32 S72' DiskId @(
        ,@(1, $files.Count, '', '#payload.cab', '', '')
    )
    Add-Table Upgrade 'UpgradeCode VersionMin VersionMax Language Attributes Remove ActionProperty' 's38 S20 S20 S255 i4 S255 s72' 'UpgradeCode VersionMin VersionMax Language Attributes' @(
        ,@($upgradeCode, '', $versionText, '', 0, '', 'OLDPRODUCTS')
        ,@($upgradeCode, $versionText, '', '', 2, '', 'NEWERPRODUCTFOUND')
    )
    $webViewKey = 'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    # AppSearch requires this table even when every search reads a raw registry value.
    Add-Table Signature 'Signature FileName MinVersion MaxVersion MinSize MaxSize MinDate MaxDate Languages' 's72 s255 S20 S20 I4 I4 I4 I4 S255' Signature @()
    Add-Table RegLocator 'Signature_ Root Key Name Type' 's72 i2 s255 S255 I2' Signature_ @(
        ,@('WebViewMachine', 2, $webViewKey, 'pv', 2)
        ,@('WebViewUser', 1, $webViewKey, 'pv', 2)
    )
    Add-Table AppSearch 'Property Signature_' 's72 s72' 'Property Signature_' @(
        ,@('WEBVIEW2_MACHINE', 'WebViewMachine')
        ,@('WEBVIEW2_USER', 'WebViewUser')
    )
    Add-Table LaunchCondition 'Condition Description' 's255 l255' Condition @(
        ,@('NOT ALLUSERS', 'This installer supports installation for the current Windows user only.')
        ,@('Installed OR NOT NEWERPRODUCTFOUND', 'A later version of Markdown Studio Standalone is already installed.')
        ,@('Installed OR ((WEBVIEW2_MACHINE AND WEBVIEW2_MACHINE <> "0.0.0.0") OR (WEBVIEW2_USER AND WEBVIEW2_USER <> "0.0.0.0"))',
            'Install the Microsoft Edge WebView2 Evergreen Runtime, then retry Markdown Studio Standalone setup.')
    )
    Add-Table InstallExecuteSequence 'Action Condition Sequence' 's72 S255 I2' Action @(
        ,@('FindRelatedProducts', '', 25)
        ,@('AppSearch', '', 50)
        ,@('LaunchConditions', '', 100)
        ,@('CostInitialize', '', 800)
        ,@('FileCost', '', 900)
        ,@('CostFinalize', '', 1000)
        ,@('InstallValidate', '', 1400)
        ,@('InstallInitialize', '', 1500)
        ,@('RemoveExistingProducts', 'NOT Installed AND OLDPRODUCTS', 1510)
        ,@('ProcessComponents', '', 1600)
        ,@('UnpublishFeatures', '', 1800)
        ,@('RemoveRegistryValues', '', 2600)
        ,@('RemoveShortcuts', '', 3200)
        ,@('RemoveFiles', '', 3500)
        ,@('RemoveFolders', '', 3600)
        ,@('InstallFiles', '', 4000)
        ,@('CreateShortcuts', '', 4500)
        ,@('WriteRegistryValues', '', 5000)
        ,@('RegisterProduct', '', 6100)
        ,@('PublishFeatures', '', 6300)
        ,@('PublishProduct', '', 6400)
        ,@('InstallFinalize', '', 6600)
    )

    $ddfPath = Join-Path $stage.FullName 'payload.ddf'
    [IO.File]::WriteAllLines($ddfPath, $ddf, [Text.Encoding]::ASCII)
    Push-Location -LiteralPath $stage.FullName
    try {
        & (Join-Path $env:SystemRoot 'System32/makecab.exe') /V0 /F payload.ddf *> makecab.log
        if ($LASTEXITCODE -ne 0) {
            $detail = (Get-Content -LiteralPath 'makecab.log' -Tail 12) -join [Environment]::NewLine
            throw "MakeCab failed with exit code $LASTEXITCODE. $detail"
        }
    }
    finally { Pop-Location }
    $cabinet = Join-Path $stage.FullName 'payload.cab'
    if (!(Test-Path -LiteralPath $cabinet -PathType Leaf) -or @(Get-ChildItem -LiteralPath $stage.FullName -Filter '*.cab').Count -ne 1) {
        throw 'MakeCab did not produce exactly one cabinet.'
    }

    $stem = "MarkdownStudio-Standalone-$versionText-win-x64-$($revision.Substring(0, 12))"
    $msi = Join-Path $stage.FullName "$stem.msi"
    [MarkdownStudio.InstallerDatabase]::Create($msi, $authoring, $tables.ToArray(), $cabinet, $packageCode)
    $embedded = Join-Path $inspection 'payload.cab'
    [MarkdownStudio.InstallerDatabase]::Inspect($msi, $inspection, $tables.ToArray(), $embedded)
    [MarkdownStudio.InstallerDatabase]::VerifyAppSearch($msi)
    foreach ($table in $tables) {
        $expectedRows = @(Get-Content -LiteralPath (Join-Path $authoring "$table.idt") | Select-Object -Skip 3 | Sort-Object -CaseSensitive)
        $actualRows = @(Get-Content -LiteralPath (Join-Path $inspection "$table.idt") | Select-Object -Skip 3 | Sort-Object -CaseSensitive)
        if ($expectedRows.Count -ne $actualRows.Count -or (Compare-Object $expectedRows $actualRows -CaseSensitive)) {
            throw "MSI table content changed on read-back: $table"
        }
    }
    Test-UpgradePolicy (Join-Path $inspection 'Upgrade.idt') $version $upgradeCode
    $expand = Join-Path $env:SystemRoot 'System32/expand.exe'
    $cabinetListing = & $expand '-D' $embedded
    if ($LASTEXITCODE -ne 0) { throw "Cabinet listing failed with exit code $LASTEXITCODE." }
    $cabinetOrder = foreach ($line in $cabinetListing) {
        if ($line -cmatch ':\s+(F[0-9A-F]{24})$') { $Matches[1] }
    }
    $fileOrder = Get-Content -LiteralPath (Join-Path $inspection 'File.idt') | Select-Object -Skip 3 |
        ForEach-Object { ,$_.Split([char]9) } | Sort-Object { [int]$_[-1] } | ForEach-Object { $_[0] }
    if (($cabinetOrder -join ',') -cne ($fileOrder -join ',')) {
        throw 'The cabinet member order differs from the MSI File.Sequence column.'
    }
    & $expand '-F:*' $embedded $cabExtract | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Expand failed with exit code $LASTEXITCODE." }
    if (@(Get-ChildItem -LiteralPath $cabExtract -File -Force).Count -ne $payload.Count) {
        throw 'The embedded cabinet file count differs from the input ZIP.'
    }
    foreach ($item in $payload) {
        $extracted = Get-Item -LiteralPath (Join-Path $cabExtract $item.FileKey) -Force
        if ($extracted.Length -ne $item.Bytes -or (Get-FileHash -LiteralPath $extracted.FullName -Algorithm SHA256).Hash -ne $item.SHA256) {
            throw "The embedded cabinet contains different bytes for $($item.Path)."
        }
    }

    $outputRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
    $outputRoot = [IO.Directory]::CreateDirectory($outputRoot).FullName
    $outputRoot = [IO.Path]::TrimEndingDirectorySeparator($outputRoot)
    $runId = [guid]::NewGuid().ToString('N')
    $candidateRoot = Join-Path $outputRoot "$stem-$($runId.Substring(0, 12))"
    $outputStageLeaf = ".markdownstudio-msi-output-$runId"
    $outputStage = Join-Path $outputRoot $outputStageLeaf
    $artifact = Join-Path $candidateRoot "$stem.msi"
    $result = [ordered]@{
        ProductName = $productName
        Version = $versionText
        Architecture = 'x64'
        Scope = 'Per-user'
        PayloadSourceRevision = $revision
        PayloadZip = $zipPath
        PayloadZipBytes = $zipBytes
        PayloadZipSHA256 = $zipHash
        BuilderSHA256 = $makerHash
        ProductCode = $productCode
        UpgradeCode = $upgradeCode
        PackageCode = $packageCode
        Path = $artifact
        Bytes = (Get-Item -LiteralPath $msi).Length
        SHA256 = (Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash
        VerifiedTables = $tables.ToArray()
        VerifiedPayloadFiles = $payload.Count
        VerifiedCabinetOrder = $true
        MarkdownFileAssociations = $hasAssociationIcon
        VersionedPayloadFiles = @($files | Where-Object { $_[4] }).Count
        Signing = 'Unsigned'
        UpgradeTableChecks = @('Replace lower version', 'Block higher version', 'Exclude equal version')
        AppSearchValidation = 'Passed in restricted Windows Installer session'
        ICEValidation = 'Not run'
        InstalledLifecycle = 'Not run'
    }
    [void][IO.Directory]::CreateDirectory($outputStage)
    try {
        $stagedMsi = Join-Path $outputStage "$stem.msi"
        [IO.File]::Copy($msi, $stagedMsi, $false)
        if ((Get-FileHash -LiteralPath $stagedMsi -Algorithm SHA256).Hash -ne $result.SHA256) {
            throw "Saved MSI hash differs from the inspected MSI: $stagedMsi"
        }
        $report = Join-Path $outputStage "$stem.validation.json"
        $result | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $report -Encoding utf8NoBOM
        [IO.Directory]::Move($outputStage, $candidateRoot)
    }
    finally { Remove-StagingDirectory $outputStage $outputRoot $outputStageLeaf }
    [pscustomobject]$result
}
finally { Remove-StagingDirectory $stage.FullName $tempRoot $stageLeaf }
