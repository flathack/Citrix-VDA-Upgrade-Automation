# Citrix VDA Upgrade Orchestrator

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
3. Review the [administrator runbook](docs/ADMINISTRATOR-GUIDE.md), especially its pilot, failure-handling, and recovery-limit guidance.
4. In an elevated **Windows PowerShell 5.1** session, start the orchestrator:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Start -ConfigPath .\vda-update.config.psd1
   ```

5. Query current state and recent logs:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Status -ConfigPath .\vda-update.config.psd1
   ```

The initial start first establishes and verifies the protected `C:\ProgramData\Citrix-VDA-Update` boundary for `SYSTEM` and local Administrators. Before trusting this predictable namespace, it acquires a retained no-follow directory handle with read-only sharing; a conflicting pre-existing write/delete capability fails closed. The `Logs`, `State`, `Task`, `Handoff`, `Bootstrap`, and `Payload` child namespaces receive the same acquire-before-trust treatment. That exact root guard remains alive through scheduled-task registration/start or a 32-bit caller's Sysnative handoff. The orchestrator then validates and stages the payload. The task script is regenerated from the script block already parsed by PowerShell, and the task configuration is regenerated from the already validated in-memory schema; mutable source paths are not reopened for the SYSTEM handoff. The staged bytes, reparse ancestry, and effective ACLs are verified before privileged use.

Cached Citrix uninstall/resume launchers are used only from fixed Citrix cache roots after acquire-before-trust directory-chain checks, regular-file, no-reparse, ACL/owner, Authenticode, and exact-publisher checks. A retained read lock keeps the exact signed launcher bytes immutable until its process exits. An untrusted cache candidate is ignored; the staged and independently validated payload remains the uninstall fallback.

## Actions

| Action | Effect |
|---|---|
| `Start` | Validates and stages the installer, writes initial state, creates the `SYSTEM` task, and starts it. It fails rather than replacing an existing task with the protected task name. A post-registration start error invokes the same protected disable/stop/unregister cleanup as a failed child handoff. |
| `Run` | Runs one state-machine iteration. Intended for the scheduled task, not routine interactive use. |
| `Status` | Prints the persisted state and the final 30 technical log lines. |
| `RemoveTask` | Removes the scheduled task; it does not delete state, logs, or staged installer data. |

## Runtime evidence

By default, evidence is under `C:\ProgramData\Citrix-VDA-Update`:

- `State\state.json` — phase, attempts, reboot count, selected installer, and final error/success information. State replacement occurs atomically inside its dedicated protected child namespace; reads use a strict schema, type/range checks, and canonical payload containment, so malformed or unexpected state fails closed.
- `Logs\VDA-Update-Orchestrator.log` — chronological technical log.
- `Logs\Citrix-VDA-Update-Bootstrap.log` — early process/bitness/entry diagnostics.
- `Payload\...` — per-run staged installer copy protected by the runtime-directory ACL.
- `Task\VDA-Update-Orchestrator.ps1` and `Task\vda-update.config.psd1` — protected, byte-verified artifacts regenerated from the parsed script and validated configuration. A retained `Task` namespace guard binds their creation through task registration, process start, and the SYSTEM child's confirmed takeover. If task start fails or that takeover is not confirmed, the script attempts disable/stop/unregister and verifies absence while the guard is held. Verified cleanup releases the guard normally; a cleanup failure is surfaced as a hard error and can leave a residual task requiring the administrator recovery procedure below rather than being reported as safe removal.
- `Bootstrap\<random-run-id>\...` — temporary, protected script and configuration artifacts used only for a 32-bit-to-64-bit Sysnative relaunch. Retained guards freeze both the `Bootstrap` parent and the random run directory until the 64-bit child exits; the run directory is then removed.

Set `AdminStatusDirectory` only if you deliberately need an additional compact status file, and only to `C:\ProgramData\Citrix-VDA-Update\AdminStatus`. Other output paths are rejected so that `SYSTEM` never writes status data to an arbitrary destination.

## Configuration and privacy

The repository includes `vda-update.config.example.psd1` only. The actual `vda-update.config.psd1` is intentionally excluded by `.gitignore`; it may contain internal controller names or operational paths. Never commit installer binaries, state files, logs, credentials, or production configuration.

