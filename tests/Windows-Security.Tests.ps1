$ErrorActionPreference = 'Stop'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

if ($env:OS -ne 'Windows_NT') {
    throw 'Windows-Security.Tests.ps1 must run on Windows.'
}
if ($env:VDA_SECURITY_TEST_VM -ne '1') {
    throw 'Refusing to modify fixed Citrix cache/task fixtures. Run only on a disposable Windows test VM with VDA_SECURITY_TEST_VM=1.'
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repositoryRoot 'VDA-Update-Orchestrator.ps1'
$configPath = Join-Path $repositoryRoot 'vda-update.config.example.psd1'
. $scriptPath -ConfigPath $configPath

if ($null -eq ('VdaSecurityTest.MutableDirectoryHandle' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace VdaSecurityTest
{
    public static class MutableDirectoryHandle
    {
        private const uint FILE_ADD_FILE = 0x00000002;
        private const uint FILE_ADD_SUBDIRECTORY = 0x00000004;
        private const uint FILE_DELETE_CHILD = 0x00000040;
        private const uint DELETE = 0x00010000;
        private const uint FILE_SHARE_READ = 0x00000001;
        private const uint FILE_SHARE_WRITE = 0x00000002;
        private const uint FILE_SHARE_DELETE = 0x00000004;
        private const uint OPEN_EXISTING = 3;
        private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        private const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(
            string fileName,
            uint desiredAccess,
            uint shareMode,
            IntPtr securityAttributes,
            uint creationDisposition,
            uint flagsAndAttributes,
            IntPtr templateFile);

        public static SafeFileHandle Open(string path)
        {
            SafeFileHandle handle = CreateFileW(
                path,
                FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY | FILE_DELETE_CHILD | DELETE,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to open the mutable cleanup test handle.");
            }
            return handle;
        }
    }
}
'@
}

$testId = [guid]::NewGuid().ToString('N')
$trustedCacheRoot = 'C:\ProgramData\Citrix\XenDesktopSetup'
$trustedRoot = Join-Path $trustedCacheRoot "VdaSecurityTest-$testId"
$outsideRoot = Join-Path 'C:\Users\Public' "VdaSecurityTest-$testId"
$replaceableParent = Join-Path 'C:\ProgramData' "VdaReplaceableParent-$testId"
$replaceableRoot = Join-Path $replaceableParent 'AllowedRoot'
$permissionParent = Join-Path 'C:\ProgramData' "VdaPermissionParent-$testId"
$permissionRoot = Join-Path $permissionParent 'AllowedRoot'
$handleRoot = Join-Path 'C:\ProgramData' "VdaNoDeleteHandleTest-$testId"
$renamedHandleRoot = "$handleRoot-renamed"
$swapRoot = Join-Path 'C:\ProgramData' "VdaHandleSwapTest-$testId"
$movedSwapRoot = "$swapRoot-moved"
$cleanupBoundary = Join-Path 'C:\ProgramData' "VdaCleanupBoundaryTest-$testId"
$configHandleRoot = Join-Path 'C:\ProgramData' "VdaConfigHandleTest-$testId"
$runtimeRaceRoot = Join-Path 'C:\ProgramData' "VdaRuntimeRootRaceTest-$testId"
$movedRuntimeRaceRoot = "$runtimeRaceRoot-moved"
$runtimeChildScript = Join-Path ([IO.Path]::GetTempPath()) "VdaRuntimeChild-$testId.ps1"
$runtimeChildReady = Join-Path ([IO.Path]::GetTempPath()) "VdaRuntimeChild-$testId.ready"
$runtimeChildRelease = Join-Path ([IO.Path]::GetTempPath()) "VdaRuntimeChild-$testId.release"
$cleanupRoot = Join-Path $cleanupBoundary 'Tree'
$junctionBoundary = Join-Path 'C:\ProgramData' "VdaJunctionBoundaryTest-$testId"
$junctionRoot = Join-Path $junctionBoundary 'Tree'
$junctionTarget = Join-Path 'C:\ProgramData' "VdaCleanupJunctionTarget-$testId"
$ownedTaskName = "VdaOwnedTaskTest-$testId"
$lookalikeTaskName = "VdaLookalikeTaskTest-$testId"
$handoffTaskName = "VdaHandoffTaskTest-$testId"
$handoffTimeoutTaskName = "VdaHandoffTimeoutTaskTest-$testId"
$handoffStartFailureTaskName = "VdaHandoffStartFailureTaskTest-$testId"
$terminalDisableTaskName = "VdaTerminalDisableTaskTest-$testId"
$pvsPath = 'C:\ProgramData\Citrix\PvsAgent'
$pvsFixtureCreated = $false
$handoffDirectoryCreated = $false
$taskDirectoryCreated = $false
$stateDirectoryCreated = $false
$bootstrapDirectoryCreated = $false
$payloadDirectoryCreated = $false
$handoffArtifactsCreated = $false
$legacyStateTempCreated = $false
$handoffPaths = $null
$handoffSuccessNonce = ''
$handoffTimeoutNonce = ''
$pathGuard = $null
$configReadHandle = $null
$configReadStream = $null
$mutableCleanupHandle = $null
$mutablePvsAncestorHandle = $null
$mutableRuntimeHandle = $null
$runtimeChildCapabilityProbe = $null
$runtimeRootGuard = $null
$taskNamespaceGuard = $null
$runtimeChildProcess = $null
$trustedLauncherLease = $null
$unexpectedLauncherLease = $null
$mutableLauncherStream = $null
$mutableLauncherAncestor = $null
try {
    $null = New-Item -ItemType Directory -Path $trustedCacheRoot -Force
    Set-ProtectedVdaDirectoryAcl -Path $trustedCacheRoot
    $null = New-Item -ItemType Directory -Path $trustedRoot -Force
    Set-ProtectedVdaDirectoryAcl -Path $trustedRoot
    $null = New-Item -ItemType Directory -Path $outsideRoot -Force

    # Use a real Microsoft-signed Windows binary to exercise the generic
    # Authenticode path without adding a test CA to the machine trust stores.
    $signedSource = Join-Path $env:SystemRoot 'System32\notepad.exe'
    $sourceSignature = Get-AuthenticodeSignature -LiteralPath $signedSource
    Assert-True -Condition ($sourceSignature.Status -eq [Management.Automation.SignatureStatus]::Valid) -Message "Built-in Windows test binary does not have a valid signature: $($sourceSignature.Status)."
    $sourceSignerName = $sourceSignature.SignerCertificate.GetNameInfo(
        [Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
        $false
    )

    $trustedLauncher = Join-Path $trustedRoot 'XenDesktopVdaSetup.exe'
    Copy-Item -LiteralPath $signedSource -Destination $trustedLauncher -Force
    $trustedLauncherLease = Assert-VdaTrustedExecutable `
        -Path $trustedLauncher `
        -AllowedRoots @($trustedCacheRoot) `
        -AllowedSignerSimpleNames @($sourceSignerName)
    Assert-True -Condition ($trustedLauncherLease.Path -eq [IO.Path]::GetFullPath($trustedLauncher)) -Message 'Trusted signed launcher validation did not return the canonical path lease.'
    Assert-True -Condition ($null -ne $trustedLauncherLease.FileGuard -and -not $trustedLauncherLease.FileGuard.IsClosed) -Message 'Trusted launcher validation must retain the exact signed file handle.'
    $leasedLauncherMutationBlocked = $false
    try { [IO.File]::WriteAllText($trustedLauncher, 'attacker mutation while leased') }
    catch { $leasedLauncherMutationBlocked = $true }
    Assert-True -Condition $leasedLauncherMutationBlocked -Message 'The retained trusted-launcher lease must block byte mutation through process use.'
    Close-VdaTrustedExecutableLease -Lease $trustedLauncherLease
    $trustedLauncherLease = $null

    $mutableLauncherStream = [IO.File]::Open(
        $trustedLauncher,
        [IO.FileMode]::Open,
        [IO.FileAccess]::ReadWrite,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    )
    $preopenedLauncherFileRejected = $false
    try {
        $unexpectedLauncherLease = Assert-VdaTrustedExecutable `
            -Path $trustedLauncher `
            -AllowedRoots @($trustedCacheRoot) `
            -AllowedSignerSimpleNames @($sourceSignerName)
    }
    catch { $preopenedLauncherFileRejected = $_.Exception.Message -match 'retained|read handle|sharing|used by another process' }
    finally {
        if ($null -ne $unexpectedLauncherLease) {
            Close-VdaTrustedExecutableLease -Lease $unexpectedLauncherLease
            $unexpectedLauncherLease = $null
        }
        $mutableLauncherStream.Dispose()
        $mutableLauncherStream = $null
    }
    Assert-True -Condition $preopenedLauncherFileRejected -Message 'Trusted launcher validation must reject a pre-existing writable file capability.'

    $mutableLauncherAncestor = [VdaSecurityTest.MutableDirectoryHandle]::Open($trustedCacheRoot)
    $preopenedLauncherAncestorRejected = $false
    try {
        $unexpectedLauncherLease = Assert-VdaTrustedExecutable `
            -Path $trustedLauncher `
            -AllowedRoots @($trustedCacheRoot) `
            -AllowedSignerSimpleNames @($sourceSignerName)
    }
    catch { $preopenedLauncherAncestorRejected = $_.Exception.Message -match 'directory chain|freeze|sharing|used by another process' }
    finally {
        if ($null -ne $unexpectedLauncherLease) {
            Close-VdaTrustedExecutableLease -Lease $unexpectedLauncherLease
            $unexpectedLauncherLease = $null
        }
        $mutableLauncherAncestor.Dispose()
        $mutableLauncherAncestor = $null
    }
    Assert-True -Condition $preopenedLauncherAncestorRejected -Message 'Trusted launcher validation must reject a pre-existing mutable ancestor capability.'

    $wrongPublisherRejected = $false
    try { Assert-VdaTrustedCitrixExecutable -Path $trustedLauncher | Out-Null }
    catch { $wrongPublisherRejected = $_.Exception.Message -match 'publisher' }
    Assert-True -Condition $wrongPublisherRejected -Message 'A valid non-Citrix publisher must be rejected by the Citrix launcher wrapper.'

    $unsignedLauncher = Join-Path $trustedRoot 'XenDesktopRemotePCSetup.exe'
    "unsigned executable fixture" | Set-Content -LiteralPath $unsignedLauncher -Encoding UTF8
    $unsignedRejected = $false
    try {
        Assert-VdaTrustedExecutable `
            -Path $unsignedLauncher `
            -AllowedRoots @($trustedCacheRoot) `
            -AllowedSignerSimpleNames @($sourceSignerName) | Out-Null
    }
    catch { $unsignedRejected = $_.Exception.Message -match 'Authenticode' }
    Assert-True -Condition $unsignedRejected -Message 'Unsigned cached launcher must be rejected.'

    $outsideLauncher = Join-Path $outsideRoot 'XenDesktopVdaSetup.exe'
    Copy-Item -LiteralPath $signedSource -Destination $outsideLauncher -Force
    $outsideRejected = $false
    try {
        Assert-VdaTrustedExecutable `
            -Path $outsideLauncher `
            -AllowedRoots @($trustedCacheRoot) `
            -AllowedSignerSimpleNames @($sourceSignerName) | Out-Null
    }
    catch { $outsideRejected = $_.Exception.Message -match 'allowed executable roots' }
    Assert-True -Condition $outsideRejected -Message 'Signed launcher outside fixed roots must be rejected.'

    $null = New-Item -ItemType Directory -Path $replaceableRoot -Force
    Set-ProtectedVdaDirectoryAcl -Path $replaceableRoot
    $replaceableLauncher = Join-Path $replaceableRoot 'XenDesktopVdaSetup.exe'
    Copy-Item -LiteralPath $signedSource -Destination $replaceableLauncher -Force
    & "$env:SystemRoot\System32\icacls.exe" $replaceableParent /grant '*S-1-5-32-545:(DC)' /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to create replaceable-root fixture: icacls exit code $LASTEXITCODE." }
    $replaceableRootRejected = $false
    try {
        Assert-VdaTrustedExecutable `
            -Path $replaceableLauncher `
            -AllowedRoots @($replaceableRoot) `
            -AllowedSignerSimpleNames @($sourceSignerName) | Out-Null
    }
    catch { $replaceableRootRejected = $_.Exception.Message -match 'parent.*replace' }
    Assert-True -Condition $replaceableRootRejected -Message 'A signed launcher root replaceable through an untrusted parent ACL must be rejected.'

    $null = New-Item -ItemType Directory -Path $permissionRoot -Force
    Set-ProtectedVdaDirectoryAcl -Path $permissionRoot
    $permissionLauncher = Join-Path $permissionRoot 'XenDesktopVdaSetup.exe'
    Copy-Item -LiteralPath $signedSource -Destination $permissionLauncher -Force
    & "$env:SystemRoot\System32\icacls.exe" $permissionParent /grant '*S-1-5-32-545:(WDAC)' /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to create parent-permission fixture: icacls exit code $LASTEXITCODE." }
    $permissionEscalationRejected = $false
    try {
        $unexpectedLauncherLease = Assert-VdaTrustedExecutable `
            -Path $permissionLauncher `
            -AllowedRoots @($permissionRoot) `
            -AllowedSignerSimpleNames @($sourceSignerName)
    }
    catch { $permissionEscalationRejected = $_.Exception.Message -match 'parent.*replace|permissions|ownership' }
    finally {
        if ($null -ne $unexpectedLauncherLease) {
            Close-VdaTrustedExecutableLease -Lease $unexpectedLauncherLease
            $unexpectedLauncherLease = $null
        }
    }
    Assert-True -Condition $permissionEscalationRejected -Message 'An executable-root parent granting WRITE_DAC to an untrusted principal must be rejected.'

    $null = New-Item -ItemType Directory -Path $configHandleRoot -Force
    Set-ProtectedVdaDirectoryAcl -Path $configHandleRoot
    $retainedConfigPath = Join-Path $configHandleRoot 'retained.psd1'
    $linkedConfigPath = Join-Path $configHandleRoot 'linked.psd1'
    [IO.File]::WriteAllText($retainedConfigPath, '@{ MaxReboots = 4 }', (New-Object Text.UTF8Encoding($false)))
    Initialize-VdaNativePathGuard

    $null = New-Item -ItemType Directory -Path $runtimeRaceRoot -Force
    $mutableRuntimeHandle = [VdaSecurityTest.MutableDirectoryHandle]::Open($runtimeRaceRoot)
    $preopenedRuntimeHandleRejected = $false
    try {
        $unexpectedRuntimeGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($runtimeRaceRoot)
        Write-Host 'Unexpectedly opened the runtime-root guard while the mutable handle remained active.'
        $unexpectedRuntimeGuard.Dispose()
    }
    catch {
        $runtimeExceptionMessages = New-Object 'System.Collections.Generic.List[string]'
        $runtimeException = $_.Exception
        while ($null -ne $runtimeException) {
            $runtimeExceptionMessages.Add([string]$runtimeException.Message) | Out-Null
            $runtimeException = $runtimeException.InnerException
        }
        $preopenedRuntimeHandleRejected = ([string]::Join(' | ', $runtimeExceptionMessages) -match 'freeze the protected runtime namespace')
        if (-not $preopenedRuntimeHandleRejected) {
            Write-Host "Unexpected runtime-root rejection: $([string]::Join(' | ', $runtimeExceptionMessages))"
        }
    }
    Assert-True -Condition $preopenedRuntimeHandleRejected -Message 'Runtime-root initialization must reject a pre-existing write/delete directory capability.'
    $mutableRuntimeHandle.Dispose()
    $mutableRuntimeHandle = $null

    $runtimeRootGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($runtimeRaceRoot)
    $runtimeRootIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($runtimeRootGuard)
    $directRuntimeChild = Join-Path $runtimeRaceRoot 'direct-state.tmp'
    $renamedDirectRuntimeChild = Join-Path $runtimeRaceRoot 'direct-state.json'
    [IO.File]::WriteAllText($directRuntimeChild, 'direct child')
    $directChildRenameBlocked = $false
    try {
        [IO.File]::Move($directRuntimeChild, $renamedDirectRuntimeChild)
    }
    catch {
        $directRenameException = $_.Exception
        while ($null -ne $directRenameException.InnerException) {
            $directRenameException = $directRenameException.InnerException
        }
        $directChildRenameBlocked = (($directRenameException.HResult -band 0xffff) -eq 32)
    }
    Assert-True -Condition $directChildRenameBlocked -Message 'The retained runtime-root guard must reproduce native sharing violation 32 for direct-child rename.'
    $nestedRuntimeDirectory = Join-Path $runtimeRaceRoot 'State'
    $nestedRuntimeSource = Join-Path $nestedRuntimeDirectory 'state.tmp'
    $nestedRuntimeTarget = Join-Path $nestedRuntimeDirectory 'state.json'
    $null = New-Item -ItemType Directory -Path $nestedRuntimeDirectory -Force
    Set-ProtectedVdaDirectoryAcl -Path $nestedRuntimeDirectory
    [IO.File]::WriteAllText($nestedRuntimeSource, 'nested child')
    [IO.File]::Move($nestedRuntimeSource, $nestedRuntimeTarget)
    Assert-True -Condition (Test-Path -LiteralPath $nestedRuntimeTarget -PathType Leaf) -Message 'Atomic rename inside a protected child namespace must remain compatible with the retained root guard.'
    Remove-Item -LiteralPath $nestedRuntimeTarget -Force -ErrorAction Stop
    Assert-True -Condition (-not (Test-Path -LiteralPath $nestedRuntimeTarget)) -Message 'Delete inside a protected child namespace must remain compatible with the retained root guard.'
    [IO.File]::WriteAllText($runtimeChildScript, @'
param(
    [Parameter(Mandatory)] [string]$OrchestratorPath,
    [Parameter(Mandatory)] [string]$ConfigurationPath,
    [Parameter(Mandatory)] [string]$RuntimeRoot,
    [Parameter(Mandatory)] [string]$ReadyPath,
    [Parameter(Mandatory)] [string]$ReleasePath
)
$ErrorActionPreference = 'Stop'
. $OrchestratorPath -ConfigPath $ConfigurationPath
Initialize-VdaNativePathGuard
$childGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($RuntimeRoot)
try {
    $identity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($childGuard)
    [IO.File]::WriteAllText($ReadyPath, $identity, (New-Object Text.UTF8Encoding($false)))
    for ($attempt = 0; $attempt -lt 200; $attempt++) {
        if (Test-Path -LiteralPath $ReleasePath -PathType Leaf) { exit 0 }
        Start-Sleep -Milliseconds 50
    }
    throw 'Timed out waiting for the parent-process release signal.'
}
finally {
    $childGuard.Dispose()
}
'@, (New-Object Text.UTF8Encoding($false)))
    $runtimePowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $runtimeChildArguments = @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', "`"$runtimeChildScript`"",
        '-OrchestratorPath', "`"$scriptPath`"",
        '-ConfigurationPath', "`"$configPath`"",
        '-RuntimeRoot', "`"$runtimeRaceRoot`"",
        '-ReadyPath', "`"$runtimeChildReady`"",
        '-ReleasePath', "`"$runtimeChildRelease`""
    )
    $runtimeChildProcess = Start-Process -FilePath $runtimePowerShell -ArgumentList $runtimeChildArguments -PassThru -WindowStyle Hidden
    $runtimeChildDeadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $runtimeChildReady -PathType Leaf) -and [DateTime]::UtcNow -lt $runtimeChildDeadline) {
        if ($runtimeChildProcess.HasExited) {
            throw "Trusted runtime-root child exited before acquiring its compatible guard: exit code $($runtimeChildProcess.ExitCode)."
        }
        Start-Sleep -Milliseconds 50
    }
    Assert-True -Condition (Test-Path -LiteralPath $runtimeChildReady -PathType Leaf) -Message 'A concurrent trusted Windows PowerShell child must acquire the compatible read/share-read runtime-root guard.'
    Assert-True -Condition (([IO.File]::ReadAllText($runtimeChildReady)).Trim() -eq $runtimeRootIdentity) -Message 'Parent and trusted child must retain the same runtime-root identity.'

    $runtimeRootGuard.Dispose()
    $runtimeRootGuard = $null
    $runtimeRenameBlocked = $false
    try { Rename-Item -LiteralPath $runtimeRaceRoot -NewName ([IO.Path]::GetFileName($movedRuntimeRaceRoot)) -ErrorAction Stop }
    catch { $runtimeRenameBlocked = $true }
    Assert-True -Condition $runtimeRenameBlocked -Message 'The trusted child guard must continue blocking namespace replacement after the parent releases its handoff guard.'
    [IO.File]::WriteAllText($runtimeChildRelease, 'release', (New-Object Text.UTF8Encoding($false)))
    Assert-True -Condition ($runtimeChildProcess.WaitForExit(10000)) -Message 'Trusted runtime-root child did not exit after the release signal.'
    Assert-True -Condition ($runtimeChildProcess.ExitCode -eq 0) -Message "Trusted runtime-root child failed: exit code $($runtimeChildProcess.ExitCode)."
    $runtimeChildProcess.Dispose()
    $runtimeChildProcess = $null

    $configReadHandle = [VdaSecurity.NoDeletePathGuard]::OpenReadLocked($retainedConfigPath)
    $configReadStream = New-Object IO.FileStream($configReadHandle, [IO.FileAccess]::Read)
    $replacementBlocked = $false
    try {
        [IO.File]::WriteAllText($retainedConfigPath, '@{ MaxReboots = 10 }', (New-Object Text.UTF8Encoding($false)))
    }
    catch {
        $replacementBlocked = $true
    }
    Assert-True -Condition $replacementBlocked -Message 'A retained configuration read handle must block writes to the source while its bytes are being consumed.'
    $configReader = New-Object IO.StreamReader($configReadStream, (New-Object Text.UTF8Encoding($false)), $true)
    try { $retainedConfigContent = $configReader.ReadToEnd() }
    finally { $configReader.Dispose() }
    $configReadStream = $null
    $configReadHandle = $null
    Assert-True -Condition ($retainedConfigContent -eq '@{ MaxReboots = 4 }') -Message 'The retained configuration handle must yield the originally opened bytes.'

    $null = New-Item -ItemType SymbolicLink -Path $linkedConfigPath -Target $retainedConfigPath -ErrorAction Stop
    $linkedConfigRejected = $false
    try {
        $unexpectedHandle = [VdaSecurity.NoDeletePathGuard]::OpenReadLocked($linkedConfigPath)
        $unexpectedHandle.Dispose()
    }
    catch {
        $linkedConfigRejected = $_.Exception.Message -match 'reparse point'
    }
    Assert-True -Condition $linkedConfigRejected -Message 'The retained configuration reader must reject a reparse-point leaf.'

    $taskPaths = @{
        ScriptCopy = 'C:\ProgramData\Citrix-VDA-Update\Task\VDA-Update-Orchestrator.ps1'
        ConfigCopy = 'C:\ProgramData\Citrix-VDA-Update\Task\vda-update.config.psd1'
    }
    $taskPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $taskOwnershipNonce = [guid]::NewGuid().ToString('N')
    $taskArguments = New-VdaScheduledTaskArguments `
        -Paths $taskPaths `
        -HandoffNonce $taskOwnershipNonce
    $taskAction = New-ScheduledTaskAction -Execute $taskPowerShell -Argument $taskArguments
    $startupTrigger = New-ScheduledTaskTrigger -AtStartup
    $pollTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
        -RepetitionInterval (New-TimeSpan -Minutes 10) `
        -RepetitionDuration (New-TimeSpan -Days 7)
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
    $taskSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew `
        -StartWhenAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Hours 4) `
        -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 5)
    $ownedTaskDefinition = New-ScheduledTask -Action $taskAction -Trigger @($startupTrigger, $pollTrigger) -Principal $taskPrincipal -Settings $taskSettings
    Register-ScheduledTask -TaskName $ownedTaskName -InputObject $ownedTaskDefinition | Out-Null
    $registeredOwnedTask = Get-ScheduledTask -TaskName $ownedTaskName -ErrorAction Stop
    Assert-True -Condition (Test-VdaScheduledTaskOwnership -Task $registeredOwnedTask -Paths $taskPaths) -Message 'A genuinely registered orchestrator task must pass exact ownership validation.'

    $extraAction = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\cmd.exe" -Argument '/d /c whoami'
    $lookalikeDefinition = New-ScheduledTask -Action @($taskAction, $extraAction) -Trigger @($startupTrigger, $pollTrigger) -Principal $taskPrincipal -Settings $taskSettings
    Register-ScheduledTask -TaskName $lookalikeTaskName -InputObject $lookalikeDefinition | Out-Null
    $registeredLookalikeTask = Get-ScheduledTask -TaskName $lookalikeTaskName -ErrorAction Stop
    Assert-True -Condition (-not (Test-VdaScheduledTaskOwnership -Task $registeredLookalikeTask -Paths $taskPaths)) -Message 'A genuinely registered lookalike task with an extra action must fail ownership validation.'

    # Exercise the production handoff through a real asynchronous SYSTEM task.
    # The child receives a fresh nonce, acquires the same runtime-root identity,
    # and writes a protected acknowledgement before the parent guard is released.
    $handoffPaths = Get-VdaUpdatePaths -Root 'C:\ProgramData\Citrix-VDA-Update'
    foreach ($childNamespace in @($handoffPaths.TaskDir, $handoffPaths.StateDir, $handoffPaths.HandoffDir, $handoffPaths.BootstrapDir, $handoffPaths.PayloadDir)) {
        if (Test-Path -LiteralPath $childNamespace) {
            throw "Refusing scheduled-task handoff integration test because a protected child namespace already exists: $childNamespace"
        }
    }

    # ACL hardening cannot revoke a mutable directory capability opened before
    # initialization. The child namespace must therefore be share-probed first.
    foreach ($capabilityPath in @($handoffPaths.TaskDir, $handoffPaths.BootstrapDir, $handoffPaths.PayloadDir)) {
        $null = New-Item -ItemType Directory -Path $capabilityPath -Force
        $runtimeChildCapabilityProbe = [VdaSecurityTest.MutableDirectoryHandle]::Open($capabilityPath)
        $preopenedRuntimeChildRejected = $false
        try {
            Initialize-VdaUpdateDirectory -Root $handoffPaths.Root | Out-Null
        }
        catch {
            $preopenedRuntimeChildRejected = $_.Exception.Message -match 'protected child namespace'
        }
        finally {
            if ($null -ne $runtimeChildCapabilityProbe) {
                $runtimeChildCapabilityProbe.Dispose()
                $runtimeChildCapabilityProbe = $null
            }
            if ($null -ne $script:VdaRuntimeRootGuard) {
                $script:VdaRuntimeRootGuard.Dispose()
                $script:VdaRuntimeRootGuard = $null
            }
            Remove-Item -LiteralPath $capabilityPath -Force -ErrorAction SilentlyContinue
        }
        Assert-True -Condition $preopenedRuntimeChildRejected -Message "Runtime initialization must reject a pre-opened mutable capability to protected child namespace '$capabilityPath'."
    }

    $legacyStateTempPath = "$($handoffPaths.StateFile).tmp"
    foreach ($artifact in @($handoffPaths.ScriptCopy, $handoffPaths.ConfigCopy, $handoffPaths.StateFile, $legacyStateTempPath)) {
        if (Test-Path -LiteralPath $artifact) {
            throw "Refusing scheduled-task handoff integration test because a runtime artifact already exists: $artifact"
        }
    }
    $handoffArtifactsCreated = $true
    $taskDirectoryCreated = $true
    $stateDirectoryCreated = $true
    $handoffDirectoryCreated = $true
    $bootstrapDirectoryCreated = $true
    $payloadDirectoryCreated = $true
    $handoffPaths = Initialize-VdaUpdateDirectory -Root $handoffPaths.Root
    Initialize-VdaTaskHandoffDirectory -Paths $handoffPaths
    $taskNamespaceGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($handoffPaths.TaskDir)
    Write-VdaTrustedTaskArtifacts `
        -ScriptPath $handoffPaths.ScriptCopy `
        -ConfigPath $handoffPaths.ConfigCopy `
        -ExecutingScriptContent $script:VdaExecutingScriptContent `
        -Configuration $script:VdaConfiguration
    $completedHandoffState = New-VdaState
    $completedHandoffState.Phase = 'Completed'
    $completedHandoffState.Status = 'Completed'
    $completedHandoffState.CompletedAt = (Get-Date).ToString('o')
    $completedHandoffState.LastMessage = 'Scheduled-task handoff integration fixture.'
    [IO.File]::WriteAllText(
        $legacyStateTempPath,
        'VDA_FIXED_TEMP_SENTINEL',
        (New-Object Text.UTF8Encoding($false, $true))
    )
    $legacyStateTempCreated = $true
    Assert-VdaFileSystemObjectAclProtected -Path $legacyStateTempPath
    Save-VdaState -State $completedHandoffState -Path $handoffPaths.StateFile
    Assert-True -Condition ([IO.File]::ReadAllText($legacyStateTempPath) -ceq 'VDA_FIXED_TEMP_SENTINEL') -Message 'State writes must use a fresh unpredictable temporary file and preserve an unrelated fixed-name sentinel.'
    Assert-True -Condition (@(Get-ChildItem -LiteralPath $handoffPaths.StateDir -Filter 'state.json.*.tmp' -Force).Count -eq 0) -Message 'Atomic state writes must not leave unpredictable temporary files behind.'

    $handoffSuccessNonce = [guid]::NewGuid().ToString('N')
    $handoffAction = New-ScheduledTaskAction `
        -Execute $taskPowerShell `
        -Argument (New-VdaScheduledTaskArguments -Paths $handoffPaths -HandoffNonce $handoffSuccessNonce)
    $handoffDefinition = New-ScheduledTask `
        -Action $handoffAction `
        -Trigger @($startupTrigger, $pollTrigger) `
        -Principal $taskPrincipal `
        -Settings $taskSettings
    Register-ScheduledTask -TaskName $handoffTaskName -InputObject $handoffDefinition | Out-Null
    Start-ScheduledTask -TaskName $handoffTaskName
    Wait-VdaScheduledTaskHandoff `
        -TaskName $handoffTaskName `
        -Paths $handoffPaths `
        -HandoffNonce $handoffSuccessNonce `
        -TimeoutSeconds 30
    $handoffAckPath = Get-VdaTaskHandoffAcknowledgementPath -Paths $handoffPaths -HandoffNonce $handoffSuccessNonce
    $handoffAck = (Read-VdaLockedUtf8Text -Path $handoffAckPath) | ConvertFrom-Json -ErrorAction Stop
    Assert-True -Condition ([string]$handoffAck.SystemSid -eq 'S-1-5-18') -Message 'The real scheduled-task handoff must be acknowledged by SYSTEM.'
    Assert-True -Condition ([string]$handoffAck.RuntimeRootIdentity -eq [VdaSecurity.NoDeletePathGuard]::GetIdentity($script:VdaRuntimeRootGuard)) -Message 'The real scheduled-task child must acknowledge the same retained runtime-root identity as its parent.'
    $handoffCompletionDeadline = [DateTime]::UtcNow.AddSeconds(30)
    while ([string](Get-ScheduledTask -TaskName $handoffTaskName -ErrorAction Stop).State -in @('Running', 'Queued') -and
        [DateTime]::UtcNow -lt $handoffCompletionDeadline) {
        Start-Sleep -Milliseconds 100
    }
    Assert-True -Condition ([string](Get-ScheduledTask -TaskName $handoffTaskName -ErrorAction Stop).State -notin @('Running', 'Queued')) -Message 'The acknowledged SYSTEM handoff task did not finish its completed-state run.'
    Assert-True -Condition ((Get-ScheduledTaskInfo -TaskName $handoffTaskName -ErrorAction Stop).LastTaskResult -eq 0) -Message 'The acknowledged SYSTEM handoff task returned a nonzero exit code.'
    Unregister-ScheduledTask -TaskName $handoffTaskName -Confirm:$false -ErrorAction Stop
    $taskNamespaceGuard.Dispose()
    $taskNamespaceGuard = $null

    # A task that never acknowledges must be stopped before the parent helper
    # returns control and allows its runtime-root guard to be disposed.
    $handoffTimeoutNonce = [guid]::NewGuid().ToString('N')
    $handoffTimeoutProcessPath = Join-Path $handoffPaths.HandoffDir "$handoffTimeoutNonce.pid"
    $escapedTimeoutProcessPath = $handoffTimeoutProcessPath.Replace("'", "''")
    Remove-Item -LiteralPath $handoffPaths.ScriptCopy -Force -ErrorAction Stop
    [IO.File]::WriteAllText(
        $handoffPaths.ScriptCopy,
        "[IO.File]::WriteAllText('$escapedTimeoutProcessPath', [string]`$PID); Start-Sleep -Seconds 120",
        (New-Object Text.UTF8Encoding($false, $true))
    )
    Assert-VdaFileSystemObjectAclProtected -Path $handoffPaths.ScriptCopy
    $taskNamespaceGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($handoffPaths.TaskDir)
    $timeoutAction = New-ScheduledTaskAction `
        -Execute $taskPowerShell `
        -Argument (New-VdaScheduledTaskArguments -Paths $handoffPaths -HandoffNonce $handoffTimeoutNonce)
    $timeoutDefinition = New-ScheduledTask `
        -Action $timeoutAction `
        -Trigger @($startupTrigger, $pollTrigger) `
        -Principal $taskPrincipal `
        -Settings $taskSettings
    Register-ScheduledTask -TaskName $handoffTimeoutTaskName -InputObject $timeoutDefinition | Out-Null
    Start-ScheduledTask -TaskName $handoffTimeoutTaskName
    $timeoutRunningDeadline = [DateTime]::UtcNow.AddSeconds(15)
    while ([string](Get-ScheduledTask -TaskName $handoffTimeoutTaskName -ErrorAction Stop).State -ne 'Running' -and
        [DateTime]::UtcNow -lt $timeoutRunningDeadline) {
        Start-Sleep -Milliseconds 100
    }
    Assert-True -Condition ([string](Get-ScheduledTask -TaskName $handoffTimeoutTaskName -ErrorAction Stop).State -eq 'Running') -Message 'The no-acknowledgement SYSTEM task did not reach Running state.'
    $timeoutProcessDeadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $handoffTimeoutProcessPath -PathType Leaf) -and
        [DateTime]::UtcNow -lt $timeoutProcessDeadline) {
        Start-Sleep -Milliseconds 100
    }
    Assert-True -Condition (Test-Path -LiteralPath $handoffTimeoutProcessPath -PathType Leaf) -Message 'The no-acknowledgement SYSTEM process did not publish its PID fixture.'
    $handoffTimeoutProcessId = [int]([IO.File]::ReadAllText($handoffTimeoutProcessPath))
    $handoffTimeoutFailedClosed = $false
    try {
        Wait-VdaScheduledTaskHandoff `
            -TaskName $handoffTimeoutTaskName `
            -Paths $handoffPaths `
            -HandoffNonce $handoffTimeoutNonce `
            -TimeoutSeconds 1
    }
    catch {
        $handoffTimeoutFailedClosed = $_.Exception.Message -match 'Timed out.*owned task was disabled, stopped, and unregistered'
    }
    Assert-True -Condition $handoffTimeoutFailedClosed -Message 'A missing child acknowledgement must time out and report fail-closed owned-task disable/stop/unregister cleanup.'
    Assert-True -Condition ($null -eq (Get-ScheduledTask -TaskName $handoffTimeoutTaskName -ErrorAction SilentlyContinue)) -Message 'The no-acknowledgement task remained registered before the Task namespace guard was released.'
    Assert-True -Condition ($null -eq (Get-Process -Id $handoffTimeoutProcessId -ErrorAction SilentlyContinue)) -Message 'The no-acknowledgement SYSTEM process survived task cleanup before the Task namespace guard was released.'
    $timeoutAckPath = Get-VdaTaskHandoffAcknowledgementPath -Paths $handoffPaths -HandoffNonce $handoffTimeoutNonce
    Assert-True -Condition (-not (Test-Path -LiteralPath $timeoutAckPath)) -Message 'A task that never acquired the runtime-root guard must not leave a handoff acknowledgement.'
    $taskNamespaceGuard.Dispose()
    $taskNamespaceGuard = $null

    # A synchronous Start-ScheduledTask failure after registration must use the
    # same owned-task cleanup before the retained Task namespace guard is released.
    $handoffStartFailureNonce = [guid]::NewGuid().ToString('N')
    $startFailureAction = New-ScheduledTaskAction `
        -Execute $taskPowerShell `
        -Argument (New-VdaScheduledTaskArguments -Paths $handoffPaths -HandoffNonce $handoffStartFailureNonce)
    $startFailureDefinition = New-ScheduledTask `
        -Action $startFailureAction `
        -Trigger @($startupTrigger, $pollTrigger) `
        -Principal $taskPrincipal `
        -Settings $taskSettings
    $taskNamespaceGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($handoffPaths.TaskDir)
    Register-ScheduledTask -TaskName $handoffStartFailureTaskName -InputObject $startFailureDefinition | Out-Null
    $injectedStartFailureClosed = $false
    try {
        Set-Item -LiteralPath Function:\Start-ScheduledTask -Value {
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$TaskName)
            throw 'Injected Start-ScheduledTask failure after registration.'
        }
        try {
            Start-VdaScheduledTaskWithHandoff `
                -TaskName $handoffStartFailureTaskName `
                -Paths $handoffPaths `
                -HandoffNonce $handoffStartFailureNonce `
                -TaskNamespaceGuard $taskNamespaceGuard
        }
        catch {
            $injectedStartFailureClosed = $_.Exception.Message -match 'Injected Start-ScheduledTask failure.*disabled, stopped, and unregistered'
        }
    }
    finally {
        Remove-Item -LiteralPath Function:\Start-ScheduledTask -Force -ErrorAction SilentlyContinue
    }
    Assert-True -Condition $injectedStartFailureClosed -Message 'An injected post-registration start failure did not report protected owned-task cleanup.'
    Assert-True -Condition ($null -eq (Get-ScheduledTask -TaskName $handoffStartFailureTaskName -ErrorAction SilentlyContinue)) -Message 'The task survived an injected Start-ScheduledTask failure before Task guard release.'
    $taskNamespaceGuard.Dispose()
    $taskNamespaceGuard = $null

    # Disable-VdaTask must propagate scheduler failure and verify a real disable.
    $terminalDisableNonce = [guid]::NewGuid().ToString('N')
    $terminalDisableAction = New-ScheduledTaskAction `
        -Execute $taskPowerShell `
        -Argument (New-VdaScheduledTaskArguments -Paths $handoffPaths -HandoffNonce $terminalDisableNonce)
    $terminalDisableDefinition = New-ScheduledTask `
        -Action $terminalDisableAction `
        -Trigger @($startupTrigger, $pollTrigger) `
        -Principal $taskPrincipal `
        -Settings $taskSettings
    Register-ScheduledTask -TaskName $terminalDisableTaskName -InputObject $terminalDisableDefinition | Out-Null
    $disableFailurePropagated = $false
    try {
        Set-Item -LiteralPath Function:\Disable-ScheduledTask -Value {
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$TaskName)
            throw 'Injected Disable-ScheduledTask failure.'
        }
        try { Disable-VdaTask -Name $terminalDisableTaskName }
        catch { $disableFailurePropagated = $_.Exception.Message -match 'Injected Disable-ScheduledTask failure' }
    }
    finally {
        Remove-Item -LiteralPath Function:\Disable-ScheduledTask -Force -ErrorAction SilentlyContinue
    }
    Assert-True -Condition $disableFailurePropagated -Message 'Disable-VdaTask suppressed an injected scheduler failure.'
    Disable-VdaTask -Name $terminalDisableTaskName
    $disabledTerminalTask = Get-ScheduledTask -TaskName $terminalDisableTaskName -ErrorAction Stop
    $terminalEnabledProperty = $disabledTerminalTask.Settings.PSObject.Properties['Enabled']
    Assert-True -Condition (
        ([string]$disabledTerminalTask.State -eq 'Disabled') -or
        ($null -ne $terminalEnabledProperty -and -not [bool]$terminalEnabledProperty.Value)
    ) -Message 'Disable-VdaTask returned without a verifiably disabled task.'
    Unregister-ScheduledTask -TaskName $terminalDisableTaskName -Confirm:$false -ErrorAction Stop

    # A repeated scheduled-task poll on the same boot must preserve the first
    # reboot request instead of consuming another attempt or rescheduling it.
    $sameBootState = New-VdaState
    $sameBootState.Phase = 'AwaitingReboot'
    $sameBootState.Status = 'Running'
    $sameBootState.NextPhase = 'Detect'
    $sameBootState.RebootReason = 'same-boot regression fixture'
    $sameBootState.RebootBootMarker = Get-BootMarker
    $sameBootState.RebootCount = 1
    Remove-Item -LiteralPath $handoffPaths.StateFile -Force -ErrorAction Stop
    Save-VdaState -State $sameBootState -Path $handoffPaths.StateFile
    $script:VdaUnexpectedRebootReschedule = $false
    $originalRequestVdaReboot = (Get-Command Request-VdaReboot -ErrorAction Stop).ScriptBlock
    try {
        Set-Item -LiteralPath Function:\Request-VdaReboot -Value {
            [CmdletBinding()]
            param(
                [hashtable]$State,
                [string]$StateFile,
                [string]$NextPhase,
                [string]$Reason,
                [int]$MaxReboots,
                [int]$DelaySeconds,
                [switch]$NoReboot
            )
            $script:VdaUnexpectedRebootReschedule = $true
            return 3010
        }
        $sameBootResult = Invoke-VdaUpdateRun `
            -StateDirectory $handoffPaths.Root `
            -TaskName ([string]$script:VdaConfiguration.TaskName)
    }
    finally {
        Set-Item -LiteralPath Function:\Request-VdaReboot -Value $originalRequestVdaReboot
    }
    Assert-True -Condition ($sameBootResult -eq 3010) -Message 'AwaitingReboot on the same boot must remain pending.'
    Assert-True -Condition (-not $script:VdaUnexpectedRebootReschedule) -Message 'AwaitingReboot on the same boot called Request-VdaReboot again.'
    $sameBootPersistedState = Read-VdaState -Path $handoffPaths.StateFile
    Assert-True -Condition ([int]$sameBootPersistedState.RebootCount -eq 1) -Message 'A same-boot poll consumed another reboot attempt.'

    $null = New-Item -ItemType Directory -Path $handleRoot -Force
    $pathGuard = New-VdaNoDeletePathGuard -Path $handleRoot
    $identityBeforeRename = Get-VdaPathGuardIdentity -Guard $pathGuard
    Rename-Item -LiteralPath $handleRoot -NewName ([IO.Path]::GetFileName($renamedHandleRoot)) -ErrorAction Stop
    $identityAfterRename = Get-VdaPathGuardIdentity -Guard $pathGuard
    Assert-True -Condition ($identityBeforeRename -eq $identityAfterRename) -Message 'Retained handle identity changed after a path rename.'
    Protect-VdaPathGuardAcl -Guard $pathGuard
    Assert-VdaFileSystemObjectAclProtected -Path $renamedHandleRoot
    $pathGuard.Dispose()
    $pathGuard = $null
    Rename-Item -LiteralPath $renamedHandleRoot -NewName ([IO.Path]::GetFileName($handleRoot)) -ErrorAction Stop

    $null = New-Item -ItemType Directory -Path $swapRoot -Force
    $pathGuard = New-VdaNoDeletePathGuard -Path $swapRoot
    Rename-Item -LiteralPath $swapRoot -NewName ([IO.Path]::GetFileName($movedSwapRoot)) -ErrorAction Stop
    $null = New-Item -ItemType Directory -Path $swapRoot -Force
    $swapRejected = $false
    try { Set-ProtectedVdaCleanupItemAcl -Path $swapRoot -Guard $pathGuard }
    catch { $swapRejected = $_.Exception.Message -match 'identity changed' }
    Assert-True -Condition $swapRejected -Message 'A path replacement must be detected against the retained handle identity.'
    $pathGuard.Dispose()
    $pathGuard = $null

    $null = New-Item -ItemType Directory -Path $cleanupBoundary -Force
    Set-ProtectedVdaDirectoryAcl -Path $cleanupBoundary
    $childDirectory = Join-Path $cleanupRoot 'Child'
    $childFile = Join-Path $childDirectory 'payload.bin'
    $null = New-Item -ItemType Directory -Path $childDirectory -Force
    'fixture' | Set-Content -LiteralPath $childFile -Encoding ASCII
    & "$env:SystemRoot\System32\icacls.exe" $cleanupRoot /grant '*S-1-5-32-545:(OI)(CI)M' /T /C /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to create weak ACL fixture: icacls exit code $LASTEXITCODE." }
    Protect-VdaCleanupTree -Path $cleanupRoot
    Assert-VdaFileSystemObjectAclProtected -Path $cleanupRoot
    Assert-VdaFileSystemObjectAclProtected -Path $childDirectory
    Assert-VdaFileSystemObjectAclProtected -Path $childFile

    if ($env:VDA_RUN_DESTRUCTIVE_PVS_TEST -eq '1') {
        if (Test-Path -LiteralPath $pvsPath) {
            throw "Refusing destructive PVS integration test because the fixed path already exists: $pvsPath"
        }
        $citrixParent = Split-Path -Parent $pvsPath
        $null = New-Item -ItemType Directory -Path $citrixParent -Force
        Set-ProtectedVdaDirectoryAcl -Path $citrixParent
        $pvsChild = Join-Path $pvsPath 'Nested\Legacy.bin'
        $pvsReadOnlyChild = Join-Path $pvsPath 'Nested\ReadOnly.bin'
        $pvsSibling = Join-Path $pvsPath 'A-Must-Survive.bin'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $pvsChild) -Force
        $pvsFixtureCreated = $true
        'legacy fixture' | Set-Content -LiteralPath $pvsChild -Encoding ASCII
        'read-only fixture' | Set-Content -LiteralPath $pvsReadOnlyChild -Encoding ASCII
        'two-phase fixture' | Set-Content -LiteralPath $pvsSibling -Encoding ASCII
        [IO.File]::SetAttributes($pvsReadOnlyChild, [IO.FileAttributes]::ReadOnly)
        & "$env:SystemRoot\System32\icacls.exe" $pvsPath /grant '*S-1-5-32-545:(OI)(CI)M' /T /C /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed to weaken PVS fixture ACL: icacls exit code $LASTEXITCODE." }
        $script:VdaLogFile = ''
        $mutablePvsAncestorHandle = [VdaSecurityTest.MutableDirectoryHandle]::Open($citrixParent)
        $preopenedPvsAncestorRejected = $false
        try { Remove-PvsAgentRemnants -Path $pvsPath }
        catch { $preopenedPvsAncestorRejected = $_.Exception.Message -match 'directory chain|freeze|sharing|used by another process' }
        finally {
            $mutablePvsAncestorHandle.Dispose()
            $mutablePvsAncestorHandle = $null
        }
        Assert-True -Condition $preopenedPvsAncestorRejected -Message 'PVS cleanup must fail closed while a mutable Citrix ancestor capability is open.'
        Assert-True -Condition (Test-Path -LiteralPath $pvsChild -PathType Leaf) -Message 'Rejecting a mutable PVS ancestor must preserve the complete cleanup tree.'
        Assert-True -Condition (Test-Path -LiteralPath $pvsSibling -PathType Leaf) -Message 'PVS ancestor acquisition must occur before the first deletion.'

        $mutableCleanupHandle = [VdaSecurityTest.MutableDirectoryHandle]::Open((Split-Path -Parent $pvsChild))
        $preopenedMutableHandleRejected = $false
        try { Remove-PvsAgentRemnants -Path $pvsPath }
        catch {
            $cleanupExceptionMessages = New-Object 'System.Collections.Generic.List[string]'
            $cleanupException = $_.Exception
            while ($null -ne $cleanupException) {
                $cleanupExceptionMessages.Add([string]$cleanupException.Message) | Out-Null
                $cleanupException = $cleanupException.InnerException
            }
            $preopenedMutableHandleRejected = ([string]::Join(' | ', $cleanupExceptionMessages) -match 'freeze the cleanup namespace')
            if (-not $preopenedMutableHandleRejected) {
                Write-Host "Unexpected mutable-handle rejection: $([string]::Join(' | ', $cleanupExceptionMessages))"
            }
        }
        Assert-True -Condition $preopenedMutableHandleRejected -Message 'PVS cleanup must fail closed while a nested pre-existing write/delete directory capability is open.'
        Assert-True -Condition (Test-Path -LiteralPath $pvsChild -PathType Leaf) -Message 'Failing closed on a pre-opened mutable handle must preserve the cleanup tree.'
        Assert-True -Condition (Test-Path -LiteralPath $pvsSibling -PathType Leaf) -Message 'All cleanup handles must be acquired before the first deletion so a later conflict preserves earlier siblings.'
        $mutableCleanupHandle.Dispose()
        $mutableCleanupHandle = $null
        Remove-PvsAgentRemnants -Path $pvsPath
        Assert-True -Condition (-not (Test-Path -LiteralPath $pvsPath)) -Message 'The fixed PVS remnants tree must be removed end to end after handle-bound protection.'
    }

    $null = New-Item -ItemType Directory -Path $junctionBoundary -Force
    Set-ProtectedVdaDirectoryAcl -Path $junctionBoundary
    $null = New-Item -ItemType Directory -Path $junctionRoot -Force
    $null = New-Item -ItemType Directory -Path $junctionTarget -Force
    $marker = Join-Path $junctionTarget 'must-survive.txt'
    'outside marker' | Set-Content -LiteralPath $marker -Encoding ASCII
    & "$env:SystemRoot\System32\cmd.exe" /d /c "mklink /J `"$junctionRoot\LinkedOutside`" `"$junctionTarget`"" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to create junction fixture: mklink exit code $LASTEXITCODE." }
    $junctionRejected = $false
    try { Protect-VdaCleanupTree -Path $junctionRoot }
    catch { $junctionRejected = $_.Exception.Message -match 'reparse point' }
    Assert-True -Condition $junctionRejected -Message 'Cleanup tree protection must reject a descendant junction.'
    Assert-True -Condition (Test-Path -LiteralPath $marker -PathType Leaf) -Message 'Rejected junction target must remain untouched.'
}
finally {
    if ($null -ne $pathGuard) { $pathGuard.Dispose() }
    if ($null -ne $configReadStream) { $configReadStream.Dispose() }
    elseif ($null -ne $configReadHandle) { $configReadHandle.Dispose() }
    if ($null -ne $mutableCleanupHandle) { $mutableCleanupHandle.Dispose() }
    if ($null -ne $mutablePvsAncestorHandle) { $mutablePvsAncestorHandle.Dispose() }
    if ($null -ne $mutableRuntimeHandle) { $mutableRuntimeHandle.Dispose() }
    if ($null -ne $runtimeChildCapabilityProbe) { $runtimeChildCapabilityProbe.Dispose() }
    if ($null -ne $runtimeRootGuard) { $runtimeRootGuard.Dispose() }
    if ($null -ne $taskNamespaceGuard) { $taskNamespaceGuard.Dispose() }
    if ($null -ne $runtimeChildProcess) {
        if (-not $runtimeChildProcess.HasExited) {
            [IO.File]::WriteAllText($runtimeChildRelease, 'release', (New-Object Text.UTF8Encoding($false)))
            if (-not $runtimeChildProcess.WaitForExit(5000)) { $runtimeChildProcess.Kill() }
        }
        $runtimeChildProcess.Dispose()
    }
    if ($null -ne $trustedLauncherLease) { Close-VdaTrustedExecutableLease -Lease $trustedLauncherLease }
    if ($null -ne $unexpectedLauncherLease) { Close-VdaTrustedExecutableLease -Lease $unexpectedLauncherLease }
    if ($null -ne $mutableLauncherStream) { $mutableLauncherStream.Dispose() }
    if ($null -ne $mutableLauncherAncestor) { $mutableLauncherAncestor.Dispose() }
    Unregister-ScheduledTask -TaskName $ownedTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $lookalikeTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Stop-ScheduledTask -TaskName $handoffTaskName -ErrorAction SilentlyContinue
    Stop-ScheduledTask -TaskName $handoffTimeoutTaskName -ErrorAction SilentlyContinue
    Stop-ScheduledTask -TaskName $handoffStartFailureTaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $handoffTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $handoffTimeoutTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $handoffStartFailureTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $terminalDisableTaskName -Confirm:$false -ErrorAction SilentlyContinue
    if ($null -ne $script:VdaRuntimeRootGuard) {
        $script:VdaRuntimeRootGuard.Dispose()
        $script:VdaRuntimeRootGuard = $null
    }
    if ($handoffDirectoryCreated -and $null -ne $handoffPaths -and
        (Test-Path -LiteralPath $handoffPaths.HandoffDir -PathType Container)) {
        foreach ($handoffChild in @(Get-ChildItem -LiteralPath $handoffPaths.HandoffDir -Force -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $handoffChild.FullName -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $handoffPaths.HandoffDir -Force -ErrorAction SilentlyContinue
    }
    if ($handoffArtifactsCreated -and $null -ne $handoffPaths) {
        foreach ($handoffArtifact in @($handoffPaths.ScriptCopy, $handoffPaths.ConfigCopy, $handoffPaths.StateFile)) {
            Remove-Item -LiteralPath $handoffArtifact -Force -ErrorAction SilentlyContinue
        }
    }
    if ($legacyStateTempCreated -and $null -ne $handoffPaths) {
        Remove-Item -LiteralPath "$($handoffPaths.StateFile).tmp" -Force -ErrorAction SilentlyContinue
    }
    if ($taskDirectoryCreated -and $null -ne $handoffPaths) {
        Remove-Item -LiteralPath $handoffPaths.TaskDir -Force -ErrorAction SilentlyContinue
    }
    if ($stateDirectoryCreated -and $null -ne $handoffPaths) {
        Remove-Item -LiteralPath $handoffPaths.StateDir -Force -ErrorAction SilentlyContinue
    }
    if ($bootstrapDirectoryCreated -and $null -ne $handoffPaths) {
        Remove-Item -LiteralPath $handoffPaths.BootstrapDir -Force -ErrorAction SilentlyContinue
    }
    if ($payloadDirectoryCreated -and $null -ne $handoffPaths) {
        Remove-Item -LiteralPath $handoffPaths.PayloadDir -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $trustedRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $outsideRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $replaceableParent -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $permissionParent -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $handleRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $renamedHandleRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $swapRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $movedSwapRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $cleanupBoundary -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $configHandleRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $runtimeRaceRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $movedRuntimeRaceRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $runtimeChildScript -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $runtimeChildReady -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $runtimeChildRelease -Force -ErrorAction SilentlyContinue
    if ($pvsFixtureCreated) {
        Remove-Item -LiteralPath $pvsPath -Recurse -Force -ErrorAction SilentlyContinue
    }
    $junctionPath = Join-Path $junctionRoot 'LinkedOutside'
    if (Test-Path -LiteralPath $junctionPath) {
        $null = Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -ArgumentList @('/d', '/c', "rmdir `"$junctionPath`"") -Wait -PassThru -WindowStyle Hidden
    }
    Remove-Item -LiteralPath $junctionBoundary -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $junctionTarget -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Windows security integration tests passed.'
