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

Das Repository enthält ausschließlich `vda-update.config.example.psd1`. Die tatsächliche `vda-update.config.psd1` ist per `.gitignore` absichtlich ausgeschlossen; sie kann interne Controller-Namen oder operative Pfade enthalten. Niemals Installer-Binaries, Zustandsdateien, Logs, Anmeldedaten oder Produktionskonfiguration einchecken. Der Orchestrator versendet **keine** Telemetrie, führt **keine** externen Aktualisierungsprüfungen durch und scannt **keine** Credentials; das Skript arbeitet ausschließlich lokal mit dem angegebenen Konfigurations- und Installer-Pfad.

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

## Deutschsprachiger Runbook-Auszug

Dieses Runbook steht ab diesem Commit zusätzlich auf Deutsch zur Verfügung. Die folgenden Abschnitte decken Entscheidung, Vorab-Checkliste, Konfigurationsreferenz, Deployment und Monitoring, Fehlerbehebung und Wiederherstellung, Änderungsmanagement-Empfehlungen, Einschränkungen und Quellherkunft ab. Code-Pfade, Konfigurationsschlüssel und Befehlszeilenoptionen sind identisch zur englischen Sektion. Funktional werden sie nicht verändert.

## 1. Einsatzentscheidung

Den Orchestrator ausschließlich für Windows 10/11 Single-Session-Workstation- oder Remote-PC-VDA-Upgrades verwenden, wenn ein automatisierter lokaler VDA-Deinstall/-Reinstall angemessen ist und das gewählte Citrix-Release dieses Betriebssystem unterstützt. Dieses Projekt erhebt keinen Anspruch auf Unterstützung für Windows Server oder Multi-Session-VDA-Deployments. **Nicht** als ungeprüften Ersatz für Citrix-Vorgaben, Change Management, Image Management oder Deployment-Werkzeuge einsetzen.

Das Skript ist absichtlich konservativ in zwei zentralen Punkten:

- es entfernt keine freigegebenen Citrix-Produktverzeichnisse rekursiv;
- es entfernt ausschließlich `C:\ProgramData\Citrix\PvsAgent`; es lehnt Reparse-Points und unsichere Vorfahren ab und akquiriert retained No-Follow-Handles für den gesamten Baum ohne Write-/Delete-Sharing, bevor die erste Löschung erfolgt. Ein vorab geöffnetes veränderliches Handle an irgendeiner Stelle bricht die Löschung ab; andernfalls werden ACL-Schutz und Delete-On-Close auf diese exakten retained Identitäten angewendet.

Wenn die Umgebung Cleanup außerhalb dieses Pfads erfordert, halten Sie an und entwerfen Sie eine separate, geprüfte Vorgehensweise. `PvsAgentDirectory` nicht erweitern in der Erwartung, dass der Cleanup-Code folgt: Die harte Sicherheitsgrenze bleibt exakt das Citrix-PvsAgent-Verzeichnis.

## 2. Vorab-Checkliste

Vor `Start`:

1. VDA-Installer aus einer freigegebenen Citrix/Cloud Software Group Quelle beziehen.
2. Hash über die eigene Softwareverteilungs-Pipeline verifizieren und den Freigabenachweis aufbewahren.
3. Nur die vorgesehenen Installer in das konfigurierte `InstallerDirectory` legen. Der Orchestrator wählt die höchste erkennbare Release/Version, also veraltete Kandidaten entfernen, um Eindeutigkeit zu gewährleisten.
4. `vda-update.config.example.psd1` nach `vda-update.config.psd1` kopieren und Staging-Verzeichnis sowie VDA-Argumente setzen. Das feste Zustandsverzeichnis und den Aufgabennamen nicht ändern.
5. Sicherstellen, dass der Installer eine gültige Authenticode-Signatur des erwarteten Citrix/Cloud Software Group Publishers besitzt. Signaturprüfung ist Pflicht und hat keinen Konfigurations-Bypass.
6. Erforderliche Citrix-Kommandozeilenoptionen gegen aktuelle Herstellerdokumentation verifizieren. Insbesondere Controller-Adressen und Eignung des Installers für das VDA-Delivery-Modell prüfen.
7. Sicherstellen, dass das Wartungsfenster und ein unterstützter Neustart-Pfad freigegeben sind.
8. Erst auf repräsentativen Maschinen pilotieren: gleiches OS, VDA-Generation, Konnektivität, Richtlinien und installierte Citrix-Komponenten.
9. Sicherstellen, dass Endpunkt-Administratoren auf `C:\ProgramData\Citrix-VDA-Update` für die Wiederherstellung zugreifen können. Den Pfad nicht mit schwachen Berechtigungen vorab anlegen und keine Junctions/Symlinks im Pfad platzieren.