Configuration is read once through a retained no-follow handle (64 KiB maximum) and parsed only as one literal PowerShell hashtable. Numeric values require exact integer types: operation/reboot limits are `1..10`, `ProcessTimeoutMinutes` is `1..720`, and `RebootDelaySeconds` is `0..3600`. Numeric strings, Booleans, floating-point values, type casts, interpolated strings, parenthesized or computed expressions, unknown keys, and signature-bypass options fail closed.

## Source provenance

This project was extracted and generalized from the repository owner's `Citrix/VDA-Update/VDA-Update-Orchestrator-v2.ps1` in `flathack/MyScripts` at source commit `0a1132e63eea4964a97be15b910646e8822b272e`. The original source file had SHA-256 `45297974198d37b31077675f798bafb85615363096766df86c0e8b893f8d118c`. Site-specific defaults and deployment values were removed; the public version adds the neutral configuration boundary, documentation, tests, and privileged-path hardening described here.

## Testing

The portable parser/policy suite runs in PowerShell 7 or Windows PowerShell 5.1 and does not invoke a VDA installer:

```powershell
pwsh -NoProfile -File .\tests\VDA-Update-Orchestrator.Tests.ps1
```

Run the Windows integration suite only on a disposable test VM from an elevated Windows PowerShell 5.1 session. The explicit opt-in prevents accidental fixture/ACL changes on a production VDA. It verifies real ACLs, Authenticode rejection, runtime-root rename blocking and pre-opened-capability refusal, direct-child sharing violations versus nested atomic replacement, the nonce-bound SYSTEM guard handoff, injected post-registration start failure, fail-closed timeout process termination, terminal-task disable verification, same-boot reboot idempotence, whole-tree retained-handle acquisition (including proof that acquisition conflicts are detected before the first deletion), path-identity swaps, reparse-point rejection, and registered scheduled-task definitions:

```powershell
$env:VDA_SECURITY_TEST_VM = '1'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Windows-Security.Tests.ps1
```

The optional fixed-path PVS end-to-end fixture is destructive and refuses to run if `C:\ProgramData\Citrix\PvsAgent` already exists. Use it only on a disposable test VM by setting `VDA_RUN_DESTRUCTIVE_PVS_TEST=1`.

See [docs/ADMINISTRATOR-GUIDE.md](docs/ADMINISTRATOR-GUIDE.md) for the operational sequence, safeguards, troubleshooting, and recovery guidance.

## License and trademarks

Released under the [MIT License](LICENSE). Citrix, Citrix Virtual Apps and Desktops, and related marks are trademarks of their respective owners. This project is independent and is not affiliated with, endorsed by, or supported by Citrix or Cloud Software Group.

## Deutschsprachige Referenz

Dieses Projekt wird ab diesem Commit mit einer vollständigen deutschsprachigen Readme-Sektion ausgeliefert. Sämtliche Abschnitte (Highlights, Voraussetzungen, Schnellstart, Aktionen, Laufzeit-Nachweise, Konfiguration und Datenschutz, Quellherkunft, Tests, Lizenz und Marken) liegen unter dem oben verlinkten `README.md` zusätzlich auf Deutsch vor. Funktionsbezeichnungen in der englischen Sektion bleiben unverändert; die deutsche Sektion referenziert die identischen Code-Pfade, Konfigurationsschlüssel und Befehlszeilenoptionen, so dass die sprachliche Navigation keinen Kompromiss bei den Bezeichnern eingeht.

## Deutsche README-Sektion

Ein neustartfester PowerShell-Orchestrator für Upgrades von Citrix Virtual Delivery Agents (VDAs) unter Windows. Er validiert und staget einen Citrix-signierten Installer, entfernt einen älteren VDA, räumt ausschließlich das explizit geschützte `PvsAgent`-Restverzeichnis auf, setzt nach erforderlichen Neustarts als `SYSTEM` fort und verifiziert sowohl den installierten VDA als auch den Citrix Desktop Service (`BrokerAgent`).

> **Wichtig:** Dies ist Infrastruktur-Automatisierung, kein Citrix-Produkt. Vor jedem breiteren Einsatz auf repräsentativen Pilotmaschinen testen. Das Tool kann einen VDA deinstallieren, Prozesse und Dienste innerhalb des geschützten PvsAgent-Verzeichnisses stoppen und Neustarts planen.

### Merkmale

