$ErrorActionPreference = 'Stop'

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $repositoryRoot 'VDA-Update-Orchestrator.ps1'
$configPath = Join-Path $repositoryRoot 'vda-update.config.example.psd1'
$windowsSecurityTestPath = Join-Path $PSScriptRoot 'Windows-Security.Tests.ps1'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message Expected='$Expected', Actual='$Actual'."
    }
}

Assert-True -Condition (Test-Path -LiteralPath $scriptPath) -Message 'Public orchestrator script is missing.'
Assert-True -Condition (Test-Path -LiteralPath $configPath) -Message 'Public example configuration is missing.'
Assert-True -Condition (Test-Path -LiteralPath $windowsSecurityTestPath) -Message 'Windows security integration tests are missing.'

$tokens = $null
$parseErrors = $null
$resolvedScriptPath = (Resolve-Path -LiteralPath $scriptPath).ProviderPath
[Management.Automation.Language.Parser]::ParseFile(
    $resolvedScriptPath,
    [ref]$tokens,
    [ref]$parseErrors
) | Out-Null
Assert-Equal -Actual $parseErrors.Count -Expected 0 -Message 'PowerShell parser errors.'

$windowsTokens = $null
$windowsParseErrors = $null
[Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $windowsSecurityTestPath).ProviderPath,
    [ref]$windowsTokens,
    [ref]$windowsParseErrors
) | Out-Null
Assert-Equal -Actual $windowsParseErrors.Count -Expected 0 -Message 'Windows security test parser errors.'
$windowsSecurityTestContent = Get-Content -LiteralPath $windowsSecurityTestPath -Raw
Assert-True `
    -Condition ($windowsSecurityTestContent -match '(?s)\$pvsFixtureCreated\s*=\s*\$false.*?if\s*\(\$pvsFixtureCreated\)\s*\{\s*Remove-Item\s+-LiteralPath\s+\$pvsPath') `
    -Message 'Windows test cleanup must remove the fixed PVS path only when that test run created the fixture.'

. $scriptPath -ConfigPath $configPath

