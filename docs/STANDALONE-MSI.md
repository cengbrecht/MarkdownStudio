# Markdown Studio Standalone x64 MSI

The standalone Windows Installer package uses the exact files from a validated x64 Release ZIP. Build on Windows with 64-bit PowerShell 7.2 or later, Windows Installer, MakeCab and Expand. The installer build can run offline.

Run `Get-Help .\build-standalone.ps1 -Examples` from the repository root for the ZIP build command. Use the ZIP, its `.sha256` file, and `payload-manifest.json` from the same output folder under `release\standalone`.

~~~powershell
$zip = Read-Host 'Full path to the validated standalone ZIP'
$sha256 = ((Get-Content -LiteralPath "$zip.sha256" -Raw).Trim() -split '\s+')[0]
$manifestPath = Join-Path (Split-Path -Parent $zip) 'payload-manifest.json'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
.\build-installer.ps1 -PayloadZip $zip -ExpectedZipSha256 $sha256 -ExpectedSourceRevision $manifest.SourceRevision
~~~

The script checks the ZIP hash, payload manifest, and source revision. It opens the completed MSI read-only, compares the authored tables, verifies cabinet order against the file sequence, and verifies the size and SHA-256 of every extracted member against the ZIP, including the payload manifest. It also runs the WebView2 prerequisite search using the Windows Installer engine in a restricted session. The validation report records these checks, the package identity, the payload source revision and the input, builder and output SHA-256 hashes. Each run saves the MSI and report together in a fresh subdirectory.

## Installation behavior

- Windows Installer registers **Markdown Studio Standalone** in Installed apps for the current user and creates a Start menu shortcut. The application files go in **%LOCALAPPDATA%\Programs\Markdown Studio Standalone**.
- The app targets Windows 10 build 17763 or later. Setup checks the documented current-user and machine registry locations for the Microsoft Edge WebView2 Evergreen Runtime and explains how to proceed if the runtime is missing. Maintenance and uninstall remain available if the runtime is later removed.
- New versions inherit the same MSI UpgradeCode. Windows Installer detects and transactionally replaces earlier versions. An earlier MSI blocks installation if a later version is installed. Use the original MSI for same-version repair and increment the three-part numeric product version for an upgrade.
- The installer owns its program folder, shortcut, product registration, and per-user file handler. Installed and ZIP builds share standalone settings and WebView2 data at **%LOCALAPPDATA%\MarkdownStudio\Standalone**. Maintenance and removal preserve that folder. The Store app retains its separate package identity and data.
- **Markdown Studio Standalone** appears in **Open with** and **Settings → Apps → Default apps** for `.md`, `.markdown`, `.mdown`, `.mkd`, and `.mdx`. Each extension keeps its current default when the MSI installs. Explorer shows the embedded Markdown Studio icon on documents when Markdown Studio Standalone is selected as the default for that extension.
- When building an installer from an older ZIP whose executable has no embedded icon, the installer retains the older registration behavior. The MSI validation report records whether Markdown file associations are included.
- The MSI uses an embedded cabinet and standard Windows Installer actions for installation, repair, upgrade, rollback, and removal. Close Markdown Studio Standalone normally and save your work before repair, upgrade, or uninstall. Setup disables automatic app shutdown by Restart Manager and suppresses automatic reboots. Windows Installer can still report that a restart is required.

## Lifecycle validation

Run after installation approval in a disposable Windows x64 test account or VM with the Store app and portable ZIP available. Snapshot the VM and back up the sample documents and standalone settings before testing.

1. **Prerequisite and account scope.** Confirm the candidate hash matches its validation report. On a VM without WebView2, confirm installation displays the prerequisite message and leaves the app absent. On a snapshot with the Evergreen Runtime, install as a standard user. Verify no elevation prompt, the LocalAppData path, the Installed apps entry, and the Start shortcut. Save the verbose log.
2. **Installed app and coexistence.** Verify the Markdown Studio icon on the executable in Explorer, in the Start menu, and on the taskbar after launching from Start. Verify the About version and load a Markdown path with spaces and a file containing Mermaid. Change a setting and restart to verify persistence. In the test account, confirm that both the Store and standalone apps appear in **Open with** and that installing the MSI preserved the original default. Use **Default apps** to select each handler in turn and verify its document icon and double-click behavior, including a path with spaces. Restore the original default when done.
3. **Repair.** Close the app and move a representative installed file to a backup outside the install directory. Run repair, compare the restored file to the payload manifest, and launch again. Verify settings and WebView2 state.
4. **Upgrade and downgrade.** Build a higher-version MSI from a separately validated ZIP. Install over the first version and verify its registration was replaced, the new app launches, and standalone state persists. Run the older MSI again and confirm the newer installation is still present. This tests the version policy through Windows Installer.
5. **Files in use.** On a disposable VM, open a sample file in the installed app and make an unsaved edit. Try repair, upgrade, and removal with the app running. Check for the files-in-use prompt or a clear failure, cancel the attempt, and verify that the app and edit are still available. Save and close the app normally, then retry. Record any restart-required status. If Windows queues work for a restart, verify completed application files and registration after a separately approved restart on the disposable VM.
6. **Rollback.** On a disposable VM, start the higher MSI over the working older version and cancel after old-product removal begins and before finalization. Verify the older version's app files, shortcut, registration, and settings still work. Repeat cancellation during first installation and check that it leaves the app files and registration absent. If the transaction completes before cancellation, restore the snapshot and leave rollback pending until a failure is observed inside the transaction. Restore the snapshot if rollback or cleanup fails.
7. **Uninstall.** Remove the product from Installed apps or use the uninstall command. Verify that the shortcut, registration, and installer-owned application files are removed. Recheck standalone state, user documents, the Store app, the ZIP, and the Markdown default app. Keep the exact MSI hashes and separate verbose logs for each transition.

After approval, set **$msi** to the full candidate path in the test account.

~~~powershell
msiexec.exe /i  $msi /qb /norestart '/L*v' "$env:TEMP\MarkdownStudio-install.log"
msiexec.exe /fa $msi /qb /norestart '/L*v' "$env:TEMP\MarkdownStudio-repair.log"
msiexec.exe /x  $msi /qb /norestart '/L*v' "$env:TEMP\MarkdownStudio-uninstall.log"
~~~

Record Windows Installer structured database validation (ICE) separately when its Windows SDK tooling is available. The local build checks package structure, contents and version table rules. The installed lifecycle and rollback require evidence from the approved runtime environment.

## References

- [Windows Installer package context](https://learn.microsoft.com/windows/win32/msi/installation-context)
- [Windows Installer major upgrades](https://learn.microsoft.com/windows/win32/msi/major-upgrades)
- [Windows Installer RemoveExistingProducts](https://learn.microsoft.com/windows/win32/msi/removeexistingproducts-action)
- [Microsoft Edge WebView2 runtime distribution](https://learn.microsoft.com/microsoft-edge/webview2/concepts/distribution)