## 3. Konfigurationsreferenz

| Schlüssel | Zweck | Produktionshinweise |
|---|---|---|
| `InstallerDirectory` | Lokales Verzeichnis mit VDA-Installer-Binaries. | Lokal verfügbaren, zugriffskontrollierten Staging-Pfad verwenden. |
| `InstallArguments` | Citrix-VDA-Kommandozeilenoptionen. | Mit der Vorlage beginnen und nur dokumentierte, getestete deployment-spezifische Schalter ergänzen. Das Skript ergänzt exakte `/quiet`-, `/noreboot`- und `/noresume`-Token, falls sie fehlen; es interpretiert oder entfernt keine konkurrierenden herstellerspezifischen Optionen. Administratoren müssen die resultierende Semantik verifizieren. |
| `StateDirectory` | Zustand, Logs, gestageter Installer und Aufgabenkopien. | **Fest** auf `C:\ProgramData\Citrix-VDA-Update`. Das Skript lehnt andere Pfade und Reparse-Points ab, härt und verifiziert die Wurzel sowie die Kindnamespaces `State`, `Task`, `Logs`, `Handoff`, `Bootstrap` und `Payload`, und behält den Root-Guard bis zur bestätigten Aufgaben- oder Sysnative-Kind-Übergabe. Ein kollidierendes vorab geöffnetes veränderliches Handle bricht die Ausführung ab. |
| `TaskName` | Aufgabenname. | **Fest** auf `Citrix VDA Update Orchestrator`, um das Ersetzen einer unrelated Aufgabe zu vermeiden. |
| `AdminStatusDirectory` | Optionaler Pfad für eine kompakte Statusmeldung. | Leer lassen oder nur den geschützten Kindpfad `C:\ProgramData\Citrix-VDA-Update\AdminStatus` verwenden. Andere Ziele werden abgewiesen. |
| `AdminStatusLogName` | Blattdateiname für die optionale kompakte Statusmeldung. | Muss ein nicht leerer Dateiname ohne Verzeichniskomponenten sein. |
| `PvsAgentDirectory` | PVS-Restpfad. | Nicht auf einen breiteren Pfad ändern; Cleanup bleibt auf den Citrix-PvsAgent-Ort beschränkt. |
| `Max*Attempts`, `MaxReboots` | Fail-Closed Operations-Limits. | Exakter Integer im Bereich `1..10`. Limits nicht erhöhen, um einen Fehler zu unterdrücken; Ursache zuerst diagnostizieren. |
| `ProcessTimeoutMinutes` | Pro-Prozess-Deadline. | Exakter Integer im Bereich `1..720`; aus Pilot-Laufzeit und Wartungsfenster ableiten. |
| `RebootDelaySeconds` | Verzögerung vor angefordertem Neustart. | Exakter Integer im Bereich `0..3600`; ausreichend Zeit zur Nutzerbenachrichtigung einplanen. |
| `NoReboot` | Zeichnet einen Neustartbedarf auf, ohne ihn zu planen. | Nur verwenden, wenn ein externer, getesteter Neustart-Controller den Ablauf fortsetzt. |