- **Sicheres Neustartverhalten:** Persistenter Zustandsautomat plus geplante `SYSTEM`-Aufgabe setzt den Lauf nach Neustarts fort.
- **Preflight vor der Störung:** Der gewählte VDA-Installer wird validiert und in das Zustandsverzeichnis kopiert, bevor die Deinstallation des vorhandenen VDA beginnt.
- **Signaturprüfung:** Jede gestagete oder zwischengespeicherte ausführbare Datei muss eine gültige Authenticode-Signatur mit exaktem Publisher-Namen `Citrix Systems, Inc.` oder `Cloud Software Group, Inc.` aufweisen. Diese Prüfung kann nicht per Konfiguration deaktiviert werden.
- **Begrenzte Wiederholungen:** Deinstallation, Cleanup, Installation und Neustart-Limits führen kontrolliert in einen diagnostizierbaren `Failed`-Zustand.
- **Erhalt von Komponenten:** Gemeinsame Citrix-Verzeichnisse wie `C:\Program Files\Citrix` werden **nicht** rekursiv entfernt; nur `C:\ProgramData\Citrix\PvsAgent` ist für das geschützte Cleanup zugelassen.
- **Keine organisationsspezifischen Daten:** Controller und Installationsparameter werden über eine lokale Konfigurationsdatei versorgt, die per `.gitignore` ausgeschlossen ist. SYSTEM-Aufgabenname und Laufzeit-Wurzel sind bewusst feste Sicherheitsgrenzen.

### Voraussetzungen

- **Windows 10/11 mit Windows PowerShell 5.1** für Single-Session-Workstation- oder Remote-PC-VDA-Deployments, die vom gewählten Citrix-Release unterstützt werden. Windows Server und Multi-Session-VDA-Deployments werden von diesem Projekt nicht unterstützt.
- Lokale Administratorrechte zum Starten oder Entfernen der geplanten Aufgabe. Laufzeit-Ausführungen laufen als `SYSTEM`.
- Ein unterstützter Citrix-VDA-Installer (`VDAWorkstationSetup*.exe`, `VDAWorkstationCoreSetup*.exe`, `VDASingleSessionCoreSetup*.exe` oder `XenDesktopVdaSetup.exe`).
- Ein freigegebenes Wartungsfenster: Der Ablauf kann mehrere Neustarts planen.
- Citrix-Installationsparameter, die für Ihr Deployment-Modell und -Release verifiziert sind. Aktuelle Citrix-Produktdokumentation zu unterstützten Kommandozeilenoptionen konsultieren.

### Schnellstart

1. Citrix-signierten VDA-Installer herunterladen und in einem lokalen Staging-Ordner ablegen, z. B. `C:\VDA-Installer`.
2. Öffentliche Vorlage kopieren und **nur die lokale Kopie** anpassen:

   ```powershell
   Copy-Item .\vda-update.config.example.psd1 .\vda-update.config.psd1
   notepad .\vda-update.config.psd1
   ```

   `InstallerDirectory` setzen und `InstallArguments` prüfen. Standortspezifische Optionen wie `/controllers` nur in dieser ignorierten lokalen Datei ergänzen.
3. [Administrator-Runbook](docs/ADMINISTRATOR-GUIDE.md) lesen, insbesondere dessen Pilot-, Fehlerbehandlungs- und Wiederherstellungs-Hinweise.
4. In einer erhöhten **Windows PowerShell 5.1**-Sitzung den Orchestrator starten:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Start -ConfigPath .\vda-update.config.psd1
   ```

5. Aktuellen Zustand und letzte Logzeilen abfragen:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Status -ConfigPath .\vda-update.config.psd1
   ```

Der erste Start richtet die geschützte Grenze `C:\ProgramData\Citrix-VDA-Update` für `SYSTEM` und lokale Administratoren ein und verifiziert sie. Vor dem Vertrauen in diesen vorhersagbaren Namespace wird ein retained No-Follow-Verzeichnis-Handle mit Read-Only-Sharing aufgenommen; eine kollidierende vorab geöffnete Schreib-/Lösch-Capability bricht fail-closed ab. Die Kindnamespaces `Logs`, `State`, `Task`, `Handoff`, `Bootstrap` und `Payload` erhalten dieselbe Acquire-Before-Trust-Behandlung. Dieser exakte Root-Guard bleibt über die Aufgabenregistrierung/-start hinweg oder bis zum Sysnative-Handoff eines 32-Bit-Aufrufers aktiv. Der Orchestrator validiert und staget anschließend den Payload. Das Aufgabenskript wird aus dem bereits von PowerShell geparsten Skriptblock regeneriert; die Aufgabenkonfiguration wird aus dem bereits validierten In-Memory-Schema regeneriert; die veränderlichen Quellpfade werden für den SYSTEM-Handoff nicht erneut geöffnet. Die gestageten Bytes, die Reparse-Vorfahren und die wirksamen ACLs werden vor privilegiertem Zugriff verifiziert.

