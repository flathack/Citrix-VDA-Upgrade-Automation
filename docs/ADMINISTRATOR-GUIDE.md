# Administrator guide

This runbook is for administrators who operate `VDA-Update-Orchestrator.ps1` in a controlled Windows environment. Read it before deployment; the workflow changes installed software and can reboot endpoints.

## 1. Decide whether this tool fits the target

Use the orchestrator only for Windows 10/11 single-session workstation or Remote PC VDA upgrades where an automated local VDA uninstall/reinstall is appropriate and the selected Citrix release supports that operating system. This project does not claim support for Windows Server or multi-session VDA deployments. Do **not** use it as an unreviewed replacement for Citrix guidance, change management, image management, or deployment tooling.

The script is intentionally conservative in two important ways:

- it does not recursively delete shared Citrix product directories;
- it may recursively remove only `C:\ProgramData\Citrix\PvsAgent`; it rejects reparse points and unsafe parents, then acquires retained no-follow handles for the entire tree without write/delete sharing before the first deletion. A pre-existing mutable handle anywhere in the tree aborts deletion; otherwise ACL protection and delete-on-close are applied to those exact retained identities.

If your environment requires cleanup outside that path, stop and design a separate, reviewed procedure. Do not broaden `PvsAgentDirectory` expecting the cleanup code to follow it: the hard safety boundary remains the exact Citrix PvsAgent directory.

## 2. Pre-deployment checklist

Before `Start`:

1. Obtain the VDA installer from an approved Citrix/Cloud Software Group source.
2. Verify its hash using your software-distribution process and retain the approval record.
3. Place only the intended installer(s) in the configured `InstallerDirectory`. The orchestrator chooses the highest detectable release/version, so remove stale candidates to avoid ambiguity.
4. Copy `vda-update.config.example.psd1` to `vda-update.config.psd1` and set the staging directory and VDA arguments. Do not change the fixed state directory or task name.
5. Confirm the installer has a valid Authenticode signature from the expected Citrix/Cloud Software Group publisher. Signature validation is mandatory and has no configuration bypass.
6. Verify required Citrix command-line options against current vendor documentation. In particular, validate controller addresses and whether the installer is appropriate for your VDA delivery model.
7. Confirm the endpoint has an approved maintenance window and a supported restart path.
8. Pilot on representative machines first: same OS, VDA generation, connectivity, policy, and installed Citrix components.
9. Ensure endpoint administrators can access `C:\ProgramData\Citrix-VDA-Update` for recovery. Do not pre-create it with weak permissions or place a junction/symlink anywhere in its path.

## 3. Configuration reference

| Key | Purpose | Production guidance |
|---|---|---|
| `InstallerDirectory` | Local directory containing VDA installer binaries. | Use a locally available, access-controlled staging path. |
| `InstallArguments` | Citrix VDA command-line options. | Begin with the template and add only documented, tested deployment-specific switches. The script appends exact `/quiet`, `/noreboot`, and `/noresume` tokens when absent; it does not interpret or remove conflicting vendor-specific options. Administrators must validate the resulting semantics. |
| `StateDirectory` | State, logs, staged installer, and copies used by the task. | **Fixed** to `C:\ProgramData\Citrix-VDA-Update`. The script rejects other paths and reparse points, hardens and verifies the root plus its `State`, `Task`, `Logs`, `Handoff`, `Bootstrap`, and `Payload` child namespaces, then retains the root guard through a confirmed task or Sysnative child handoff. A conflicting pre-existing mutable handle aborts execution. |
| `TaskName` | Scheduled task name. | **Fixed** to `Citrix VDA Update Orchestrator` to avoid replacing an unrelated task. |
| `AdminStatusDirectory` | Optional location for one compact status report. | Leave blank, or use only the protected `C:\ProgramData\Citrix-VDA-Update\AdminStatus` child path. Other destinations are rejected. |
| `AdminStatusLogName` | Leaf file name for the optional compact status report. | Must be a non-empty file name without directory components. |
| `PvsAgentDirectory` | PVS residue path. | Do not change it to a broader path; cleanup is restricted to the Citrix PvsAgent location. |
| `Max*Attempts`, `MaxReboots` | Fail-closed operation limits. | Exact integer from `1` through `10`. Do not raise limits merely to suppress a failure; diagnose the cause first. |
| `ProcessTimeoutMinutes` | Per process deadline. | Exact integer from `1` through `720`; set it from measured pilot performance and maintenance-window limits. |
| `RebootDelaySeconds` | Delay before a requested restart. | Exact integer from `0` through `3600`; allow enough time to notify connected users. |
| `NoReboot` | Records a reboot requirement without scheduling it. | Use only where an external, tested reboot controller continues the workflow. |

