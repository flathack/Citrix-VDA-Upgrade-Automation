# Citrix VDA Upgrade Orchestrator

> [!WARNING]
> **Development snapshot — do not deploy.** The Windows release gate is currently blocked while mutable runtime artifacts are moved below protected subdirectories so atomic updates remain compatible with the retained runtime-root guard. This repository has no release-ready commit or supported version yet.

A reboot-resilient PowerShell orchestrator for upgrading Windows Citrix Virtual Delivery Agents (VDAs). It validates and stages a Citrix-signed installer, removes an older VDA, cleans only the explicitly guarded `PvsAgent` remnant directory, resumes after required restarts as `SYSTEM`, and verifies both the installed VDA and Citrix Desktop Service (`BrokerAgent`).

> **Important:** This is infrastructure automation, not a Citrix product. Test it on representative pilot machines before any wider deployment. It can uninstall a VDA, stop processes/services under the guarded PvsAgent directory, and schedule reboots.

## Highlights

- **Safe restart handling:** a persisted state machine plus a scheduled `SYSTEM` task resumes work after reboots.
- **Preflight before disruption:** the selected VDA installer is validated and copied into the state directory before removal of the existing VDA begins.
- **Signature verification:** every staged or cached executable must have a valid Authenticode signature whose exact publisher name is `Citrix Systems, Inc.` or `Cloud Software Group, Inc.`. This gate cannot be disabled by configuration.
- **Bounded retries:** uninstall, cleanup, installation, and reboot limits fail closed into a diagnosable `Failed` state.
- **Component preservation:** it does **not** recursively remove shared Citrix directories such as `C:\Program Files\Citrix`; only `C:\ProgramData\Citrix\PvsAgent` is eligible for guarded cleanup.
- **No embedded organization data:** controllers and installation parameters are supplied through a local configuration file that is ignored by Git. The SYSTEM task name and runtime root are deliberately fixed security boundaries.

## Requirements

- Windows 10/11 with **Windows PowerShell 5.1**, for single-session workstation or Remote PC VDA deployments supported by the selected Citrix release. Windows Server and multi-session VDA deployments are not claimed as supported by this project.
- Local Administrator rights to start or remove the scheduled task. Runtime executions run as `SYSTEM`.
- A supported Citrix VDA installer (`VDAWorkstationSetup*.exe`, `VDAWorkstationCoreSetup*.exe`, `VDASingleSessionCoreSetup*.exe`, or `XenDesktopVdaSetup.exe`).
- An approved maintenance window: the workflow can schedule several restarts.
- Citrix installation parameters verified for your deployment model and release. Consult the current Citrix product documentation for supported command-line switches.

## Quick start

1. Download a Citrix-signed VDA installer and place it in a local staging folder, for example `C:\VDA-Installer`.
2. Copy the public template and edit **only the local copy**:

   ```powershell
   Copy-Item .\vda-update.config.example.psd1 .\vda-update.config.psd1
   notepad .\vda-update.config.psd1
   ```

   Set `InstallerDirectory` and review `InstallArguments`. Add site-specific options such as `/controllers` only in this ignored local file.
3. Review the [administrator runbook](docs/ADMINISTRATOR-GUIDE.md), especially the pilot and rollback sections.
4. In an elevated **Windows PowerShell 5.1** session, start the orchestrator:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Start -ConfigPath .\vda-update.config.psd1
   ```

5. Query current state and recent logs:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Status -ConfigPath .\vda-update.config.psd1
   ```

The initial start first establishes and verifies the protected `C:\ProgramData\Citrix-VDA-Update` boundary for `SYSTEM` and local Administrators. Before trusting this predictable namespace, it acquires a retained no-follow directory handle with read-only sharing; a conflicting pre-existing write/delete capability fails closed. That exact root guard remains alive through scheduled-task registration/start or a 32-bit caller's Sysnative handoff. The orchestrator then validates and stages the payload. The task script is regenerated from the script block already parsed by PowerShell, and the task configuration is regenerated from the already validated in-memory schema; mutable source paths are not reopened for the SYSTEM handoff. The staged bytes, reparse ancestry, and effective ACLs are verified before privileged use.