Zwischengespeicherte Citrix-Deinstallations-/Resume-Launcher werden nur aus festen Citrix-Cache-Wurzeln verwendet, nach Acquire-Before-Trust-Verzeichniskettenprüfungen, Regular-File/No-Reparse-, ACL/Owner-, Authenticode- und Exakter-Publisher-Prüfungen. Ein retained Read-Lock hält die signierten Launcher-Bytes unveränderlich, bis der zugehörige Prozess endet. Ein nicht vertrauenswürdiger Cache-Kandidat wird ignoriert; der gestagete und unabhängig validierte Payload bleibt der Deinstallations-Fallback.

### Aktionen

| Aktion | Wirkung |
|---|---|
| `Start` | Validiert und staget den Installer, schreibt den Anfangszustand, erstellt die `SYSTEM`-Aufgabe und startet sie. Sie verweigert das Ersetzen einer bestehenden Aufgabe mit dem geschützten Aufgabennamen. Ein Post-Registration-Startfehler löst dieselbe geschützte Disable/Stop/Unregister-Bereinigung wie ein fehlgeschlagener Kind-Handoff aus. |
| `Run` | Führt einen Zustandsmaschinen-Durchlauf aus. Für die geplante Aufgabe, nicht für den routinemäßigen interaktiven Gebrauch. |
| `Status` | Gibt den persistierten Zustand und die letzten 30 technischen Logzeilen aus. |
| `RemoveTask` | Entfernt die geplante Aufgabe; löscht weder Zustand, Logs noch gestagete Installer-Daten. |

### Laufzeit-Nachweise

Standardmäßig unter `C:\ProgramData\Citrix-VDA-Update`:

- `State\state.json` — Phase, Versuche, Neustartzähler, gewählter Installer, abschließende Fehler-/Erfolgsinformationen. Das Ersetzen des Zustands erfolgt atomar innerhalb seines dedizierten geschützten Kind-Namespace; Lesevorgänge verwenden ein striktes Schema, Typ-/Bereichsprüfungen und kanonische Payload-Eindämmung, sodass fehlerhafte oder unerwartete Zustände fail-closed abgewiesen werden.
- `Logs\VDA-Update-Orchestrator.log` — chronologisches technisches Log.
- `Logs\Citrix-VDA-Update-Bootstrap.log` — frühe Prozess-/Bitness-/Einstiegs-Diagnose.
- `Payload\...` — pro Lauf gestagete Installer-Kopie, geschützt durch die Laufzeit-Verzeichnis-ACL.
- `Task\VDA-Update-Orchestrator.ps1` und `Task\vda-update.config.psd1` — geschützte, byte-verifizierte Artefakte, regeneriert aus dem geparsten Skript und der validierten Konfiguration. Ein retained `Task`-Namespace-Guard bindet deren Erstellung über Aufgabenregistrierung, Prozessstart und bestätigte Übernahme durch das SYSTEM-Kind. Schlägt der Aufgabenstart fehl oder wird die Übernahme nicht bestätigt, versucht das Skript Disable/Stop/Unregister und verifiziert die Abwesenheit, während der Guard gehalten wird. Verifiziertes Cleanup gibt den Guard normal frei; ein Cleanup-Fehler wird als harter Fehler gemeldet und kann eine Restaufgabe hinterlassen, die das Administrator-Wiederherstellungsverfahren weiter unten erfordert, statt sie als sichere Entfernung zu melden.
- `Bootstrap\<random-run-id>\...` — temporäre, geschützte Skript- und Konfigurations-Artefakte, nur für 32-Bit-zu-64-Bit-Sysnative-Neustart. Retained Guards frieren sowohl den `Bootstrap`-Eltern als auch das zufällige Laufverzeichnis ein, bis das 64-Bit-Kind endet; das Laufverzeichnis wird anschließend entfernt.

`AdminStatusDirectory` nur setzen, wenn eine zusätzliche kompakte Statusdatei gewollt ist, und ausschließlich auf `C:\ProgramData\Citrix-VDA-Update\AdminStatus`. Andere Ausgabepfade werden abgewiesen, damit `SYSTEM` nie Statusdaten an ein beliebiges Ziel schreibt.