Die externe Konfiguration ist auf 64 KiB begrenzt, wird einmalig über einen retained No-Follow-Handle geöffnet und aus den exakten Bytes als ein literales PowerShell-Hashtable geparst. Unbekannte Schlüssel, Typumwandlungen, interpolierte Zeichenketten, geklammerte oder berechnete Ausdrücke, coercive oder außerhalb des Bereichs liegende numerische Werte und nicht-boolesche Boolean-Optionen werden abgewiesen. Die geschützte SYSTEM-Konfiguration wird aus den validierten In-Memory-Werten regeneriert statt aus einem veränderlichen Quellpfad kopiert, und sie kann die Signaturprüfung nicht deaktivieren. Veränderlicher Zustand und privilegierte Artefakte liegen unter dedizierten geschützten Kindnamespaces, weil der retained Root-Guard Rename/Delete auf direkten Wurzelkindern absichtlich blockiert. Nach der Entfernung veralteter Aufgaben-Artefakte bindet ein separater retained `Task`-Namespace-Guard die Erstellung und Byte-Verifikation des neuen Skripts/der neuen Konfiguration durch Registrierung, Prozessstart und bestätigte Kind-Übernahme. Für einen 32-Bit-Deployment-Agent wird der geschützte `Bootstrap`-Eltern eingefroren, bevor ein zufälliges Laufverzeichnis erstellt wird; die retained Eltern- und Laufverzeichnis-Guards binden die regenerierten Artefakte, bis das 64-Bit-Sysnative-PowerShell-Kind endet. Für den asynchronen Scheduled-Task-Start behält der Eltern den Runtime-Root-Guard, bis ein Nonce-gebundenes Acknowledgement beweist, dass das SYSTEM-Kind dieselbe Root-Identität hält. Ein Post-Registration-Startfehler oder ein fehlendes/ungültiges Acknowledgement löst Disable/Stop/Unregister und Abwesenheitsverifikation aus, während der Guard gehalten wird. Erfolgreich verifizierte Bereinigung erlaubt normale Freigabe; jeder Cleanup-Fehler wird gemeldet und kann eine Restaufgabe hinterlassen, die wie in Abschnitt 5 beschrieben behandelt werden muss.

Zwischengespeicherte Deinstallations-/Resume-Launcher sind ausführbare Eingaben. Der Orchestrator akzeptiert sie nur unterhalb fester Citrix-Cache-Wurzeln nach einer No-Follow-Acquire-Before-Trust-Verzeichnisketten-Sonde, geschützten Ownership-/ACL-Prüfungen, Reparse-Ablehnung, einer gültigen Authenticode-Kette und einem exakten Citrix- oder Cloud Software Group-Publisher-Namen. Die exakte validierte Datei bleibt während der Launcher-Laufzeit read-locked. Unzulässige Kandidaten werden ignoriert und protokolliert.

## 4. Deployment und Monitoring

Start in einer erhöhten Windows PowerShell 5.1-Sitzung:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Start -ConfigPath .\vda-update.config.psd1
```

Fortschritt ohne neue Aufgabe beobachten:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action Status -ConfigPath .\vda-update.config.psd1
```

`State\state.json` als maßgeblichen Status nur innerhalb des geschützten Laufzeitverzeichnisses interpretieren. Der Leser weist unbekannte/fehlende Schlüssel, ungültige Typen oder Bereiche, nicht unterstützte Phasen, zu großen JSON-Inhalt, Reparse-Point-Dateien und Installer-Pfade außerhalb der kanonischen Payload-Wurzel ab:

- `Detect`, `Uninstall`, `PostUninstall`, `CleanupPvsAgent`, `Install`, `ResumeInstall` und `Verify` sind aktive Phasen.
- `AwaitingReboot` bedeutet, dass der Zustand vor einem Neustart persistiert wurde; die geplante Aufgabe wird nach dem nächsten Boot fortgesetzt. Wiederholte Trigger auf demselben Boot liefern das vorhandene Pending-Reboot-Ergebnis ohne Abbruch/Neuberechnung des Shutdowns und ohne Erhöhung von `RebootCount`.
- `Completed` bedeutet, dass Versionsvergleich und `BrokerAgent`-Verifikation erfolgreich waren; die Task-Disable-Operation wurde ausgeführt und aus dem Task-Scheduler re-gelesen, bevor die Erfolgsmeldung zurückgegeben wurde.
- `Failed` bedeutet, dass eine Grenze erreicht wurde oder ein nicht behebbarer Fehler aufgetreten ist und menschliche Diagnose erfordert. Task-Lookup/Ownership/Disable-Fehler werden gemeldet, statt stillschweigend als erfolgreiches Disable deklariert zu werden.