Cached Citrix uninstall/resume launchers are used only from fixed Citrix cache roots after regular-file, no-reparse, ACL/owner, Authenticode, and exact-publisher checks. An untrusted cache candidate is ignored; the staged and independently validated payload remains the uninstall fallback.

## Actions

| Action | Effect |
|---|---|
| `Start` | Validates and stages the installer, writes initial state, creates the `SYSTEM` task, and starts it. It fails rather than replacing an existing task with the protected task name. |
| `Run` | Runs one state-machine iteration. Intended for the scheduled task, not routine interactive use. |
| `Status` | Prints the persisted state and the final 30 technical log lines. |
| `RemoveTask` | Removes the scheduled task; it does not delete state, logs, or staged installer data. |

## Runtime evidence

By default, evidence is under `C:\ProgramData\Citrix-VDA-Update`:

- `state.json` — phase, attempts, reboot count, selected installer, and final error/success information. Reads use a strict schema, type/range checks, and canonical payload containment; malformed or unexpected state fails closed.
- `Logs\VDA-Update-Orchestrator.log` — chronological technical log.
- `Logs\Citrix-VDA-Update-Bootstrap.log` — early process/bitness/entry diagnostics.
- `Payload\...` — per-run staged installer copy protected by the runtime-directory ACL.
- `VDA-Update-Orchestrator.ps1` and `vda-update.config.psd1` — protected, byte-verified artifacts regenerated from the parsed script and validated configuration for the scheduled task.

Set `AdminStatusDirectory` only if you deliberately need an additional compact status file, and only to `C:\ProgramData\Citrix-VDA-Update\AdminStatus`. Other output paths are rejected so that `SYSTEM` never writes status data to an arbitrary destination.

## Configuration and privacy

The repository includes `vda-update.config.example.psd1` only. The actual `vda-update.config.psd1` is intentionally excluded by `.gitignore`; it may contain internal controller names or operational paths. Never commit installer binaries, state files, logs, credentials, or production configuration.

Configuration is read once through a retained no-follow handle (64 KiB maximum) and parsed only as one literal PowerShell hashtable. Numeric values require exact integer types: operation/reboot limits are `1..10`, `ProcessTimeoutMinutes` is `1..720`, and `RebootDelaySeconds` is `0..3600`. Numeric strings, Booleans, floating-point values, dynamic expressions, unknown keys, and signature-bypass options fail closed.

## Testing

The portable parser/policy suite runs in PowerShell 7 or Windows PowerShell 5.1 and does not invoke a VDA installer:

```powershell
pwsh -NoProfile -File .\tests\VDA-Update-Orchestrator.Tests.ps1
```

Run the Windows integration suite only on a disposable test VM from an elevated Windows PowerShell 5.1 session. The explicit opt-in prevents accidental fixture/ACL changes on a production VDA. It verifies real ACLs, Authenticode rejection, runtime-root rename blocking and pre-opened-capability refusal, whole-tree retained-handle cleanup without partial deletion, path-identity swaps, reparse-point rejection, and registered scheduled-task definitions:

```powershell
$env:VDA_SECURITY_TEST_VM = '1'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Windows-Security.Tests.ps1
```

The optional fixed-path PVS end-to-end fixture is destructive and refuses to run if `C:\ProgramData\Citrix\PvsAgent` already exists. Use it only on a disposable test VM by setting `VDA_RUN_DESTRUCTIVE_PVS_TEST=1`.

See [docs/ADMINISTRATOR-GUIDE.md](docs/ADMINISTRATOR-GUIDE.md) for the operational sequence, safeguards, troubleshooting, and recovery guidance.

## License and trademarks

Released under the [MIT License](LICENSE). Citrix, Citrix Virtual Apps and Desktops, and related marks are trademarks of their respective owners. This project is independent and is not affiliated with, endorsed by, or supported by Citrix or Cloud Software Group.