$installTaskDefinition = (Get-Command Install-VdaUpdateTask -ErrorAction Stop).Definition
Assert-True -Condition ($installTaskDefinition -notmatch 'SourceScript|ConfigurationPath') -Message 'SYSTEM handoff must not reopen mutable source script or configuration paths.'
Assert-True -Condition ($installTaskDefinition -match 'Assert-VdaFileSystemObjectAclProtected') -Message 'Staged SYSTEM script and configuration ACLs must be verified before task registration.'
$taskArtifactRemovalIndex = $installTaskDefinition.IndexOf('Remove-Item -LiteralPath $artifact')
$taskNamespaceGuardIndex = $installTaskDefinition.IndexOf('OpenRuntimeRootLocked($paths.TaskDir)')
$taskArtifactWriteIndex = $installTaskDefinition.IndexOf('Write-VdaTrustedTaskArtifacts')
$taskRegisterIndex = $installTaskDefinition.IndexOf('Register-VdaScheduledTaskWithProtectedHandoff')
$taskProtectedStartIndex = $installTaskDefinition.LastIndexOf('Register-VdaScheduledTaskWithProtectedHandoff')
$taskNamespaceDisposeIndex = $installTaskDefinition.LastIndexOf('$taskNamespaceGuard.Dispose()')
$registerHelperDefinition = (Get-Command Register-VdaScheduledTaskWithProtectedHandoff -ErrorAction Stop).Definition
$helperRegisterIndex = $registerHelperDefinition.IndexOf('Register-ScheduledTask')
$helperStartIndex = $registerHelperDefinition.IndexOf('Start-VdaScheduledTaskWithHandoff')
$helperCleanupIndex = $registerHelperDefinition.LastIndexOf('Stop-VdaScheduledTaskAfterFailedHandoff')
Assert-True -Condition (
    $helperRegisterIndex -ge 0 -and
    $helperRegisterIndex -lt $helperStartIndex -and
    $helperStartIndex -lt $helperCleanupIndex
) -Message 'The protected registration helper must bind Register, Start, and owned-task cleanup.'
Assert-True -Condition (
    $taskArtifactRemovalIndex -ge 0 -and
    $taskArtifactRemovalIndex -lt $taskNamespaceGuardIndex -and
    $taskNamespaceGuardIndex -lt $taskArtifactWriteIndex -and
    $taskArtifactWriteIndex -lt $taskRegisterIndex -and
    $taskRegisterIndex -lt $taskProtectedStartIndex -and
    $taskProtectedStartIndex -lt $taskNamespaceDisposeIndex
) -Message 'The Task namespace guard must bind artifact creation through protected start and acknowledged child takeover.'
$protectedStartDefinition = (Get-Command Start-VdaScheduledTaskWithHandoff -ErrorAction Stop).Definition
$protectedStartIndex = $protectedStartDefinition.IndexOf('Start-ScheduledTask')
$protectedWaitIndex = $protectedStartDefinition.IndexOf('Wait-VdaScheduledTaskHandoff')
$protectedCleanupIndex = $protectedStartDefinition.LastIndexOf('Stop-VdaScheduledTaskAfterFailedHandoff')
Assert-True -Condition (
    $protectedStartIndex -ge 0 -and
    $protectedStartIndex -lt $protectedWaitIndex -and
    $protectedWaitIndex -lt $protectedCleanupIndex
) -Message 'A post-registration start or handoff error must invoke owned-task cleanup while the caller still retains the Task namespace guard.'
$removePvsDefinition = (Get-Command Remove-PvsAgentRemnants -ErrorAction Stop).Definition
Assert-True -Condition ($removePvsDefinition -match 'Remove-VdaCleanupTreeByHandle') -Message 'PVS cleanup must delete through namespace-frozen retained handles.'
Assert-True -Condition ($removePvsDefinition -notmatch 'Remove-Item\s+-LiteralPath\s+\$resolvedPath\s+-Recurse') -Message 'PVS cleanup must not return to path-based recursive deletion after validation.'
$getConfigurationDefinition = (Get-Command Get-VdaConfiguration -ErrorAction Stop).Definition
Assert-True -Condition ($getConfigurationDefinition -notmatch 'Import-PowerShellDataFile') -Message 'Configuration parsing must consume bytes from one retained no-follow read instead of reopening the path.'
Assert-True -Condition ($getConfigurationDefinition -match 'Read-VdaConfigurationDataFile') -Message 'Configuration parsing must bind validation to the bytes read from the retained source handle.'
Assert-True -Condition (-not [string]::IsNullOrWhiteSpace([string]$script:VdaExecutingScriptContent)) -Message 'The parsed in-memory script must be captured for SYSTEM handoff.'
$publicScriptContent = Get-Content -LiteralPath $scriptPath -Raw
Assert-True -Condition ($publicScriptContent -match 'OpenCleanupLocked') -Message 'Native cleanup must acquire a handle that denies write/delete sharing while the namespace is traversed.'
Assert-True -Condition ($publicScriptContent -match 'SetFileInformationByHandle') -Message 'Native cleanup must delete the exact retained file identities instead of reopening mutable paths.'
$initializeRuntimeDefinition = (Get-Command Initialize-VdaUpdateDirectory -ErrorAction Stop).Definition
Assert-True -Condition ($initializeRuntimeDefinition -match 'OpenRuntimeRootLocked') -Message 'Runtime initialization must reject pre-existing write/delete handles before trusting the predictable ProgramData root.'
Assert-True -Condition ($initializeRuntimeDefinition -match 'VdaRuntimeRootGuard') -Message 'Runtime initialization must retain the exact protected root identity beyond pathname validation.'
Assert-True -Condition ($initializeRuntimeDefinition -match '\$paths\.PayloadDir') -Message 'Runtime initialization must treat Payload as an acquire-before-trust protected child namespace.'
$initializeChildDefinition = (Get-Command Initialize-VdaProtectedRuntimeChildDirectory -ErrorAction Stop).Definition
$childGuardOpenIndex = $initializeChildDefinition.IndexOf('OpenRuntimeRootLocked')
$childTreeValidationIndex = $initializeChildDefinition.IndexOf('Assert-NoReparsePointsBelow')
Assert-True -Condition ($childGuardOpenIndex -ge 0 -and $childGuardOpenIndex -lt $childTreeValidationIndex) -Message 'A pre-existing runtime child namespace must be share-probed before recursive trust validation.'
Assert-True -Condition ($initializeRuntimeDefinition -match '\$paths\.BootstrapDir') -Message 'Runtime initialization must treat Bootstrap as a protected child namespace before Sysnative staging.'
$trustedExecutableDefinition = (Get-Command Assert-VdaTrustedExecutable -ErrorAction Stop).Definition
$trustedExecutableReadLockIndex = $trustedExecutableDefinition.IndexOf('OpenReadLocked')
$trustedExecutableSignatureIndex = $trustedExecutableDefinition.IndexOf('Get-AuthenticodeSignature')
Assert-True -Condition (
    $trustedExecutableReadLockIndex -ge 0 -and
    $trustedExecutableReadLockIndex -lt $trustedExecutableSignatureIndex -and
    $trustedExecutableDefinition -match 'FileGuard'
) -Message 'A cached launcher must retain a no-follow read lock over signature validation and privileged process use.'
Assert-True -Condition ($trustedExecutableDefinition -match 'ChangePermissions' -and $trustedExecutableDefinition -match 'TakeOwnership') -Message 'Executable-root parent validation must reject ACL/ownership escalation rights.'
$removePvsAncestryIndex = $removePvsDefinition.IndexOf('New-VdaRetainedDirectoryChain')
$removePvsDeleteIndex = $removePvsDefinition.IndexOf('Remove-VdaCleanupTreeByHandle')
Assert-True -Condition ($removePvsAncestryIndex -ge 0 -and $removePvsAncestryIndex -lt $removePvsDeleteIndex) -Message 'PVS cleanup must retain a no-follow ancestor chain before handle-bound deletion.'
Assert-True -Condition (
    ([regex]::Matches($installTaskDefinition, 'Assert-VdaRuntimeRootGuardHeld')).Count -ge 1 -and
    ([regex]::Matches($protectedStartDefinition, 'Assert-VdaRuntimeRootGuardHeld')).Count -ge 1
) -Message 'Scheduled-task registration and protected start must each require the retained runtime-root guard.'
$waitHandoffDefinition = (Get-Command Wait-VdaScheduledTaskHandoff -ErrorAction Stop).Definition
Assert-True -Condition ($waitHandoffDefinition -match '(?s)Write-VdaLog.*?-LogFile\s+\$Paths\.LogFile') -Message 'Early parent-side handoff logging must use the explicit protected path rather than uninitialized ambient script state.'
$failedHandoffStopDefinition = (Get-Command Stop-VdaScheduledTaskAfterFailedHandoff -ErrorAction Stop).Definition
$failedHandoffDisableIndex = $failedHandoffStopDefinition.IndexOf('Disable-ScheduledTask')
$failedHandoffStopIndex = $failedHandoffStopDefinition.IndexOf('Stop-ScheduledTask')
$failedHandoffUnregisterIndex = $failedHandoffStopDefinition.IndexOf('Unregister-ScheduledTask')
$failedHandoffAbsenceIndex = $failedHandoffStopDefinition.LastIndexOf('Get-VdaScheduledTaskByExactName')
Assert-True -Condition (
    $failedHandoffDisableIndex -ge 0 -and
    $failedHandoffDisableIndex -lt $failedHandoffStopIndex -and
    $failedHandoffStopIndex -lt $failedHandoffUnregisterIndex -and
    $failedHandoffUnregisterIndex -lt $failedHandoffAbsenceIndex
) -Message 'A failed handoff must disable, stop, unregister, and confirm absence of the owned task before its caller can release the Task namespace guard.'
$disableTaskDefinition = (Get-Command Disable-VdaTask -ErrorAction Stop).Definition
Assert-True -Condition ($disableTaskDefinition -notmatch 'ErrorAction\s+SilentlyContinue') -Message 'Terminal-state task cleanup must not suppress scheduler lookup or disable failures.'
Assert-True -Condition ($disableTaskDefinition -match 'ErrorAction\s+Stop') -Message 'Terminal-state task cleanup must propagate scheduler failures.'
Assert-True -Condition ($disableTaskDefinition -match '(?s)Disable-ScheduledTask.*?Get-VdaScheduledTaskByExactName.*?Test-VdaScheduledTaskDisabled') -Message 'Terminal-state task cleanup must re-read and verify the disabled task state.'
$disabledStateDefinition = (Get-Command Test-VdaScheduledTaskDisabled -ErrorAction Stop).Definition
Assert-True -Condition ($disabledStateDefinition -match 'Settings' -and $disabledStateDefinition -match 'State') -Message 'Disabled-state verification must check the scheduler enabled setting with a state fallback.'
$invokeRunDefinition = (Get-Command Invoke-VdaUpdateRun -ErrorAction Stop).Definition
$sameBootBlock = [regex]::Match(
    $invokeRunDefinition,
    '(?s)if\s*\(\$currentBootMarker\s+-eq\s+\[string\]\$state\.RebootBootMarker\)\s*\{(?<Body>.*?)\n\s*\}\s*\n\s*\$nextPhase'
)
Assert-True -Condition $sameBootBlock.Success -Message 'AwaitingReboot same-boot handling block was not found.'
Assert-True -Condition ($sameBootBlock.Groups['Body'].Value -notmatch 'Request-VdaReboot') -Message 'A repeated same-boot task run must not reschedule shutdown or consume another reboot attempt.'
Assert-True -Condition ($publicScriptContent -match '(?s)Assert-VdaRuntimeRootGuardHeld\s+\$nativeProcess\s*=\s*Start-Process') -Message 'Sysnative relaunch must require the retained runtime-root guard immediately before process creation.'
$runtimeGuardDisposeIndex = $publicScriptContent.LastIndexOf('$script:VdaRuntimeRootGuard.Dispose()')
$sysnativeStartIndex = $publicScriptContent.IndexOf('$nativeProcess = Start-Process')
$bootstrapNamespaceGuardIndex = $publicScriptContent.IndexOf('OpenRuntimeRootLocked($pathsForEntry.BootstrapDir)')
$bootstrapRunDirectoryCreateIndex = $publicScriptContent.IndexOf('New-Item -ItemType Directory -Path $bootstrapRunDirectory')
$bootstrapArtifactWriteIndex = $publicScriptContent.IndexOf('Write-VdaTrustedTaskArtifacts', $bootstrapRunDirectoryCreateIndex)
$bootstrapNamespaceDisposeIndex = $publicScriptContent.LastIndexOf('$bootstrapNamespaceGuard.Dispose()')
Assert-True -Condition (
    $bootstrapNamespaceGuardIndex -ge 0 -and
    $bootstrapNamespaceGuardIndex -lt $bootstrapRunDirectoryCreateIndex -and
    $bootstrapRunDirectoryCreateIndex -lt $bootstrapArtifactWriteIndex -and
    $bootstrapArtifactWriteIndex -lt $sysnativeStartIndex -and
    $sysnativeStartIndex -lt $bootstrapNamespaceDisposeIndex
) -Message 'The retained Bootstrap namespace guard must bind random run-directory creation and artifact use through completion of the Sysnative child.'
Assert-True -Condition ($runtimeGuardDisposeIndex -gt $sysnativeStartIndex) -Message 'The runtime-root guard must outlive Sysnative process use and be disposed only by the outer entrypoint finally block.'
Assert-True -Condition ($publicScriptContent -notmatch '(?s)\$nativeArguments\s*=.*?\$PSCommandPath') -Message '32-bit relaunch must not reopen the mutable source script path.'