## 5. Fehlerbehandlung und Wiederherstellung

1. `Start` nicht wiederholt gegen einen aktiven Endpunkt ausführen. Zuerst `State\state.json` und `Logs\VDA-Update-Orchestrator.log` prüfen. Existiert der feste Aufgabenname bereits, bricht das Skript fail-closed ab; die Aufgabe prüfen und `RemoveTask` erst verwenden, nachdem bestätigt ist, dass sie zu diesem Orchestrator gehört.
2. Für `AwaitingReboot` prüfen, ob der erforderliche Neustart bereits erfolgt ist. Bei aktiviertem `NoReboot` den freigegebenen externen Neustart ausführen und der Startaufgabe erlauben, fortzufahren.
3. Für `Failed`: `State\state.json`, beide Logs und die ausgewählten Installer-Metadaten als Support-Evidence aufbewahren. Wird ein fehlgeschlagenes Task-Cleanup gemeldet, den festen Aufgabennamen als potenziell restlich behandeln: exakte Aktion, Prinzipal und Trigger prüfen und deaktivieren oder entfernen, bevor ein weiterer automatisierter Start zugelassen wird.
4. Um künftige automatisierte Läufe zu verhindern, ohne Evidence zu löschen:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\VDA-Update-Orchestrator.ps1 -Action RemoveTask -ConfigPath .\vda-update.config.psd1
   ```

5. Vor einem neuen `Start` die Ursache beheben (ungültiger Installer, Signaturfehler, nicht unterstützter Schalter, ausstehender Neustart, nicht verfügbarer Dienst).
6. Ein neuer `Start` erzeugt einen neuen Laufzustand und ein neues Payload. Historische Evidence erst löschen, wenn der Änderungsdatensatz vollständig ist.

## 6. Änderungsmanagement-Empfehlungen

- Versionserkennung und Citrix-Optionen auf einem Pilotring vor dem Rollout testen.
- Nutzerkommunikation planen und Auswirkungen auf Anwendungen/Sitzungen für Remote-PC-Workloads bestätigen.
- Installer-Quelle, Version, Hash, Konfigurations-Revision, Endpunktliste, Startzeit, Reboot-Richtlinie und Abschluss-/Fehler-Evidence aufzeichnen.
- Die lokale Produktionskonfiguration außerhalb der Quellcodeverwaltung halten. Keine Anmeldedaten in die Konfigurationsdatei schreiben.

## 7. Einschränkungen

Das Skript kann nicht feststellen, ob jede benutzerdefinierte Citrix-Option für die eigene Umgebung korrekt ist, ein unterbrochenes VDA-Upgrade zurücksetzen oder den Hersteller-Support ersetzen. Es lädt keine Installer herunter. Es setzt einen unterstützten Windows 10/11 Single-Session-VDA-Installer und Windows Scheduled Tasks voraus. Publisher-Name-Prüfungen validieren die Signier-Identität und eine vertrauenswürdige Authenticode-Kette, sind aber keine Zertifikat-Thumbprint-Pin-Verifikation; den unabhängig freigegebenen Installer-Hash im Änderungsdatensatz aufbewahren.

## 8. Quellherkunft

Der öffentliche Orchestrator wurde aus `Citrix/VDA-Update/VDA-Update-Orchestrator-v2.ps1` des Repository-Besitzers in `flathack/MyScripts` extrahiert und generalisiert, Commit `0a1132e63eea4964a97be15b910646e8822b272e`; der SHA-256 dieser Originaldatei war `45297974198d37b31077675f798bafb85615363096766df86c0e8b893f8d118c`. Private Deployment-Defaults wurden vor der Veröffentlichung entfernt.