### Konfiguration und Datenschutz

Das Repository enthält ausschließlich `vda-update.config.example.psd1`. Die tatsächliche `vda-update.config.psd1` ist per `.gitignore` absichtlich ausgeschlossen; sie kann interne Controller-Namen oder operative Pfade enthalten. Niemals Installer-Binaries, Zustandsdateien, Logs, Anmeldedaten oder Produktionskonfiguration einchecken. Der Orchestrator versendet **keine** Telemetrie, führt **keine** externen Aktualisierungsprüfungen durch und scannt **keine** Credentials; das Skript arbeitet ausschließlich lokal mit dem angegebenen Konfigurations- und Installer-Pfad.

Die Konfiguration wird einmalig über einen retained No-Follow-Handle (maximal 64 KiB) gelesen und ausschließlich als ein literales PowerShell-Hashtable geparst. Numerische Werte erfordern exakte Integer-Typen: Operations-/Neustart-Limits sind `1..10`, `ProcessTimeoutMinutes` ist `1..720`, `RebootDelaySeconds` ist `0..3600`. Numerische Zeichenketten, Booleans, Fließkommawerte, Typumwandlungen, interpolierte Zeichenketten, geklammerte oder berechnete Ausdrücke, unbekannte Schlüssel und Signatur-Bypass-Optionen werden fail-closed abgewiesen.

### Quellherkunft

Dieses Projekt wurde aus `Citrix/VDA-Update/VDA-Update-Orchestrator-v2.ps1` des Repository-Besitzers in `flathack/MyScripts` extrahiert und generalisiert, Quell-Commit `0a1132e63eea4964a97be15b910646e8822b272e`. Die ursprüngliche Quelldatei hatte den SHA-256 `45297974198d37b31077675f798bafb85615363096766df86c0e8b893f8d118c`. Standortspezifische Vorgaben und Deployment-Werte wurden entfernt; die öffentliche Version ergänzt die neutrale Konfigurationsgrenze, Dokumentation, Tests und Härtung privilegierter Pfade, die hier beschrieben werden.

### Tests

Die portable Parser/Policy-Suite läuft in PowerShell 7 oder Windows PowerShell 5.1 und ruft keinen VDA-Installer auf:

```powershell
pwsh -NoProfile -File .\tests\VDA-Update-Orchestrator.Tests.ps1
```

Die Windows-Integrationssuite nur auf einer entsorgbaren Test-VM aus einer erhöhten Windows-PowerShell-5.1-Sitzung ausführen. Das explizite Opt-in verhindert versehentliche Fixture-/ACL-Änderungen auf einem Produktions-VDA. Sie verifiziert reale ACLs, Authenticode-Ablehnung, Runtime-Root-Rename-Blockierung und Pre-Opened-Capability-Ablehnung, Direct-Child-Sharing-Violations vs. nested atomaren Ersatz, den Nonce-gebundenen SYSTEM-Guard-Handoff, injizierten Post-Registration-Startfehler, fail-closed Timeout-Prozessbeendigung, Terminal-Task-Disable-Verifizierung, Same-Boot-Reboot-Idempotenz, Whole-Tree-Retained-Handle-Akquisition (einschließlich Beweis, dass Akquise-Konflikte vor der ersten Löschung erkannt werden), Pfad-Identität-Swaps, Reparse-Point-Ablehnung und registrierte Scheduled-Task-Definitionen:

```powershell
$env:VDA_SECURITY_TEST_VM = ''1''
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Windows-Security.Tests.ps1
```

Die optionale Fixed-Path-PVS-End-to-End-Fixture ist destruktiv und verweigert die Ausführung, wenn `C:\ProgramData\Citrix\PvsAgent` bereits existiert. Nur auf einer entsorgbaren Test-VM durch Setzen von `VDA_RUN_DESTRUCTIVE_PVS_TEST=1` verwenden.

Siehe [docs/ADMINISTRATOR-GUIDE.md](docs/ADMINISTRATOR-GUIDE.md) für die Operationsfolge, Schutzmaßnahmen, Fehlersuche und Wiederherstellungs-Hinweise.

### Lizenz und Marken

Veröffentlicht unter der [MIT-Lizenz](LICENSE). Citrix, Citrix Virtual Apps and Desktops und verwandte Marken sind Marken der jeweiligen Inhaber. Dieses Projekt ist unabhängig und wird nicht von Citrix oder Cloud Software Group unterstützt, gefördert oder empfohlen.