$config = Get-VdaConfiguration -Path $configPath
Assert-Equal -Actual $config.InstallerDirectory -Expected 'C:\VDA-Installer' -Message 'Example installer directory.'
$timeoutRange = @(
    (Get-Command Invoke-MonitoredProcess -ErrorAction Stop).Parameters['TimeoutMinutes'].Attributes |
        Where-Object { $_ -is [Management.Automation.ValidateRangeAttribute] }
)[0]
Assert-Equal -Actual $timeoutRange.MinRange -Expected 1 -Message 'Runtime process timeout lower bound must match accepted configuration and documentation.'
Assert-Equal -Actual $timeoutRange.MaxRange -Expected 720 -Message 'Runtime process timeout upper bound must match accepted configuration and documentation.'
Assert-Equal -Actual $config.StateDirectory -Expected 'C:\ProgramData\Citrix-VDA-Update' -Message 'Example state directory.'
Assert-True -Condition ([string]::IsNullOrWhiteSpace([string]$config.AdminStatusDirectory)) -Message 'Example configuration must not publish administrator status to a network or local share by default.'
Assert-True -Condition ($config.InstallArguments -notmatch '(?i)/controllers\s+[^<]') -Message 'Example configuration must not contain organization-specific controllers.'
$runtimeTestRoot = Join-Path ([IO.Path]::GetTempPath()) 'vda-runtime-layout'
$runtimePaths = Get-VdaUpdatePaths -Root $runtimeTestRoot
Assert-Equal -Actual $runtimePaths.TaskDir -Expected (Join-Path $runtimeTestRoot 'Task') -Message 'Mutable scheduled-task artifacts must use a dedicated protected child namespace.'
Assert-Equal -Actual $runtimePaths.ScriptCopy -Expected (Join-Path (Join-Path $runtimeTestRoot 'Task') 'VDA-Update-Orchestrator.ps1') -Message 'The SYSTEM script must not be a direct child of the retained runtime root.'
Assert-Equal -Actual $runtimePaths.ConfigCopy -Expected (Join-Path (Join-Path $runtimeTestRoot 'Task') 'vda-update.config.psd1') -Message 'The SYSTEM configuration must not be a direct child of the retained runtime root.'
Assert-Equal -Actual $runtimePaths.StateDir -Expected (Join-Path $runtimeTestRoot 'State') -Message 'Mutable state must use a dedicated protected child namespace.'
Assert-Equal -Actual $runtimePaths.StateFile -Expected (Join-Path (Join-Path $runtimeTestRoot 'State') 'state.json') -Message 'Atomic state replacement must occur below State rather than directly below the guarded root.'
Assert-Equal -Actual $runtimePaths.BootstrapDir -Expected (Join-Path $runtimeTestRoot 'Bootstrap') -Message 'Sysnative artifacts must use a dedicated protected Bootstrap namespace.'
Assert-Equal -Actual $runtimePaths.PayloadDir -Expected (Join-Path $runtimeTestRoot 'Payload') -Message 'Staged installers must use a dedicated protected Payload namespace.'

$temporaryConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-config-$([guid]::NewGuid().ToString('N')).psd1"
$unsafeCleanupConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-unsafe-cleanup-$([guid]::NewGuid().ToString('N')).psd1"
$unsafeStateConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-unsafe-state-$([guid]::NewGuid().ToString('N')).psd1"
$unsafeTaskConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-unsafe-task-$([guid]::NewGuid().ToString('N')).psd1"
$unsafeStatusConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-unsafe-status-$([guid]::NewGuid().ToString('N')).psd1"
$unknownKeyConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-unknown-key-$([guid]::NewGuid().ToString('N')).psd1"
$signatureBypassConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-signature-bypass-$([guid]::NewGuid().ToString('N')).psd1"
$nonBooleanConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-non-boolean-$([guid]::NewGuid().ToString('N')).psd1"
$unsafeNumericConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-unsafe-numeric-$([guid]::NewGuid().ToString('N')).psd1"
$oversizedConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-oversized-$([guid]::NewGuid().ToString('N')).psd1"
$configReparseRoot = Join-Path ([IO.Path]::GetTempPath()) "vda-public-config-reparse-$([guid]::NewGuid().ToString('N'))"
$dynamicConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-dynamic-$([guid]::NewGuid().ToString('N')).psd1"
$signedPositiveConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-signed-positive-$([guid]::NewGuid().ToString('N')).psd1"
$multiStatementConfig = Join-Path ([IO.Path]::GetTempPath()) "vda-public-multistatement-$([guid]::NewGuid().ToString('N')).psd1"
$mutableConfigSource = Join-Path ([IO.Path]::GetTempPath()) "vda-public-mutable-config-$([guid]::NewGuid().ToString('N')).psd1"
$mutableScriptSource = Join-Path ([IO.Path]::GetTempPath()) "vda-public-mutable-script-$([guid]::NewGuid().ToString('N')).ps1"
$invalidStateFile = Join-Path ([IO.Path]::GetTempPath()) "vda-public-invalid-state-$([guid]::NewGuid().ToString('N')).json"
$preInitializationLog = Join-Path ([IO.Path]::GetTempPath()) "vda-public-preinit-$([guid]::NewGuid().ToString('N')).log"
$reparseTestRoot = Join-Path ([IO.Path]::GetTempPath()) "vda-public-reparse-$([guid]::NewGuid().ToString('N'))"
$ancestorReparseRoot = Join-Path ([IO.Path]::GetTempPath()) "vda-public-ancestor-reparse-$([guid]::NewGuid().ToString('N'))"
$trustedArtifactRoot = Join-Path ([IO.Path]::GetTempPath()) "vda-public-trusted-artifacts-$([guid]::NewGuid().ToString('N'))"
$stateReplacementRoot = Join-Path ([IO.Path]::GetTempPath()) "vda-public-state-replacement-$([guid]::NewGuid().ToString('N'))"
$symbolicLinkProbeRoot = Join-Path ([IO.Path]::GetTempPath()) "vda-public-symlink-probe-$([guid]::NewGuid().ToString('N'))"
$canCreateSymbolicLinks = $false
try {
    $null = New-Item -ItemType Directory -Path $symbolicLinkProbeRoot -Force
    $probeTarget = Join-Path $symbolicLinkProbeRoot 'target'
    $probeLink = Join-Path $symbolicLinkProbeRoot 'link'
    $null = New-Item -ItemType Directory -Path $probeTarget
    $null = New-Item -ItemType SymbolicLink -Path $probeLink -Target $probeTarget -ErrorAction Stop
    $canCreateSymbolicLinks = $true
}
catch {
    Write-Warning 'Three reparse-point tests are skipped because this session cannot create symbolic links. Run elevated or enable Windows Developer Mode for the complete suite.'
}
finally {
    Remove-Item -LiteralPath $symbolicLinkProbeRoot -Recurse -Force -ErrorAction SilentlyContinue
}
try {
    $script:VdaBootstrapLog = $preInitializationLog
    $script:VdaRuntimeInitialized = $false
    Write-VdaBootstrapLog -Message 'must not be written before runtime initialization'
    Assert-True -Condition (-not (Test-Path -LiteralPath $preInitializationLog)) -Message 'Bootstrap logging must not write before the fixed runtime path and ACL boundary are initialized.'

    $null = New-Item -ItemType Directory -Path $trustedArtifactRoot -Force
    $trustedScriptPath = Join-Path $trustedArtifactRoot 'VDA-Update-Orchestrator.ps1'
    $trustedConfigPath = Join-Path $trustedArtifactRoot 'vda-update.config.psd1'
    $trustedScriptContent = [string]$script:VdaExecutingScriptContent
    Write-VdaTrustedTaskArtifacts `
        -ScriptPath $trustedScriptPath `
        -ConfigPath $trustedConfigPath `
        -ExecutingScriptContent $trustedScriptContent `
        -Configuration (Get-DefaultVdaConfiguration)
    Assert-Equal -Actual ([IO.File]::ReadAllText($trustedScriptPath)) -Expected $trustedScriptContent -Message 'Staged SYSTEM script must come from captured in-memory content.'
    $stagedTokens = $null
    $stagedParseErrors = $null
    [Management.Automation.Language.Parser]::ParseFile(
        (Resolve-Path -LiteralPath $trustedScriptPath).ProviderPath,
        [ref]$stagedTokens,
        [ref]$stagedParseErrors
    ) | Out-Null
    Assert-Equal -Actual $stagedParseErrors.Count -Expected 0 -Message 'Captured in-memory SYSTEM script must remain a complete parseable script.'
    $stagedTrustedConfig = Get-VdaConfiguration -Path $trustedConfigPath
    Assert-Equal -Actual $stagedTrustedConfig.MaxReboots -Expected 5 -Message 'Staged SYSTEM configuration must be regenerated from the validated in-memory configuration.'

    [IO.File]::WriteAllText($mutableScriptSource, $trustedScriptContent, (New-Object Text.UTF8Encoding($false)))
    '@{ MaxReboots = 4 }' | Set-Content -LiteralPath $mutableConfigSource -Encoding UTF8
    $validatedMutableConfiguration = Get-VdaConfiguration -Path $mutableConfigSource
    "Write-Output 'attacker replacement'" | Set-Content -LiteralPath $mutableScriptSource -Encoding UTF8
    '@{ MaxReboots = 10 }' | Set-Content -LiteralPath $mutableConfigSource -Encoding UTF8
    Write-VdaTrustedTaskArtifacts `
        -ScriptPath $trustedScriptPath `
        -ConfigPath $trustedConfigPath `
        -ExecutingScriptContent $trustedScriptContent `
        -Configuration $validatedMutableConfiguration
    Assert-True -Condition (([IO.File]::ReadAllText($trustedScriptPath)) -notmatch 'attacker replacement') -Message 'Replacing the original script path after parsing must not alter the SYSTEM script artifact.'
    $stagedAfterSourceSwap = Get-VdaConfiguration -Path $trustedConfigPath
    Assert-Equal -Actual $stagedAfterSourceSwap.MaxReboots -Expected 4 -Message 'Replacing the original configuration path after validation must not alter the SYSTEM configuration artifact.'

    @"
@{
    InstallerDirectory    = 'D:\Staged-VDA'
    InstallArguments      = '/quiet /noreboot /noresume /controllers "ddc01.example.org ddc02.example.org"'
    StateDirectory        = 'C:\ProgramData\Citrix-VDA-Update'
    TaskName              = 'Citrix VDA Update Orchestrator'
    AdminStatusDirectory  = ''
    PvsAgentDirectory     = 'C:\ProgramData\Citrix\PvsAgent'
    MaxUninstallAttempts  = 2
    MaxPvsCleanupAttempts = 2
    MaxInstallAttempts    = 2
    MaxReboots            = 4
    ProcessTimeoutMinutes = 90
    RebootDelaySeconds    = 60
    NoReboot              = `$true
}
"@ | Set-Content -LiteralPath $temporaryConfig -Encoding UTF8

    $customConfig = Get-VdaConfiguration -Path $temporaryConfig
    Assert-Equal -Actual $customConfig.InstallerDirectory -Expected 'D:\Staged-VDA' -Message 'External configuration override.'
    Assert-Equal -Actual $customConfig.TaskName -Expected 'Citrix VDA Update Orchestrator' -Message 'Fixed task name for collision safety.'
    Assert-Equal -Actual $customConfig.MaxReboots -Expected 4 -Message 'External numeric configuration override.'
    Assert-True -Condition ([bool]$customConfig.NoReboot) -Message 'External boolean configuration override.'

    '@{ MaxReboots = +4 }' | Set-Content -LiteralPath $signedPositiveConfig -Encoding UTF8
    $signedPositiveConfiguration = Get-VdaConfiguration -Path $signedPositiveConfig
    Assert-Equal -Actual $signedPositiveConfiguration.MaxReboots -Expected 4 -Message 'A syntactically signed positive integer literal must remain accepted without allowing coercive unary expressions.'

    "@{ PvsAgentDirectory = 'C:\Not-The-Citrix-PvsAgent-Directory' }" | Set-Content -LiteralPath $unsafeCleanupConfig -Encoding UTF8
    $unsafeCleanupRejected = $false
    try {
        Get-VdaConfiguration -Path $unsafeCleanupConfig | Out-Null
    }
    catch {
        $unsafeCleanupRejected = $_.Exception.Message -match 'PvsAgentDirectory'
    }
    Assert-True -Condition $unsafeCleanupRejected -Message 'Configuration must reject a cleanup path outside the fixed PvsAgent safety boundary.'

    "@{ StateDirectory = 'C:\Users\Public\VDA-Update-State' }" | Set-Content -LiteralPath $unsafeStateConfig -Encoding UTF8
    $unsafeStateRejected = $false
    try {
        Get-VdaConfiguration -Path $unsafeStateConfig | Out-Null
    }
    catch {
        $unsafeStateRejected = $_.Exception.Message -match 'StateDirectory'
    }
    Assert-True -Condition $unsafeStateRejected -Message 'Configuration must reject a state directory outside the fixed protected location.'

    "@{ TaskName = 'Unrelated Existing Task' }" | Set-Content -LiteralPath $unsafeTaskConfig -Encoding UTF8
    $unsafeTaskRejected = $false
    try {
        Get-VdaConfiguration -Path $unsafeTaskConfig | Out-Null
    }
    catch {
        $unsafeTaskRejected = $_.Exception.Message -match 'TaskName'
    }
    Assert-True -Condition $unsafeTaskRejected -Message 'Configuration must reject task names that could replace unrelated scheduled tasks.'

    "@{ AdminStatusDirectory = 'C:\Users\Public'; AdminStatusLogName = '..\status.log' }" | Set-Content -LiteralPath $unsafeStatusConfig -Encoding UTF8
    $unsafeStatusRejected = $false
    try {
        Get-VdaConfiguration -Path $unsafeStatusConfig | Out-Null
    }
    catch {
        $unsafeStatusRejected = $_.Exception.Message -match 'AdminStatusDirectory'
    }
    Assert-True -Condition $unsafeStatusRejected -Message 'Configuration must reject SYSTEM status output outside the protected state directory.'

    "@{ UnexpectedPublicReleaseKey = 'rejected' }" | Set-Content -LiteralPath $unknownKeyConfig -Encoding UTF8
    $unknownKeyRejected = $false
    try {
        Get-VdaConfiguration -Path $unknownKeyConfig | Out-Null
    }
    catch {
        $unknownKeyRejected = $_.Exception.Message -match 'Unknown configuration key'
    }
    Assert-True -Condition $unknownKeyRejected -Message 'Configuration must reject unknown keys rather than silently accepting unreviewed behavior.'

    "@{ SkipSignatureCheck = `$true }" | Set-Content -LiteralPath $signatureBypassConfig -Encoding UTF8
    $signatureBypassRejected = $false
    try {
        Get-VdaConfiguration -Path $signatureBypassConfig | Out-Null
    }
    catch {
        $signatureBypassRejected = $_.Exception.Message -match 'SkipSignatureCheck'
    }
    Assert-True -Condition $signatureBypassRejected -Message 'Public production configuration must not disable Authenticode validation.'

    "@{ NoReboot = 'false' }" | Set-Content -LiteralPath $nonBooleanConfig -Encoding UTF8
    $nonBooleanRejected = $false
    try {
        Get-VdaConfiguration -Path $nonBooleanConfig | Out-Null
    }
    catch {
        $nonBooleanRejected = $_.Exception.Message -match 'Boolean'
    }
    Assert-True -Condition $nonBooleanRejected -Message 'Configuration must reject string values where a Boolean is required.'

    $invalidNumericConfigurations = @(
        @{ Key = 'MaxUninstallAttempts'; Content = "@{ MaxUninstallAttempts = '3' }" },
        @{ Key = 'MaxPvsCleanupAttempts'; Content = '@{ MaxPvsCleanupAttempts = $true }' },
        @{ Key = 'MaxInstallAttempts'; Content = '@{ MaxInstallAttempts = 1.5 }' },
        @{ Key = 'MaxUninstallAttempts'; Content = '@{ MaxUninstallAttempts = 11 }' },
        @{ Key = 'MaxPvsCleanupAttempts'; Content = '@{ MaxPvsCleanupAttempts = 11 }' },
        @{ Key = 'MaxInstallAttempts'; Content = '@{ MaxInstallAttempts = 11 }' },
        @{ Key = 'MaxReboots'; Content = '@{ MaxReboots = 11 }' },
        @{ Key = 'ProcessTimeoutMinutes'; Content = '@{ ProcessTimeoutMinutes = 721 }' },
        @{ Key = 'RebootDelaySeconds'; Content = '@{ RebootDelaySeconds = 3601 }' }
    )
    foreach ($invalidNumericConfiguration in $invalidNumericConfigurations) {
        $invalidNumericConfiguration.Content | Set-Content -LiteralPath $unsafeNumericConfig -Encoding UTF8
        $numericRejected = $false
        try { Get-VdaConfiguration -Path $unsafeNumericConfig | Out-Null }
        catch { $numericRejected = $_.Exception.Message -match [regex]::Escape([string]$invalidNumericConfiguration.Key) }
        Assert-True -Condition $numericRejected -Message "Configuration must reject coercive or excessive value for $($invalidNumericConfiguration.Key)."
    }

    ('@{}' + "`n#" + ('x' * 70000)) | Set-Content -LiteralPath $oversizedConfig -Encoding UTF8
    $oversizedConfigRejected = $false
    try { Get-VdaConfiguration -Path $oversizedConfig | Out-Null }
    catch { $oversizedConfigRejected = $_.Exception.Message -match 'too large' }
    Assert-True -Condition $oversizedConfigRejected -Message 'Configuration files larger than the fail-closed size limit must be rejected.'

    if ($canCreateSymbolicLinks) {
        $null = New-Item -ItemType Directory -Path $configReparseRoot -Force
        $configReparseTarget = Join-Path $configReparseRoot 'target.psd1'
        $configReparseLink = Join-Path $configReparseRoot 'linked.psd1'
        '@{}' | Set-Content -LiteralPath $configReparseTarget -Encoding UTF8
        $null = New-Item -ItemType SymbolicLink -Path $configReparseLink -Target $configReparseTarget -ErrorAction Stop
        $configReparseRejected = $false
        try { Get-VdaConfiguration -Path $configReparseLink | Out-Null }
        catch { $configReparseRejected = $_.Exception.Message -match 'regular no-follow|reparse' }
        Assert-True -Condition $configReparseRejected -Message 'Configuration input must reject reparse-point files.'
    }

    '@{ MaxReboots = $(Get-Random) }' | Set-Content -LiteralPath $dynamicConfig -Encoding UTF8
    $dynamicConfigRejected = $false
    try { Get-VdaConfiguration -Path $dynamicConfig | Out-Null }
    catch { $dynamicConfigRejected = $_.Exception.Message -match 'dynamic|unsafe' }
    Assert-True -Condition $dynamicConfigRejected -Message 'Configuration data must reject dynamic PowerShell expressions.'

    $coerciveLiteralLookalikes = @(
        "@{ NoReboot = [bool]'false' }",
        "@{ NoReboot = [bool]0 }",
        "@{ MaxReboots = [int]'4' }",
        '@{ MaxReboots = [int](1 + 3) }',
        '@{ MaxReboots = (4) }',
        "@{ InstallerDirectory = [string]'C:\VDA-Installer' }",
        '@{ InstallerDirectory = "$env:TEMP" }',
        '@{ ("Max" + "Reboots") = 4 }'
    )
    foreach ($coerciveLiteralLookalike in $coerciveLiteralLookalikes) {
        $coerciveLiteralLookalike | Set-Content -LiteralPath $dynamicConfig -Encoding UTF8
        $coerciveLiteralRejected = $false
        try { Get-VdaConfiguration -Path $dynamicConfig | Out-Null }
        catch { $coerciveLiteralRejected = $_.Exception.Message -match 'dynamic|unsafe|literal' }
        Assert-True -Condition $coerciveLiteralRejected -Message "Configuration data must reject coercive AST expression: $coerciveLiteralLookalike"
    }

    "@{ MaxReboots = 4 }`nWrite-Output 'unexpected statement'" | Set-Content -LiteralPath $multiStatementConfig -Encoding UTF8
    $multiStatementRejected = $false
    try { Get-VdaConfiguration -Path $multiStatementConfig | Out-Null }
    catch { $multiStatementRejected = $_.Exception.Message -match 'exactly one literal hashtable' }
    Assert-True -Condition $multiStatementRejected -Message 'Configuration data must reject additional PowerShell statements.'

    Assert-True -Condition (Test-VdaAllowedSignerIdentity -SimpleName 'Citrix Systems, Inc.') -Message 'Exact Citrix publisher identity must be accepted.'
    Assert-True -Condition (Test-VdaAllowedSignerIdentity -SimpleName 'Cloud Software Group, Inc.') -Message 'Exact Cloud Software Group publisher identity must be accepted.'
    Assert-True -Condition (-not (Test-VdaAllowedSignerIdentity -SimpleName 'Unrelated Citrix Systems Support')) -Message 'Publisher substring lookalikes must be rejected.'

    $trustedCacheRoots = @(
        'C:\ProgramData\Citrix\XenDesktopSetup',
        'C:\Program Files\Citrix\XenDesktopVdaSetup'
    )
    Assert-True -Condition (Test-VdaPathWithinRoots -Path 'C:\ProgramData\Citrix\XenDesktopSetup\XenDesktopVdaSetup.exe' -AllowedRoots $trustedCacheRoots) -Message 'Canonical Citrix cache launcher path must be accepted.'
    Assert-True -Condition (-not (Test-VdaPathWithinRoots -Path 'C:\ProgramData\CitrixEvil\XenDesktopSetup\XenDesktopVdaSetup.exe' -AllowedRoots $trustedCacheRoots)) -Message 'Lexical prefix lookalike cache paths must be rejected.'
    Assert-True -Condition (-not (Test-VdaPathWithinRoots -Path 'C:\Users\Public\XenDesktopVdaSetup.exe' -AllowedRoots $trustedCacheRoots)) -Message 'Cached launchers outside fixed Citrix roots must be rejected.'

    $savedSystemRoot = $env:SystemRoot
    $env:SystemRoot = 'C:\Windows'
    $taskPaths = @{
        ScriptCopy = 'C:\ProgramData\Citrix-VDA-Update\Task\VDA-Update-Orchestrator.ps1'
        ConfigCopy = 'C:\ProgramData\Citrix-VDA-Update\Task\vda-update.config.psd1'
    }
    $taskHandoffNonce = '0123456789abcdef0123456789abcdef'
    $taskArguments = New-VdaScheduledTaskArguments -Paths $taskPaths -HandoffNonce $taskHandoffNonce
    $expectedTaskArguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action Run -ConfigPath "{1}" -HandoffNonce "{2}"' -f `
        $taskPaths.ScriptCopy, $taskPaths.ConfigCopy, $taskHandoffNonce
    Assert-Equal -Actual $taskArguments -Expected $expectedTaskArguments -Message 'Scheduled task arguments must carry the exact nonce-bound runtime-root handoff request.'
    $invalidHandoffNonceRejected = $false
    try { New-VdaScheduledTaskArguments -Paths $taskPaths -HandoffNonce 'not-a-nonce' | Out-Null }
    catch { $invalidHandoffNonceRejected = $_.Exception.Message -match 'handoff nonce' }
    Assert-True -Condition $invalidHandoffNonceRejected -Message 'Scheduled task construction must reject malformed handoff nonces.'
    $ownedAction = [pscustomobject]@{
        Execute = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        Arguments = $taskArguments
    }
    $ownedPrincipal = [pscustomobject]@{
        UserId = 'SYSTEM'
        RunLevel = 'Highest'
        LogonType = 'ServiceAccount'
    }
    $ownedBootTrigger = [pscustomobject]@{
        CimClass = [pscustomobject]@{ CimClassName = 'MSFT_TaskBootTrigger' }
        Enabled = $true
    }
    $ownedPollTrigger = [pscustomobject]@{
        CimClass = [pscustomobject]@{ CimClassName = 'MSFT_TaskTimeTrigger' }
        Enabled = $true
        Repetition = [pscustomobject]@{ Interval = 'PT10M'; Duration = 'P7D' }
    }
    $ownedSettings = [pscustomobject]@{
        MultipleInstances = 'IgnoreNew'
        DisallowStartIfOnBatteries = $false
        StopIfGoingOnBatteries = $false
        StartWhenAvailable = $true
        ExecutionTimeLimit = 'PT4H'
        RestartCount = 3
        RestartInterval = 'PT5M'
    }
    $ownedTask = [pscustomobject]@{
        Actions = @($ownedAction)
        Principal = $ownedPrincipal
        Triggers = @($ownedBootTrigger, $ownedPollTrigger)
        Settings = $ownedSettings
    }
    Assert-True -Condition (Test-VdaScheduledTaskOwnership -Task $ownedTask -Paths $taskPaths) -Message 'Exact orchestrator scheduled-task identity must be recognized.'

    $extraActionTask = [pscustomobject]@{
        Actions = @($ownedAction, [pscustomobject]@{ Execute = 'C:\Windows\System32\cmd.exe'; Arguments = '/c whoami' })
        Principal = $ownedPrincipal
        Triggers = @($ownedBootTrigger, $ownedPollTrigger)
        Settings = $ownedSettings
    }
    Assert-True -Condition (-not (Test-VdaScheduledTaskOwnership -Task $extraActionTask -Paths $taskPaths)) -Message 'A task with an additional action must never be owned or removed.'

    $wrongPrincipalTask = [pscustomobject]@{
        Actions = @($ownedAction)
        Principal = [pscustomobject]@{ UserId = 'Users'; RunLevel = 'Highest'; LogonType = 'ServiceAccount' }
        Triggers = @($ownedBootTrigger, $ownedPollTrigger)
        Settings = $ownedSettings
    }
    Assert-True -Condition (-not (Test-VdaScheduledTaskOwnership -Task $wrongPrincipalTask -Paths $taskPaths)) -Message 'A task with an unexpected principal must never be owned or removed.'

    $suffixActionTask = [pscustomobject]@{
        Actions = @([pscustomobject]@{ Execute = $ownedAction.Execute; Arguments = $taskArguments + ' -Unexpected extra' })
        Principal = $ownedPrincipal
        Triggers = @($ownedBootTrigger, $ownedPollTrigger)
        Settings = $ownedSettings
    }
    Assert-True -Condition (-not (Test-VdaScheduledTaskOwnership -Task $suffixActionTask -Paths $taskPaths)) -Message 'Substring-compatible but non-exact task arguments must be rejected.'

    $extraTriggerTask = [pscustomobject]@{
        Actions = @($ownedAction)
        Principal = $ownedPrincipal
        Triggers = @($ownedBootTrigger, $ownedPollTrigger, $ownedBootTrigger)
        Settings = $ownedSettings
    }
    Assert-True -Condition (-not (Test-VdaScheduledTaskOwnership -Task $extraTriggerTask -Paths $taskPaths)) -Message 'A task with an additional trigger must never be treated as owned.'

    $unsafeSettingsTask = [pscustomobject]@{
        Actions = @($ownedAction)
        Principal = $ownedPrincipal
        Triggers = @($ownedBootTrigger, $ownedPollTrigger)
        Settings = [pscustomobject]@{
            MultipleInstances = 'Parallel'
            DisallowStartIfOnBatteries = $false
            StopIfGoingOnBatteries = $false
            StartWhenAvailable = $true
            ExecutionTimeLimit = 'PT4H'
            RestartCount = 3
            RestartInterval = 'PT5M'
        }
    }
    Assert-True -Condition (-not (Test-VdaScheduledTaskOwnership -Task $unsafeSettingsTask -Paths $taskPaths)) -Message 'Unexpected task settings must fail ownership verification.'
    $env:SystemRoot = $savedSystemRoot

    Assert-VdaPayloadDirectory -Path 'C:\ProgramData\Citrix-VDA-Update\Payload\20260730-120000-test'
    $unsafePayloadRejected = $false
    try {
        Assert-VdaPayloadDirectory -Path 'C:\ProgramData\Citrix-VDA-Update-Evil\Payload\payload.exe'
    }
    catch {
        $unsafePayloadRejected = $_.Exception.Message -match 'Payload directory'
    }
    Assert-True -Condition $unsafePayloadRejected -Message 'Persisted installer paths must remain inside the protected payload root.'

    $traversalPayloadRejected = $false
    try {
        Assert-VdaPayloadDirectory -Path 'C:\ProgramData\Citrix-VDA-Update\Payload\staged\..\..\..\Users\Public'
    }
    catch {
        $traversalPayloadRejected = $_.Exception.Message -match 'Payload directory'
    }
    Assert-True -Condition $traversalPayloadRejected -Message 'Persisted installer paths containing traversal segments must not escape the protected payload root.'

    $invokeRunDefinition = (Get-Command Invoke-VdaUpdateRun -ErrorAction Stop).Definition
    $detectComparisonIndex = $invokeRunDefinition.IndexOf('$comparison -ge 0')
    $detectBrokerIndex = $invokeRunDefinition.IndexOf('Assert-VdaBrokerAgentRunning', $detectComparisonIndex)
    $detectCompleteIndex = $invokeRunDefinition.IndexOf('Complete-VdaUpdate', $detectComparisonIndex)
    Assert-True -Condition (
        $detectComparisonIndex -ge 0 -and
        $detectBrokerIndex -gt $detectComparisonIndex -and
        $detectBrokerIndex -lt $detectCompleteIndex
    ) -Message 'Detect must verify BrokerAgent before completing an equal-or-newer VDA run.'

    $invalidState = New-VdaState
    $invalidState['UnexpectedStateKey'] = 'must fail closed'
    $invalidState | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $invalidStateFile -Encoding UTF8
    $unknownStateKeyRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $unknownStateKeyRejected = $_.Exception.Message -match 'Unknown state key' }
    Assert-True -Condition $unknownStateKeyRejected -Message 'Persistent state must reject unknown fields rather than silently accepting tampered input.'

    $invalidState = New-VdaState
    $invalidState.Remove('SchemaVersion')
    $invalidState | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $invalidStateFile -Encoding UTF8
    $missingStateKeyRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $missingStateKeyRejected = $_.Exception.Message -match 'missing required key' }
    Assert-True -Condition $missingStateKeyRejected -Message 'Persistent state must reject missing required fields.'

    '{not valid json' | Set-Content -LiteralPath $invalidStateFile -Encoding UTF8
    $malformedStateRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $malformedStateRejected = $_.Exception.Message -match 'JSON is invalid' }
    Assert-True -Condition $malformedStateRejected -Message 'Persistent state must reject malformed JSON.'

    ('x' * (1MB + 1)) | Set-Content -LiteralPath $invalidStateFile -Encoding ASCII
    $oversizedStateRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $oversizedStateRejected = $_.Exception.Message -match '1 MiB safety limit' }
    Assert-True -Condition $oversizedStateRejected -Message 'Persistent state must reject files beyond its size limit.'

    $invalidState = New-VdaState
    $invalidState.StartedAt = 'not-an-iso-timestamp'
    $invalidState | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $invalidStateFile -Encoding UTF8
    $invalidTimestampRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $invalidTimestampRejected = $_.Exception.Message -match 'ISO 8601 timestamp' }
    Assert-True -Condition $invalidTimestampRejected -Message 'Persistent state must reject invalid timestamps.'

    $invalidState = New-VdaState
    $invalidState.Phase = 'RunArbitraryPhase'
    $invalidState | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $invalidStateFile -Encoding UTF8
    $invalidStatePhaseRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $invalidStatePhaseRejected = $_.Exception.Message -match 'Phase' }
    Assert-True -Condition $invalidStatePhaseRejected -Message 'Persistent state must reject unknown phases.'

    $invalidState = New-VdaState
    $invalidState.RebootCount = '0'
    $invalidState | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $invalidStateFile -Encoding UTF8
    $invalidStateTypeRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $invalidStateTypeRejected = $_.Exception.Message -match 'RebootCount' }
    Assert-True -Condition $invalidStateTypeRejected -Message 'Persistent numeric state must reject string coercion.'

    $invalidState = New-VdaState
    $invalidState.InstallerPath = 'C:\ProgramData\Citrix-VDA-Update\Payload\staged\..\..\..\Users\Public\payload.exe'
    $invalidState | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $invalidStateFile -Encoding UTF8
    $invalidStateInstallerRejected = $false
    try { Read-VdaState -Path $invalidStateFile | Out-Null }
    catch { $invalidStateInstallerRejected = $_.Exception.Message -match 'InstallerPath' }
    Assert-True -Condition $invalidStateInstallerRejected -Message 'Persistent state must reject installer paths escaping the fixed payload root.'

    if ($canCreateSymbolicLinks) {
        $null = New-Item -ItemType Directory -Path $reparseTestRoot -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $reparseTestRoot 'RegularChild') -Force
        Assert-NoReparsePointsBelow -Path $reparseTestRoot
        $linkTarget = Join-Path $reparseTestRoot 'LinkTarget'
        $null = New-Item -ItemType Directory -Path $linkTarget -Force
        $null = New-Item -ItemType SymbolicLink -Path (Join-Path $reparseTestRoot 'LinkedChild') -Target $linkTarget -ErrorAction Stop
        $reparseRejected = $false
        try {
            Assert-NoReparsePointsBelow -Path $reparseTestRoot
        }
        catch {
            $reparseRejected = $_.Exception.Message -match 'reparse point'
        }
        Assert-True -Condition $reparseRejected -Message 'Recursive cleanup guard must reject descendant reparse points.'

        $null = New-Item -ItemType Directory -Path $ancestorReparseRoot -Force
        $trustedAncestor = Join-Path $ancestorReparseRoot 'TrustedAncestor'
        $null = New-Item -ItemType Directory -Path $trustedAncestor -Force
        $linkedAncestor = Join-Path $ancestorReparseRoot 'LinkedAncestor'
        $null = New-Item -ItemType SymbolicLink -Path $linkedAncestor -Target $trustedAncestor -ErrorAction Stop
        $ancestorReparseRejected = $false
        try {
            Assert-NoReparsePointsInAncestors -Path (Join-Path $linkedAncestor 'Child')
        }
        catch {
            $ancestorReparseRejected = $_.Exception.Message -match 'ancestor reparse point'
        }
        Assert-True -Condition $ancestorReparseRejected -Message 'Protected state guard must reject reparse points in parent components.'
    }

    function Assert-VdaRuntimeRootGuardHeld {}
    function Assert-NoReparsePointsInAncestors { param([string]$Path) }
    function Assert-VdaFileSystemObjectAclProtected { param([string]$Path) }
    function Write-VdaAdminStatus { param([hashtable]$State) }

    $null = New-Item -ItemType Directory -Path $stateReplacementRoot -Force
    $replacementStatePath = Join-Path $stateReplacementRoot 'state.json'
    $firstReplacementState = New-VdaState
    $firstReplacementState.LastMessage = 'first state'
    Save-VdaState -State $firstReplacementState -Path $replacementStatePath
    $secondReplacementState = New-VdaState
    $secondReplacementState.LastMessage = 'second state'
    Save-VdaState -State $secondReplacementState -Path $replacementStatePath
    $persistedReplacementState = Read-VdaState -Path $replacementStatePath
    Assert-Equal -Actual $persistedReplacementState.LastMessage -Expected 'second state' -Message 'Existing state must be atomically replaced under Windows PowerShell 5.1.'
    $replacementArtifacts = @(
        Get-ChildItem -LiteralPath $stateReplacementRoot -Force |
            Where-Object { $_.Name -match '^state\.json\..+\.(?:tmp|bak)$' }
    )
    Assert-Equal -Actual $replacementArtifacts.Count -Expected 0 -Message 'Atomic state replacement must remove temporary and backup files.'
}
finally {
    Remove-Item -LiteralPath $temporaryConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $unsafeCleanupConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $unsafeStateConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $unsafeTaskConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $unsafeStatusConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $unknownKeyConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $signatureBypassConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $nonBooleanConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $unsafeNumericConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $oversizedConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $configReparseRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $dynamicConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $signedPositiveConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $multiStatementConfig -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $mutableConfigSource -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $mutableScriptSource -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $invalidStateFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $preInitializationLog -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $reparseTestRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $ancestorReparseRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $trustedArtifactRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $stateReplacementRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Public VDA orchestrator tests passed.'