The external configuration is limited to 64 KiB, opened once through a retained no-follow handle, and parsed from those exact bytes as one literal PowerShell hashtable. Unknown keys, type casts, interpolated strings, parenthesized or computed expressions, coercive or out-of-range numeric values, and non-Boolean Boolean options are rejected. The protected SYSTEM configuration is regenerated from the validated in-memory values rather than copied from a mutable source path, and it cannot disable signature validation. Mutable state and privileged artifacts live below dedicated protected child namespaces because the retained root guard intentionally blocks rename/delete operations on direct root children. After stale task artifacts are removed, a separate retained `Task` namespace guard binds creation and byte verification of the new script/configuration through registration, process start, and confirmed child takeover. For a 32-bit deployment agent, the protected `Bootstrap` parent is frozen before a random run directory is created; retained parent and run-directory guards then bind the regenerated artifacts until the 64-bit Sysnative PowerShell child exits. For the asynchronous scheduled-task start, the parent retains its runtime-root guard until a nonce-bound acknowledgement proves that the SYSTEM child holds the same root identity. A post-registration start error or missing/invalid acknowledgement invokes disable/stop/unregister and absence verification while that guard is held. Successful verification permits normal release; any cleanup error is surfaced and may leave a residual task that must be handled as described in section 5.

Cached uninstall/resume launchers are executable input. The orchestrator accepts them only below fixed Citrix cache roots after a no-follow, acquire-before-trust directory-chain probe, protected ownership/ACL checks, reparse rejection, a valid Authenticode chain, and an exact Citrix or Cloud Software Group publisher name. The exact validated file remains read-locked until the launched process exits. Invalid candidates are ignored and logged.

## 4. Deployment and monitoring

Run the start action in an elevated Windows PowerShell 5.1 session:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Start -ConfigPath .\vda-update.config.psd1
```

Observe progress without starting a new task:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Status -ConfigPath .\vda-update.config.psd1
```

Interpret `State\state.json` as the authoritative status only inside the protected runtime directory. The reader rejects unknown/missing keys, invalid types or ranges, unsupported phases, oversized JSON, reparse-point files, and installer paths outside the canonical payload root:

- `Detect`, `Uninstall`, `PostUninstall`, `CleanupPvsAgent`, `Install`, `ResumeInstall`, and `Verify` are active phases.
- `AwaitingReboot` means state was persisted before a restart; the scheduled task continues after the next boot. Repeated triggers on the same boot return the existing pending-reboot result without aborting/rescheduling shutdown or incrementing `RebootCount`.
- `Completed` means version comparison and `BrokerAgent` verification passed; the task disable operation was performed and re-read from Task Scheduler before success returned.
- `Failed` means a bound was reached or an unrecoverable error occurred and requires human diagnosis. Task lookup/ownership/disable failures are surfaced rather than silently reported as a successful disable.

## 5. Failure handling and recovery

1. Do not repeatedly run `Start` against an active endpoint. First inspect `State\state.json` and `Logs\VDA-Update-Orchestrator.log`. If the fixed task name already exists, the script fails closed rather than replacing it; inspect it and use `RemoveTask` only after confirming it belongs to this orchestrator.
2. For `AwaitingReboot`, determine whether the required reboot occurred. If `NoReboot` is enabled, perform the approved external reboot and allow the startup task to resume.
3. For `Failed`, preserve `State\state.json`, both logs, and the selected installer metadata for support evidence. If the error reports failed task cleanup, treat the fixed task name as potentially residual: inspect its exact action/principal/triggers and disable or remove it before allowing another automated start.
4. To prevent future automated runs without deleting evidence, use:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action RemoveTask -ConfigPath .\vda-update.config.psd1
   ```

5. Repair the root cause (such as an invalid installer, signature failure, unsupported command-line switch, remaining pending reboot, or unavailable service) before initiating a fresh `Start`.
6. A fresh `Start` creates a new run state and stages a new payload. Do not delete historical evidence until the change record is complete.

## 6. Change-management recommendations

- Test version detection and Citrix options on a pilot ring before broad rollout.
- Schedule user communication and confirm application/session impact for Remote PC workloads.
- Record installer source, version, hash, configuration revision, endpoint list, start time, reboot policy, and completion/failure evidence.
- Keep the local production configuration outside source control. Do not place credentials in the configuration file.

## 7. Limitations

The script cannot determine whether every custom Citrix option is correct for your environment, guarantee rollback of an interrupted VDA upgrade, or replace vendor support. It does not download installers. It assumes a supported Windows 10/11 single-session VDA installer and Windows Scheduled Tasks are available. Publisher-name checks validate the signing identity and trusted Authenticode chain but are not certificate-thumbprint pinning; retain your independently approved installer hash in change records.

## 8. Source provenance

The public orchestrator was extracted and generalized from the repository owner's `Citrix/VDA-Update/VDA-Update-Orchestrator-v2.ps1` in `flathack/MyScripts` at commit `0a1132e63eea4964a97be15b910646e8822b272e`; that original file's SHA-256 was `45297974198d37b31077675f798bafb85615363096766df86c0e8b893f8d118c`. Private deployment defaults were removed before publication.
