<#
.SYNOPSIS
Deinstalliert einen alten Citrix VDA und installiert den aktuellen VDA reboot-fest.

.DESCRIPTION
Zustandsbasierter Orchestrator fuer Windows-Workstation-VDAs. Das Skript:

- prueft den neuen Installer vor der Deinstallation,
- erkennt den installierten VDA ueber die Uninstall-Registry,
- verwendet den von Citrix gecachten XenDesktopVdaSetup-Uninstaller,
- ueberwacht Setup-Prozesse mit Fortschrittsmeldungen und Timeout,
- behandelt Citrix-Returncodes und ausstehende Neustarts,
- setzt Installationen nach einem Neustart ueber den Citrix-Setup-Cache fort,
- uebernimmt und entfernt alte C:\ProgramData\Citrix\PvsAgent-Restdateien,
- verifiziert Zielversion und Citrix Desktop Service,
- ueberlebt Neustarts durch eine geplante SYSTEM-Aufgabe.

Gemeinsame Ordner wie C:\Program Files\Citrix werden nicht pauschal geloescht,
damit Citrix Workspace App und andere Citrix-Komponenten erhalten bleiben.

.PARAMETER Action
Start: Konfiguration/Zustand anlegen, SYSTEM-Aufgabe registrieren und starten.
Run: Einen Orchestrator-Lauf ausfuehren (wird von der SYSTEM-Aufgabe verwendet).
Status: Aktuellen Zustand und die letzten Logzeilen ausgeben.
RemoveTask: Nur die geplante Aufgabe entfernen.

.EXAMPLE
.\VDA-Update-Orchestrator.ps1 -Action Start -ConfigPath .\vda-update.config.psd1

.EXAMPLE
.\VDA-Update-Orchestrator.ps1 -Action Status -ConfigPath .\vda-update.config.psd1

.NOTES
Muss fuer Action Start und Run als Administrator oder SYSTEM ausgefuehrt werden.
Kompatibel mit Windows PowerShell 5.1.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateSet('Start', 'Run', 'Status', 'RemoveTask')]
    [string]$Action = 'Start',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$ConfigPath = (Join-Path -Path $PSScriptRoot -ChildPath 'vda-update.config.psd1'),

    [Parameter()]
    [AllowEmptyString()]
    [ValidateScript({ [string]::IsNullOrEmpty($_) -or $_ -cmatch '^[a-f0-9]{32}$' })]
    [string]$HandoffNonce = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:VdaBootstrapLog = 'C:\ProgramData\Citrix-VDA-Update\Logs\Citrix-VDA-Update-Bootstrap.log'
$script:VdaRuntimeInitialized = $false
$script:VdaRuntimeRootGuard = $null
$script:VdaExecutingScriptContent = $MyInvocation.MyCommand.ScriptBlock.ToString()

function Write-VdaBootstrapLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [Parameter()]
        [ValidateSet('INFO', 'ERROR')]
        [string]$Level = 'INFO'
    )

    if (-not $script:VdaRuntimeInitialized) {
        return
    }

    try {
        $bootstrapDirectory = Split-Path -Parent $script:VdaBootstrapLog
        if (-not (Test-Path -LiteralPath $bootstrapDirectory -PathType Container)) {
            $null = New-Item -Path $bootstrapDirectory -ItemType Directory -Force
        }
        $processBitness = if ([Environment]::Is64BitProcess) { '64-Bit' } else { '32-Bit' }
        $bootstrapLine = '{0} [{1}] PID={2} Bitness={3} Action={4} {5}' -f `
            (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), `
            $Level, `
            $PID, `
            $processBitness, `
            $Action, `
            $Message
        Add-Content -LiteralPath $script:VdaBootstrapLog -Value $bootstrapLine -Encoding UTF8
    }
    catch {
        # Bootstrap-Logging darf den eigentlichen Start nicht verhindern.
    }
}

# ============================================================================
# KONFIGURATION
# ============================================================================
function Get-DefaultVdaConfiguration {
    return @{
        # Store the Citrix-signed VDA installer here before starting the upgrade.
        InstallerDirectory    = 'C:\VDA-Installer'
        # Add site-specific Citrix options, such as /controllers, in the external config file.
        InstallArguments      = '/quiet /noreboot /noresume'

        StateDirectory        = 'C:\ProgramData\Citrix-VDA-Update'
        TaskName              = 'Citrix VDA Update Orchestrator'
        # Optional directory for a compact human-readable status file. Leave empty by default.
        AdminStatusDirectory  = ''
        AdminStatusLogName    = 'Citrix-VDA-Update-Status.log'
        PvsAgentDirectory     = 'C:\ProgramData\Citrix\PvsAgent'
        MaxUninstallAttempts  = 3
        MaxPvsCleanupAttempts = 3
        MaxInstallAttempts    = 3
        MaxReboots            = 5
        ProcessTimeoutMinutes = 120
        RebootDelaySeconds    = 30

        NoReboot              = $false
    }
}

function ConvertTo-NormalizedWindowsPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    return $Path.Trim().Replace('/', '\').Replace('\\', '\').TrimEnd('\')
}

function ConvertTo-CanonicalWindowsPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $normalized = ConvertTo-NormalizedWindowsPath -Path $Path
    if ($normalized -notmatch '^(?<Drive>[A-Za-z]):\\(?<Tail>.*)$') {
        throw "Only absolute local Windows paths are allowed: '$Path'."
    }

    $segments = New-Object 'System.Collections.Generic.List[string]'
    foreach ($segment in @($Matches.Tail -split '\\')) {
        if ([string]::IsNullOrWhiteSpace($segment) -or $segment -eq '.') {
            continue
        }
        if ($segment -eq '..') {
            if ($segments.Count -eq 0) {
                throw "Windows path escapes its drive root: '$Path'."
            }
            $segments.RemoveAt($segments.Count - 1)
            continue
        }
        if ($segment.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
            throw "Windows path contains an invalid component: '$Path'."
        }
        $segments.Add($segment)
    }

    $drive = $Matches.Drive.ToUpperInvariant()
    if ($segments.Count -eq 0) {
        return "$drive`:"
    }
    return "$drive`:\$($segments -join '\')"
}

function Test-VdaPathWithinRoots {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string[]]$AllowedRoots
    )

    try {
        $candidate = ConvertTo-CanonicalWindowsPath -Path $Path
        foreach ($rootPath in $AllowedRoots) {
            $root = ConvertTo-CanonicalWindowsPath -Path $rootPath
            if ($candidate.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
                $candidate.StartsWith($root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
    }
    catch {
        return $false
    }
    return $false
}

function Test-VdaConfigurationLiteralExpressionAst {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Management.Automation.Language.ExpressionAst]$Expression
    )

    if ($Expression -is [Management.Automation.Language.StringConstantExpressionAst]) {
        return $true
    }
    if ($Expression -is [Management.Automation.Language.ExpandableStringExpressionAst]) {
        return @($Expression.NestedExpressions).Count -eq 0
    }
    if ($Expression -is [Management.Automation.Language.ConstantExpressionAst]) {
        return $Expression.Value -is [int]
    }
    if ($Expression -is [Management.Automation.Language.VariableExpressionAst]) {
        return -not $Expression.Splatted -and
            [string]$Expression.VariablePath.UserPath -cin @('true', 'false')
    }
    return $false
}

function Assert-VdaLiteralConfigurationHashtableAst {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Management.Automation.Language.HashtableAst]$Hashtable
    )

    foreach ($pair in $Hashtable.KeyValuePairs) {
        $keyExpression = $pair.Item1
        $keyIsLiteral = $keyExpression -is [Management.Automation.Language.StringConstantExpressionAst] -or
            ($keyExpression -is [Management.Automation.Language.ExpandableStringExpressionAst] -and
                @($keyExpression.NestedExpressions).Count -eq 0)
        if (-not $keyIsLiteral) {
            throw 'Configuration data file contains a dynamic or unsafe hashtable key.'
        }
        $keyName = [string]$keyExpression.Value

        $valuePipeline = $pair.Item2
        if ($valuePipeline -isnot [Management.Automation.Language.PipelineAst] -or
            $valuePipeline.PipelineElements.Count -ne 1 -or
            $valuePipeline.PipelineElements[0] -isnot [Management.Automation.Language.CommandExpressionAst] -or
            -not (Test-VdaConfigurationLiteralExpressionAst -Expression $valuePipeline.PipelineElements[0].Expression)) {
            throw "Configuration data file key '$keyName' contains a dynamic or unsafe value expression."
        }
    }
}

function Read-VdaConfigurationDataFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $retainedHandle = $null
    $stream = $null
    $reader = $null
    try {
        if ($env:OS -eq 'Windows_NT') {
            Initialize-VdaNativePathGuard
            $retainedHandle = [VdaSecurity.NoDeletePathGuard]::OpenReadLocked($Path)
            $stream = [IO.FileStream]::new($retainedHandle, [IO.FileAccess]::Read)
        }
        else {
            $stream = [IO.FileStream]::new(
                $Path,
                [IO.FileMode]::Open,
                [IO.FileAccess]::Read,
                [IO.FileShare]::Read
            )
        }

        if ($stream.Length -gt 65536) {
            throw "Configuration file is too large; maximum size is 65536 bytes: $Path"
        }
        $strictUtf8 = [Text.UTF8Encoding]::new($false, $true)
        $reader = [IO.StreamReader]::new($stream, $strictUtf8, $true, 4096, $true)
        $content = $reader.ReadToEnd()
    }
    finally {
        if ($null -ne $reader) {
            $reader.Dispose()
        }
        if ($null -ne $stream) {
            $stream.Dispose()
        }
        elseif ($null -ne $retainedHandle) {
            $retainedHandle.Dispose()
        }
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput(
        $content,
        $Path,
        [ref]$tokens,
        [ref]$parseErrors
    )
    if (@($parseErrors).Count -ne 0) {
        $messages = @($parseErrors | ForEach-Object { $_.Message }) -join '; '
        throw "Configuration data file is invalid: $messages"
    }
    if ($null -ne $ast.BeginBlock -or
        $null -ne $ast.ProcessBlock -or
        @($ast.EndBlock.Statements).Count -ne 1 -or
        ($null -ne $ast.EndBlock.Traps -and $ast.EndBlock.Traps.Count -ne 0)) {
        throw 'Configuration data file must contain exactly one literal hashtable.'
    }

    $pipeline = $ast.EndBlock.Statements[0]
    if ($pipeline -isnot [Management.Automation.Language.PipelineAst] -or
        $pipeline.PipelineElements.Count -ne 1 -or
        $pipeline.PipelineElements[0] -isnot [Management.Automation.Language.CommandExpressionAst] -or
        $pipeline.PipelineElements[0].Expression -isnot [Management.Automation.Language.HashtableAst]) {
        throw 'Configuration data file must contain exactly one literal hashtable.'
    }
    $hashtableAst = $pipeline.PipelineElements[0].Expression
    Assert-VdaLiteralConfigurationHashtableAst -Hashtable $hashtableAst
    try {
        $configurationData = $hashtableAst.SafeGetValue()
    }
    catch {
        throw "Configuration data file contains a dynamic or unsafe expression: $($_.Exception.Message)"
    }
    if ($configurationData -isnot [hashtable]) {
        throw 'Configuration data file did not evaluate to a hashtable.'
    }
    return $configurationData
}

function Get-VdaConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Configuration file was not found: $Path"
    }
    Assert-NoReparsePointsInAncestors -Path $Path
    $configurationFile = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not ($configurationFile -is [IO.FileInfo]) -or
        ($configurationFile.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Configuration must be a regular no-follow file: $Path"
    }
    if ($configurationFile.Length -gt 65536) {
        throw "Configuration file is too large; maximum size is 65536 bytes: $Path"
    }

    $configuration = Get-DefaultVdaConfiguration
    $overrides = Read-VdaConfigurationDataFile -Path $Path
    foreach ($key in $overrides.Keys) {
        if (-not $configuration.ContainsKey($key)) {
            throw "Unknown configuration key '$key' in $Path"
        }
        $configuration[$key] = $overrides[$key]
    }

    foreach ($stringKey in @(
        'InstallerDirectory',
        'InstallArguments',
        'StateDirectory',
        'TaskName',
        'AdminStatusDirectory',
        'AdminStatusLogName',
        'PvsAgentDirectory'
    )) {
        if ($configuration[$stringKey] -isnot [string]) {
            throw "Configuration key '$stringKey' must be a string."
        }
    }
    foreach ($requiredValue in @('InstallerDirectory', 'StateDirectory', 'TaskName', 'AdminStatusLogName', 'PvsAgentDirectory')) {
        if ([string]::IsNullOrWhiteSpace([string]$configuration[$requiredValue])) {
            throw "Configuration key '$requiredValue' must not be empty."
        }
    }
    if (([string]$configuration.InstallerDirectory).Length -gt 1024) {
        throw "Configuration key 'InstallerDirectory' is too long."
    }
    if (([string]$configuration.InstallArguments).Length -gt 8192) {
        throw "Configuration key 'InstallArguments' is too long."
    }

    $integerBounds = @{
        MaxUninstallAttempts  = @(1, 10)
        MaxPvsCleanupAttempts = @(1, 10)
        MaxInstallAttempts    = @(1, 10)
        MaxReboots            = @(1, 10)
        ProcessTimeoutMinutes = @(1, 720)
        RebootDelaySeconds    = @(0, 3600)
    }
    foreach ($integerKey in $integerBounds.Keys) {
        $value = $configuration[$integerKey]
        $minimum = [int]$integerBounds[$integerKey][0]
        $maximum = [int]$integerBounds[$integerKey][1]
        if ($value -isnot [int]) {
            throw "Configuration key '$integerKey' must be an integer."
        }
        if ([int]$value -lt $minimum -or [int]$value -gt $maximum) {
            throw "Configuration key '$integerKey' must be between $minimum and $maximum."
        }
    }
    if ($configuration.NoReboot -isnot [bool]) {
        throw "Configuration key 'NoReboot' must be a Boolean."
    }
    $expectedPvsAgentDirectory = ConvertTo-NormalizedWindowsPath -Path 'C:\ProgramData\Citrix\PvsAgent'
    $configuredPvsAgentDirectory = ConvertTo-NormalizedWindowsPath -Path ([string]$configuration.PvsAgentDirectory)
    if (-not $configuredPvsAgentDirectory.Equals($expectedPvsAgentDirectory, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Configuration key 'PvsAgentDirectory' must remain '$expectedPvsAgentDirectory' to preserve the cleanup safety boundary."
    }
    $expectedStateDirectory = ConvertTo-NormalizedWindowsPath -Path 'C:\ProgramData\Citrix-VDA-Update'
    $configuredStateDirectory = ConvertTo-NormalizedWindowsPath -Path ([string]$configuration.StateDirectory)
    if (-not $configuredStateDirectory.Equals($expectedStateDirectory, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Configuration key 'StateDirectory' must remain '$expectedStateDirectory' because SYSTEM executes copied artifacts from this protected location."
    }
    if ([string]$configuration.TaskName -ne 'Citrix VDA Update Orchestrator') {
        throw "Configuration key 'TaskName' must remain 'Citrix VDA Update Orchestrator' to avoid replacing an unrelated scheduled task."
    }
    $adminStatusDirectory = [string]$configuration.AdminStatusDirectory
    if (-not [string]::IsNullOrWhiteSpace($adminStatusDirectory)) {
        $expectedAdminStatusDirectory = ConvertTo-NormalizedWindowsPath -Path ($expectedStateDirectory + '\AdminStatus')
        $configuredAdminStatusDirectory = ConvertTo-NormalizedWindowsPath -Path $adminStatusDirectory
        if (-not $configuredAdminStatusDirectory.Equals($expectedAdminStatusDirectory, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Configuration key 'AdminStatusDirectory' must be empty or '$expectedAdminStatusDirectory'."
        }
        $adminStatusLogName = [string]$configuration.AdminStatusLogName
        if ([IO.Path]::GetFileName($adminStatusLogName) -ne $adminStatusLogName) {
            throw "Configuration key 'AdminStatusLogName' must be a file name without path components."
        }
    }

    return $configuration
}

function ConvertTo-VdaDataFileLiteral {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [object]$Value
    )

    if ($Value -is [string]) {
        return "'$(([string]$Value).Replace("'", "''"))'"
    }
    if ($Value -is [bool]) {
        if ([bool]$Value) { return '$true' }
        return '$false'
    }
    if ($Value -is [int]) {
        return ([int]$Value).ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    throw "Unsupported validated configuration value type for SYSTEM handoff: $($Value.GetType().FullName)"
}

function ConvertTo-VdaConfigurationDataFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Configuration
    )

    $keys = @(
        'InstallerDirectory',
        'InstallArguments',
        'StateDirectory',
        'TaskName',
        'AdminStatusDirectory',
        'AdminStatusLogName',
        'PvsAgentDirectory',
        'MaxUninstallAttempts',
        'MaxPvsCleanupAttempts',
        'MaxInstallAttempts',
        'MaxReboots',
        'ProcessTimeoutMinutes',
        'RebootDelaySeconds',
        'NoReboot'
    )
    if ($Configuration.Count -ne $keys.Count) {
        throw 'Validated configuration key set changed before SYSTEM handoff.'
    }

    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('@{')
    foreach ($key in $keys) {
        if (-not $Configuration.ContainsKey($key)) {
            throw "Validated configuration is missing key '$key' before SYSTEM handoff."
        }
        $literal = ConvertTo-VdaDataFileLiteral -Value $Configuration[$key]
        $lines.Add(('    {0,-24} = {1}' -f $key, $literal))
    }
    $lines.Add('}')
    return ($lines -join "`r`n") + "`r`n"
}

function Get-VdaSha256Hex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [byte[]]$Bytes
    )

    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        return -join @($sha256.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') })
    }
    finally {
        $sha256.Dispose()
    }
}

function Write-VdaTrustedTaskArtifacts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ScriptPath,

        [Parameter(Mandatory)]
        [string]$ConfigPath,

        [Parameter(Mandatory)]
        [string]$ExecutingScriptContent,

        [Parameter(Mandatory)]
        [hashtable]$Configuration
    )

    if ([string]::IsNullOrWhiteSpace($ExecutingScriptContent)) {
        throw 'The parsed in-memory script content is empty; refusing SYSTEM handoff.'
    }

    $encoding = New-Object Text.UTF8Encoding($false)
    $scriptBytes = $encoding.GetBytes($ExecutingScriptContent)
    $configContent = ConvertTo-VdaConfigurationDataFile -Configuration $Configuration
    $configBytes = $encoding.GetBytes($configContent)

    [IO.File]::WriteAllBytes($ScriptPath, $scriptBytes)
    [IO.File]::WriteAllBytes($ConfigPath, $configBytes)

    foreach ($artifact in @(
        @{ Path = $ScriptPath; ExpectedBytes = $scriptBytes },
        @{ Path = $ConfigPath; ExpectedBytes = $configBytes }
    )) {
        $item = Get-Item -LiteralPath $artifact.Path -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
            -not ($item -is [IO.FileInfo])) {
            throw "Trusted task artifact is not a regular no-follow file: $($item.FullName)"
        }
        $actualBytes = [IO.File]::ReadAllBytes($item.FullName)
        $expectedHash = Get-VdaSha256Hex -Bytes $artifact.ExpectedBytes
        $actualHash = Get-VdaSha256Hex -Bytes $actualBytes
        if ($actualHash -cne $expectedHash) {
            throw "Trusted task artifact changed while being staged: $($item.FullName)"
        }
    }

    $stagedConfiguration = Get-VdaConfiguration -Path $ConfigPath
    foreach ($key in $Configuration.Keys) {
        if ($stagedConfiguration[$key].GetType() -ne $Configuration[$key].GetType() -or
            $stagedConfiguration[$key] -ne $Configuration[$key]) {
            throw "Staged SYSTEM configuration differs from validated in-memory key '$key'."
        }
    }
}

# ============================================================================

function Get-VdaUpdatePaths {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Root
    )

    return @{
        Root        = $Root
        LogDir      = Join-Path $Root 'Logs'
        LogFile     = Join-Path $Root 'Logs\VDA-Update-Orchestrator.log'
        StateDir    = Join-Path $Root 'State'
        StateFile   = Join-Path $Root 'State\state.json'
        TaskDir     = Join-Path $Root 'Task'
        ScriptCopy  = Join-Path $Root 'Task\VDA-Update-Orchestrator.ps1'
        ConfigCopy  = Join-Path $Root 'Task\vda-update.config.psd1'
        HandoffDir  = Join-Path $Root 'Handoff'
        BootstrapDir = Join-Path $Root 'Bootstrap'
        PayloadDir  = Join-Path $Root 'Payload'
    }
}

function Assert-VdaTaskHandoffNonce {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$HandoffNonce
    )

    if ($HandoffNonce -cnotmatch '^[a-f0-9]{32}$') {
        throw 'Scheduled-task handoff nonce must be exactly 32 lowercase hexadecimal characters.'
    }
}

function New-VdaScheduledTaskArguments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce
    )

    Assert-VdaTaskHandoffNonce -HandoffNonce $HandoffNonce
    return '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action Run -ConfigPath "{1}" -HandoffNonce "{2}"' -f `
        $Paths.ScriptCopy, $Paths.ConfigCopy, $HandoffNonce
}

function Test-VdaScheduledTaskOwnership {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Task,

        [Parameter(Mandatory)]
        [hashtable]$Paths
    )

    try {
        $expectedExecutable = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $actions = @($Task.Actions)
        if ($actions.Count -ne 1) {
            return $false
        }

        $principal = $Task.Principal
        if ($null -eq $principal -or
            [string]$principal.UserId -notin @('SYSTEM', 'S-1-5-18') -or
            [string]$principal.RunLevel -ne 'Highest' -or
            [string]$principal.LogonType -ne 'ServiceAccount') {
            return $false
        }

        $action = $actions[0]
        $nonceMatch = [regex]::Match(
            [string]$action.Arguments,
            ' -HandoffNonce "(?<Nonce>[a-f0-9]{32})"$',
            [Text.RegularExpressions.RegexOptions]::CultureInvariant
        )
        if (-not $nonceMatch.Success) {
            return $false
        }
        $expectedArguments = New-VdaScheduledTaskArguments `
            -Paths $Paths `
            -HandoffNonce $nonceMatch.Groups['Nonce'].Value
        if ([string]$action.Execute -ne $expectedExecutable -or
            [string]$action.Arguments -cne $expectedArguments) {
            return $false
        }

        $triggers = @($Task.Triggers)
        if ($triggers.Count -ne 2) {
            return $false
        }
        $bootTriggers = @($triggers | Where-Object { [string]$_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger' })
        $timeTriggers = @($triggers | Where-Object { [string]$_.CimClass.CimClassName -eq 'MSFT_TaskTimeTrigger' })
        if ($bootTriggers.Count -ne 1 -or $timeTriggers.Count -ne 1 -or
            -not [bool]$bootTriggers[0].Enabled -or
            -not [bool]$timeTriggers[0].Enabled -or
            [string]$timeTriggers[0].Repetition.Interval -ne 'PT10M' -or
            [string]$timeTriggers[0].Repetition.Duration -ne 'P7D') {
            return $false
        }

        $settings = $Task.Settings
        $multipleInstances = [string]$settings.MultipleInstances
        if ($null -eq $settings -or
            $multipleInstances -notin @('IgnoreNew', '2') -or
            [bool]$settings.DisallowStartIfOnBatteries -or
            [bool]$settings.StopIfGoingOnBatteries -or
            -not [bool]$settings.StartWhenAvailable -or
            [string]$settings.ExecutionTimeLimit -ne 'PT4H' -or
            [int]$settings.RestartCount -ne 3 -or
            [string]$settings.RestartInterval -ne 'PT5M') {
            return $false
        }
        return $true
    }
    catch {
        return $false
    }
}

function Assert-NoReparsePointsBelow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Reparse point is not allowed: $($root.FullName)"
    }
    if (-not ($root -is [IO.DirectoryInfo])) {
        throw "Expected directory path: $($root.FullName)"
    }

    $directories = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $directories.Push($root)
    while ($directories.Count -gt 0) {
        $current = $directories.Pop()
        foreach ($child in $current.EnumerateFileSystemInfos()) {
            if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Reparse point is not allowed below '$Path': $($child.FullName)"
            }
            if ($child -is [IO.DirectoryInfo]) {
                $directories.Push($child)
            }
        }
    }
}

function Assert-NoReparsePointsInAncestors {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $current = New-Object IO.DirectoryInfo ([IO.Path]::GetFullPath($Path))
    while ($null -ne $current) {
        if ($current.Exists -and (($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Protected path contains an ancestor reparse point: $($current.FullName)"
        }
        $current = $current.Parent
    }
}

function Assert-ExpectedVdaStateDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $expected = ConvertTo-NormalizedWindowsPath -Path 'C:\ProgramData\Citrix-VDA-Update'
    $actual = ConvertTo-NormalizedWindowsPath -Path $Path
    if (-not $actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw "State directory must be the protected path '$expected'; received '$actual'."
    }
}

function Assert-VdaPayloadDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $payloadRoot = ConvertTo-CanonicalWindowsPath -Path 'C:\ProgramData\Citrix-VDA-Update\Payload'
    try {
        $candidate = ConvertTo-CanonicalWindowsPath -Path $Path
    }
    catch {
        throw "Payload directory must remain below the protected root '$payloadRoot'; received '$Path'."
    }
    if (-not (Test-VdaPathWithinRoots -Path $candidate -AllowedRoots @($payloadRoot)) -or
        $candidate.Equals($payloadRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Payload directory must remain below the protected root '$payloadRoot'; received '$candidate'."
    }

    if (Test-Path -LiteralPath $payloadRoot) {
        Assert-NoReparsePointsInAncestors -Path $payloadRoot
        Assert-NoReparsePointsBelow -Path $payloadRoot
    }
    if (Test-Path -LiteralPath $candidate) {
        Assert-NoReparsePointsInAncestors -Path $candidate
        Assert-NoReparsePointsBelow -Path $candidate
    }
}

function Set-ProtectedVdaDirectoryAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if ($env:OS -ne 'Windows_NT') {
        return
    }

    $administratorsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $fullControl = [Security.AccessControl.FileSystemRights]::FullControl
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($administratorsSid)
    $acl.SetAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($administratorsSid, $fullControl, $inheritance, $propagation, $allow)))
    $acl.SetAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $fullControl, $inheritance, $propagation, $allow)))
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop

    $verifiedAcl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if (-not $verifiedAcl.AreAccessRulesProtected) {
        throw "Protected VDA directory still inherits access rules: $Path"
    }
    $ownerSid = ([Security.Principal.NTAccount]$verifiedAcl.Owner).Translate([Security.Principal.SecurityIdentifier]).Value
    if ($ownerSid -ne $administratorsSid.Value -and $ownerSid -ne $systemSid.Value) {
        throw "Protected VDA directory owner is not Administrators or SYSTEM: $ownerSid"
    }
    $expectedSids = @($administratorsSid.Value, $systemSid.Value)
    $rules = @($verifiedAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    foreach ($rule in $rules) {
        if ($rule.AccessControlType -ne $allow -or
            $expectedSids -notcontains $rule.IdentityReference.Value -or
            (($rule.FileSystemRights -band $fullControl) -ne $fullControl)) {
            throw "Protected VDA directory has an unexpected access rule: $($rule.IdentityReference.Value) $($rule.AccessControlType) $($rule.FileSystemRights)"
        }
    }
    foreach ($expectedSid in $expectedSids) {
        if (@($rules | Where-Object { $_.IdentityReference.Value -eq $expectedSid -and (($_.FileSystemRights -band $fullControl) -eq $fullControl) }).Count -eq 0) {
            throw "Protected VDA directory is missing full control for $expectedSid"
        }
    }
}

function Initialize-VdaProtectedRuntimeChildDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter()]
        [object]$RootGuard
    )

    $canonicalRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    $canonicalParent = [IO.Path]::GetFullPath((Split-Path -Parent $Path)).TrimEnd('\', '/')
    if (-not $canonicalParent.Equals($canonicalRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Protected runtime child namespace must be an immediate child of '$canonicalRoot': $Path"
    }

    Assert-NoReparsePointsInAncestors -Path $Path
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $Path -Force
    }
    Assert-NoReparsePointsInAncestors -Path $Path

    if ($env:OS -eq 'Windows_NT') {
        if ($null -eq $RootGuard -or $RootGuard.IsClosed -or $RootGuard.IsInvalid) {
            throw "Retained runtime-root guard is missing while securing protected child namespace: $Path"
        }

        $childGuard = $null
        $verificationGuard = $null
        try {
            try {
                $childGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($Path)
            }
            catch {
                throw "Unable to freeze protected child namespace '$Path' before trusting its ACL: $($_.Exception.Message)"
            }
            Assert-NoReparsePointsInAncestors -Path $Path
            Assert-NoReparsePointsBelow -Path $Path
            Set-ProtectedVdaDirectoryAcl -Path $Path
            Assert-NoReparsePointsInAncestors -Path $Path
            Assert-NoReparsePointsBelow -Path $Path
            $verificationGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($Path)
            $retainedIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($childGuard)
            $currentIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($verificationGuard)
            if (-not $retainedIdentity.Equals($currentIdentity, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Protected child namespace identity changed during initialization: '$Path'."
            }
        }
        finally {
            if ($null -ne $verificationGuard) {
                $verificationGuard.Dispose()
            }
            if ($null -ne $childGuard) {
                $childGuard.Dispose()
            }
        }
        return
    }

    Assert-NoReparsePointsBelow -Path $Path
    Set-ProtectedVdaDirectoryAcl -Path $Path
}

function Initialize-VdaUpdateDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Root
    )

    Assert-ExpectedVdaStateDirectory -Path $Root
    $paths = Get-VdaUpdatePaths -Root $Root
    $candidateRootGuard = $null
    $ownsCandidateRootGuard = $false
    try {
        Assert-NoReparsePointsInAncestors -Path $paths.Root
        if (-not (Test-Path -LiteralPath $paths.Root -PathType Container)) {
            $null = New-Item -Path $paths.Root -ItemType Directory -Force
        }
        Assert-NoReparsePointsInAncestors -Path $paths.Root
        Assert-NoReparsePointsBelow -Path $paths.Root

        if ($env:OS -eq 'Windows_NT') {
            Initialize-VdaNativePathGuard
            if ($null -eq $script:VdaRuntimeRootGuard -or
                $script:VdaRuntimeRootGuard.IsClosed -or
                $script:VdaRuntimeRootGuard.IsInvalid) {
                $candidateRootGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($paths.Root)
                $ownsCandidateRootGuard = $true
            }
            else {
                $candidateRootGuard = $script:VdaRuntimeRootGuard
            }
        }

        Assert-NoReparsePointsInAncestors -Path $paths.Root
        Assert-NoReparsePointsBelow -Path $paths.Root
        Set-ProtectedVdaDirectoryAcl -Path $paths.Root
        foreach ($directory in @($paths.LogDir, $paths.StateDir, $paths.TaskDir, $paths.HandoffDir, $paths.BootstrapDir, $paths.PayloadDir)) {
            Initialize-VdaProtectedRuntimeChildDirectory `
                -Root $paths.Root `
                -Path $directory `
                -RootGuard $candidateRootGuard
        }

        if ($null -ne $candidateRootGuard) {
            $verificationGuard = $null
            try {
                $verificationGuard = New-VdaNoDeletePathGuard -Path $paths.Root
                $retainedIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($candidateRootGuard)
                $currentIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($verificationGuard)
                if (-not $retainedIdentity.Equals($currentIdentity, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Protected runtime root identity changed during initialization: '$($paths.Root)'."
                }
            }
            finally {
                if ($null -ne $verificationGuard) {
                    $verificationGuard.Dispose()
                }
            }
        }

        if ($ownsCandidateRootGuard) {
            $script:VdaRuntimeRootGuard = $candidateRootGuard
            $candidateRootGuard = $null
            $ownsCandidateRootGuard = $false
        }
        $script:VdaRuntimeInitialized = $true
        Write-VdaBootstrapLog -Message "PowerShell hat das Skript aus einem geschuetzten Laufzeitpfad gestartet. ScriptPath='$PSCommandPath', User='$([Security.Principal.WindowsIdentity]::GetCurrent().Name)', HostVersion='$($PSVersionTable.PSVersion)'."

        return $paths
    }
    finally {
        if ($ownsCandidateRootGuard -and $null -ne $candidateRootGuard) {
            $candidateRootGuard.Dispose()
        }
    }
}

function Assert-VdaRuntimeRootGuardHeld {
    [CmdletBinding()]
    param()

    if ($env:OS -ne 'Windows_NT') {
        return
    }
    if ($null -eq $script:VdaRuntimeRootGuard -or
        $script:VdaRuntimeRootGuard.IsClosed -or
        $script:VdaRuntimeRootGuard.IsInvalid) {
        throw 'Protected runtime-root namespace guard is not retained for privileged path use.'
    }
}

function Initialize-VdaTaskHandoffDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Paths
    )

    Assert-VdaRuntimeRootGuardHeld
    Assert-NoReparsePointsInAncestors -Path $Paths.HandoffDir
    if (-not (Test-Path -LiteralPath $Paths.HandoffDir -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $Paths.HandoffDir -Force
    }
    Assert-NoReparsePointsInAncestors -Path $Paths.HandoffDir
    Assert-NoReparsePointsBelow -Path $Paths.HandoffDir
    Set-ProtectedVdaDirectoryAcl -Path $Paths.HandoffDir
}

function Get-VdaTaskHandoffAcknowledgementPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce
    )

    Assert-VdaTaskHandoffNonce -HandoffNonce $HandoffNonce
    return Join-Path $Paths.HandoffDir "$HandoffNonce.json"
}

function Read-VdaLockedUtf8Text {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter()]
        [ValidateRange(1, 65536)]
        [int]$MaximumBytes = 4096
    )

    Initialize-VdaNativePathGuard
    $retainedHandle = $null
    $stream = $null
    $reader = $null
    try {
        $retainedHandle = [VdaSecurity.NoDeletePathGuard]::OpenReadLocked($Path)
        $stream = New-Object IO.FileStream($retainedHandle, [IO.FileAccess]::Read)
        $retainedHandle = $null
        if ($stream.Length -gt $MaximumBytes) {
            throw "Protected handoff acknowledgement exceeds $MaximumBytes bytes: $Path"
        }
        $reader = New-Object IO.StreamReader(
            $stream,
            (New-Object Text.UTF8Encoding($false, $true)),
            $true
        )
        $stream = $null
        return $reader.ReadToEnd()
    }
    finally {
        if ($null -ne $reader) {
            $reader.Dispose()
        }
        elseif ($null -ne $stream) {
            $stream.Dispose()
        }
        elseif ($null -ne $retainedHandle) {
            $retainedHandle.Dispose()
        }
    }
}

function Write-VdaTaskHandoffAcknowledgement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce
    )

    Assert-VdaTaskHandoffNonce -HandoffNonce $HandoffNonce
    Assert-VdaRuntimeRootGuardHeld
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ($currentSid -ne 'S-1-5-18') {
        throw "Scheduled-task handoff acknowledgement must be published by SYSTEM; current SID is '$currentSid'."
    }
    if (-not (Test-Path -LiteralPath $Paths.HandoffDir -PathType Container)) {
        throw "Protected scheduled-task handoff directory is missing: $($Paths.HandoffDir)"
    }
    Assert-NoReparsePointsInAncestors -Path $Paths.HandoffDir
    Assert-NoReparsePointsBelow -Path $Paths.HandoffDir
    Assert-VdaFileSystemObjectAclProtected -Path $Paths.HandoffDir

    $acknowledgementPath = Get-VdaTaskHandoffAcknowledgementPath -Paths $Paths -HandoffNonce $HandoffNonce
    $temporaryPath = Join-Path $Paths.HandoffDir "$HandoffNonce.$PID.tmp"
    if (Test-Path -LiteralPath $temporaryPath) {
        throw "Unexpected scheduled-task handoff temporary file already exists: $temporaryPath"
    }
    if (Test-Path -LiteralPath $acknowledgementPath) {
        $existingAcknowledgement = Get-Item -LiteralPath $acknowledgementPath -Force -ErrorAction Stop
        if (-not ($existingAcknowledgement -is [IO.FileInfo]) -or
            ($existingAcknowledgement.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Scheduled-task handoff acknowledgement is not a regular no-follow file: $acknowledgementPath"
        }
        Assert-VdaFileSystemObjectAclProtected -Path $acknowledgementPath
        Remove-Item -LiteralPath $acknowledgementPath -Force -ErrorAction Stop
    }

    $acknowledgement = [ordered]@{
        SchemaVersion       = 1
        HandoffNonce       = $HandoffNonce
        RuntimeRootIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($script:VdaRuntimeRootGuard)
        ProcessId           = [int]$PID
        SystemSid           = $currentSid
    }
    try {
        [IO.File]::WriteAllText(
            $temporaryPath,
            ($acknowledgement | ConvertTo-Json -Compress),
            (New-Object Text.UTF8Encoding($false, $true))
        )
        $temporaryItem = Get-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        if (-not ($temporaryItem -is [IO.FileInfo]) -or
            ($temporaryItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Scheduled-task handoff temporary file is not a regular no-follow file: $temporaryPath"
        }
        Assert-VdaFileSystemObjectAclProtected -Path $temporaryPath
        Move-Item -LiteralPath $temporaryPath -Destination $acknowledgementPath -ErrorAction Stop
        Assert-NoReparsePointsInAncestors -Path $acknowledgementPath
        Assert-VdaFileSystemObjectAclProtected -Path $acknowledgementPath
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-VdaScheduledTaskByExactName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    # Enumerating with ErrorAction Stop distinguishes a clean absence from a
    # scheduler/CIM failure without relying on localized "not found" text.
    $matches = @(
        Get-ScheduledTask -ErrorAction Stop |
            Where-Object {
                [string]$_.TaskName -ceq $Name -and
                [string]$_.TaskPath -ceq '\'
            }
    )
    if ($matches.Count -gt 1) {
        throw "Multiple root scheduled tasks unexpectedly matched the exact name '$Name'."
    }
    if ($matches.Count -eq 0) {
        return $null
    }
    return $matches[0]
}

function Test-VdaScheduledTaskDisabled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Task
    )

    $enabledProperty = $Task.Settings.PSObject.Properties['Enabled']
    if ($null -ne $enabledProperty) {
        return (-not [bool]$enabledProperty.Value)
    }
    return ([string]$Task.State -eq 'Disabled')
}

function Assert-VdaScheduledTaskHandoffOwnership {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Task,

        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce
    )

    $expectedArguments = New-VdaScheduledTaskArguments -Paths $Paths -HandoffNonce $HandoffNonce
    if (-not (Test-VdaScheduledTaskOwnership -Task $Task -Paths $Paths) -or
        @($Task.Actions).Count -ne 1 -or
        [string]$Task.Actions[0].Arguments -cne $expectedArguments) {
        throw "Scheduled task '$TaskName' changed identity during the protected handoff; refusing to alter an unowned task."
    }
}

function Stop-VdaScheduledTaskAfterFailedHandoff {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce
    )

    $task = Get-VdaScheduledTaskByExactName -Name $TaskName
    if ($null -eq $task) {
        return
    }
    Assert-VdaScheduledTaskHandoffOwnership `
        -Task $task `
        -TaskName $TaskName `
        -Paths $Paths `
        -HandoffNonce $HandoffNonce

    # Prevent startup/repeating triggers from creating a fresh path-resolving
    # process before the caller can release its retained Task namespace guard.
    Disable-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null
    $task = Get-VdaScheduledTaskByExactName -Name $TaskName
    if ($null -eq $task) {
        return
    }
    Assert-VdaScheduledTaskHandoffOwnership `
        -Task $task `
        -TaskName $TaskName `
        -Paths $Paths `
        -HandoffNonce $HandoffNonce

    # Stop is deliberately unconditional. Disabling can expose Disabled state
    # while an already-started instance is still winding down; this cmdlet is
    # idempotent when no instance remains.
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    $stopDeadline = [DateTime]::UtcNow.AddSeconds(30)
    while ($true) {
        $currentTask = Get-VdaScheduledTaskByExactName -Name $TaskName
        if ($null -eq $currentTask) {
            return
        }
        Assert-VdaScheduledTaskHandoffOwnership `
            -Task $currentTask `
            -TaskName $TaskName `
            -Paths $Paths `
            -HandoffNonce $HandoffNonce
        if ([string]$currentTask.State -notin @('Running', 'Queued')) {
            break
        }
        if ([DateTime]::UtcNow -ge $stopDeadline) {
            throw "Timed out stopping disabled owned scheduled task '$TaskName' during protected handoff cleanup."
        }
        Start-Sleep -Milliseconds 100
    }

    Disable-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null
    $disabledTask = Get-VdaScheduledTaskByExactName -Name $TaskName
    if ($null -eq $disabledTask) {
        return
    }
    Assert-VdaScheduledTaskHandoffOwnership `
        -Task $disabledTask `
        -TaskName $TaskName `
        -Paths $Paths `
        -HandoffNonce $HandoffNonce
    if (-not (Test-VdaScheduledTaskDisabled -Task $disabledTask)) {
        throw "Owned scheduled task '$TaskName' did not reach Disabled state during protected handoff cleanup."
    }

    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
    if ($null -ne (Get-VdaScheduledTaskByExactName -Name $TaskName)) {
        throw "Owned scheduled task '$TaskName' remained registered after protected handoff cleanup."
    }
}

function Wait-VdaScheduledTaskHandoff {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce,

        [Parameter()]
        [ValidateRange(1, 300)]
        [int]$TimeoutSeconds = 60
    )

    Assert-VdaTaskHandoffNonce -HandoffNonce $HandoffNonce
    Assert-VdaRuntimeRootGuardHeld
    $acknowledgementPath = Get-VdaTaskHandoffAcknowledgementPath -Paths $Paths -HandoffNonce $HandoffNonce
    $expectedRootIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($script:VdaRuntimeRootGuard)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    try {
        while ([DateTime]::UtcNow -lt $deadline) {
            Assert-VdaRuntimeRootGuardHeld
            if (Test-Path -LiteralPath $acknowledgementPath -PathType Leaf) {
                Assert-NoReparsePointsInAncestors -Path $acknowledgementPath
                Assert-VdaFileSystemObjectAclProtected -Path $acknowledgementPath
                $rawAcknowledgement = Read-VdaLockedUtf8Text -Path $acknowledgementPath
                try {
                    $acknowledgement = $rawAcknowledgement | ConvertFrom-Json -ErrorAction Stop
                }
                catch {
                    throw "Scheduled-task handoff acknowledgement JSON is invalid: $($_.Exception.Message)"
                }
                $expectedProperties = @('HandoffNonce', 'ProcessId', 'RuntimeRootIdentity', 'SchemaVersion', 'SystemSid')
                $actualProperties = @($acknowledgement.PSObject.Properties.Name | Sort-Object)
                if (@(Compare-Object -ReferenceObject $expectedProperties -DifferenceObject $actualProperties).Count -ne 0 -or
                    $acknowledgement.SchemaVersion -isnot [int] -or [int]$acknowledgement.SchemaVersion -ne 1 -or
                    [string]$acknowledgement.HandoffNonce -cne $HandoffNonce -or
                    [string]$acknowledgement.RuntimeRootIdentity -cne $expectedRootIdentity -or
                    $acknowledgement.ProcessId -isnot [int] -or [int]$acknowledgement.ProcessId -le 0 -or
                    [string]$acknowledgement.SystemSid -ne 'S-1-5-18') {
                    throw 'Scheduled-task handoff acknowledgement does not match the guarded SYSTEM child contract.'
                }
                Write-VdaLog `
                    -Message "SYSTEM-Aufgabe hat den geschuetzten Laufzeitpfad uebernommen. ChildPID=$($acknowledgement.ProcessId)." `
                    -LogFile $Paths.LogFile
                return
            }
            Start-Sleep -Milliseconds 100
        }
        throw "Timed out after $TimeoutSeconds seconds waiting for the SYSTEM task to acquire the protected runtime-root guard."
    }
    catch {
        $handoffError = $_.Exception.Message
        Stop-VdaScheduledTaskAfterFailedHandoff `
            -TaskName $TaskName `
            -Paths $Paths `
            -HandoffNonce $HandoffNonce
        throw "$handoffError The owned task was disabled, stopped, and unregistered before releasing the parent runtime-root guard."
    }
}

function Register-VdaScheduledTaskWithProtectedHandoff {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [object]$TaskDefinition,

        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce,

        [Parameter(Mandatory)]
        [Microsoft.Win32.SafeHandles.SafeFileHandle]$TaskNamespaceGuard,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$LogMessages
    )

    Assert-VdaRuntimeRootGuardHeld
    Assert-VdaTaskHandoffNonce -HandoffNonce $HandoffNonce

    $registered = $false
    try {
        Register-ScheduledTask -TaskName $TaskName -InputObject $TaskDefinition -ErrorAction Stop | Out-Null
        $registered = $true

        foreach ($logMessage in $LogMessages) {
            Write-VdaLog -Message $logMessage -LogFile $Paths.LogFile
        }

        Start-VdaScheduledTaskWithHandoff `
            -TaskName $TaskName `
            -Paths $Paths `
            -HandoffNonce $HandoffNonce `
            -TaskNamespaceGuard $TaskNamespaceGuard
    }
    catch {
        $operationError = $_.Exception.Message
        if (-not $registered) {
            $inspection = Get-VdaScheduledTaskByExactName -Name $TaskName
            if ($null -ne $inspection) {
                try {
                    Stop-VdaScheduledTaskAfterFailedHandoff `
                        -TaskName $TaskName `
                        -Paths $Paths `
                        -HandoffNonce $HandoffNonce
                }
                catch {
                    throw "$operationError Protected owned-task cleanup also failed before Task namespace guard release: $($_.Exception.Message)"
                }
            }
            throw "$operationError No owned scheduled task remains; the protected registration was rejected before the Task namespace guard was released."
        }
        try {
            Stop-VdaScheduledTaskAfterFailedHandoff `
                -TaskName $TaskName `
                -Paths $Paths `
                -HandoffNonce $HandoffNonce
        }
        catch {
            throw "$operationError Protected post-registration cleanup also failed before Task namespace guard release: $($_.Exception.Message)"
        }
        throw "$operationError The owned task was disabled, stopped, and unregistered before releasing the Task namespace guard."
    }
}

function Start-VdaScheduledTaskWithHandoff {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [hashtable]$Paths,

        [Parameter(Mandatory)]
        [string]$HandoffNonce,

        [Parameter(Mandatory)]
        [Microsoft.Win32.SafeHandles.SafeFileHandle]$TaskNamespaceGuard
    )

    Assert-VdaTaskHandoffNonce -HandoffNonce $HandoffNonce
    Assert-VdaRuntimeRootGuardHeld
    $verificationGuard = $null
    try {
        $verificationGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($Paths.TaskDir)
        $retainedIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($TaskNamespaceGuard)
        $currentIdentity = [VdaSecurity.NoDeletePathGuard]::GetIdentity($verificationGuard)
        if (-not $retainedIdentity.Equals($currentIdentity, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Retained Task namespace identity changed before scheduled-task start: '$($Paths.TaskDir)'."
        }
    }
    finally {
        if ($null -ne $verificationGuard) {
            $verificationGuard.Dispose()
        }
    }

    try {
        Assert-VdaRuntimeRootGuardHeld
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        Wait-VdaScheduledTaskHandoff `
            -TaskName $TaskName `
            -Paths $Paths `
            -HandoffNonce $HandoffNonce
    }
    catch {
        $startOrHandoffError = $_.Exception.Message
        try {
            Stop-VdaScheduledTaskAfterFailedHandoff `
                -TaskName $TaskName `
                -Paths $Paths `
                -HandoffNonce $HandoffNonce
        }
        catch {
            throw "$startOrHandoffError Protected owned-task cleanup also failed before Task namespace guard release: $($_.Exception.Message)"
        }
        throw "$startOrHandoffError The owned task was disabled, stopped, and unregistered before releasing the Task namespace guard."
    }
}

function Write-VdaLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [Parameter()]
        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO',

        [Parameter()]
        [string]$LogFile = $script:VdaLogFile
    )

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line

    if (-not [string]::IsNullOrWhiteSpace($LogFile)) {
        try {
            $line | Out-File -LiteralPath $LogFile -Encoding utf8 -Append -ErrorAction Stop
        }
        catch {
            Write-Warning "Logdatei konnte nicht geschrieben werden: $($_.Exception.Message)"
        }
    }
}

function Write-VdaAdminStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$State
    )

    try {
        $configuration = $script:VdaConfiguration
        $adminLogDirectory = [string]$configuration.AdminStatusDirectory
        $adminStatusLogName = [string]$configuration.AdminStatusLogName
        if ([string]::IsNullOrWhiteSpace($adminLogDirectory) -or
            [string]::IsNullOrWhiteSpace($adminStatusLogName)) {
            return
        }

        Assert-NoReparsePointsInAncestors -Path $adminLogDirectory
        if (-not (Test-Path -LiteralPath $adminLogDirectory -PathType Container)) {
            $null = New-Item -Path $adminLogDirectory -ItemType Directory -Force
        }
        Assert-NoReparsePointsInAncestors -Path $adminLogDirectory
        Assert-NoReparsePointsBelow -Path $adminLogDirectory
        Set-ProtectedVdaDirectoryAcl -Path $adminLogDirectory

        $phaseInformation = @{
            Detect          = @{ Percent = 10; Text = 'Ausgangslage und Versionen werden geprueft' }
            Uninstall       = @{ Percent = 25; Text = 'Alter Citrix VDA wird deinstalliert' }
            PostUninstall   = @{ Percent = 40; Text = 'Deinstallation wird kontrolliert' }
            CleanupPvsAgent = @{ Percent = 50; Text = 'Alte PvsAgent-Dateien werden sicher entfernt' }
            Install         = @{ Percent = 60; Text = 'Neuer Citrix VDA wird installiert' }
            ResumeInstall   = @{ Percent = 75; Text = 'Citrix-Installation wird fortgesetzt' }
            Verify          = @{ Percent = 90; Text = 'Neue Installation wird verifiziert' }
            AwaitingReboot  = @{ Percent = 50; Text = 'Neustart wurde angefordert' }
            Completed       = @{ Percent = 100; Text = 'VDA-Update erfolgreich abgeschlossen' }
            Failed          = @{ Percent = 0; Text = 'VDA-Update abgebrochen - Administratoraktion erforderlich' }
        }

        $phase = [string]$State.Phase
        $phaseEntry = $phaseInformation[$phase]
        if ($null -eq $phaseEntry) {
            $phaseEntry = @{ Percent = 0; Text = "Unbekannte Phase: $phase" }
        }
        elseif ($phase -eq 'AwaitingReboot') {
            $phaseEntry = switch ([string]$State.NextPhase) {
                'Detect'        { @{ Percent = 10; Text = 'Wartet auf Neustart vor der VDA-Pruefung' } }
                'Uninstall'     { @{ Percent = 20; Text = 'Wartet auf Neustart vor der Deinstallation' } }
                'PostUninstall' { @{ Percent = 35; Text = 'Wartet auf Neustart nach der Deinstallation' } }
                'CleanupPvsAgent' { @{ Percent = 45; Text = 'Wartet auf Neustart vor erneutem PvsAgent-Cleanup' } }
                'Install'       { @{ Percent = 50; Text = 'Wartet auf Neustart vor der Neuinstallation' } }
                'ResumeInstall' { @{ Percent = 75; Text = 'Wartet auf Neustart zur Installationsfortsetzung' } }
                'Verify'        { @{ Percent = 95; Text = 'Wartet auf abschliessenden Neustart' } }
                default         { $phaseEntry }
            }
        }

        $displayStatus = switch ([string]$State.Status) {
            'Completed' { 'ERFOLGREICH' }
            'Failed'    { 'FEHLER' }
            default     { 'IN BEARBEITUNG' }
        }

        $nextStep = [string]$State.NextPhase
        if ([string]::IsNullOrWhiteSpace($nextStep)) {
            $nextStep = '-'
        }
        $oldVersion = [string]$State.OldVersion
        if ([string]::IsNullOrWhiteSpace($oldVersion)) {
            $oldVersion = 'nicht erkannt / nicht installiert'
        }
        $targetVersion = [string]$State.TargetVersion
        if ([string]::IsNullOrWhiteSpace($targetVersion)) {
            $targetVersion = 'wird ermittelt'
        }
        $lastExitCode = [string]$State.LastExitCode
        if ([string]::IsNullOrWhiteSpace($lastExitCode)) {
            $lastExitCode = '-'
        }
        $lastMessage = [string]$State.LastMessage
        if ([string]::IsNullOrWhiteSpace($lastMessage)) {
            $lastMessage = '-'
        }
        $lastError = [string]$State.LastError
        if ([string]::IsNullOrWhiteSpace($lastError)) {
            $lastError = '-'
        }

        $statusLines = @(
            '======================================================================'
            '                     CITRIX VDA UPDATE - STATUS'
            '======================================================================'
            "Computer             : $env:COMPUTERNAME"
            "Letzte Aktualisierung: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
            "Gesamtstatus         : $displayStatus"
            "Fortschritt          : $($phaseEntry.Percent)% - $($phaseEntry.Text)"
            "Aktuelle Phase       : $phase"
            "Naechster Schritt    : $nextStep"
            '----------------------------------------------------------------------'
            "Bisherige VDA-Version: $oldVersion"
            "Zielversion          : $targetVersion"
            "Neustarts            : $($State.RebootCount) / $($configuration.MaxReboots)"
            "Deinstallationsvers. : $($State.UninstallAttempts) / $($configuration.MaxUninstallAttempts)"
            "PvsAgent-Cleanupvers.: $($State.PvsCleanupAttempts) / $($configuration.MaxPvsCleanupAttempts)"
            "Installationsversuche: $($State.InstallAttempts) / $($configuration.MaxInstallAttempts)"
            "Resume-Versuche      : $($State.ResumeAttempts) / $($configuration.MaxInstallAttempts)"
            "Letzter Exitcode     : $lastExitCode"
            "Citrix-Ergebnis      : $($State.LastCitrixResult)"
            '----------------------------------------------------------------------'
            "Letzte Meldung       : $lastMessage"
            "Letzter Fehler       : $lastError"
            '----------------------------------------------------------------------'
            "Technisches Log      : $script:VdaLogFile"
            '======================================================================'
        )

        $adminStatusLog = Join-Path $adminLogDirectory $adminStatusLogName
        $statusLines | Out-File -LiteralPath $adminStatusLog -Encoding utf8 -Force
    }
    catch {
        # Ein nicht beschreibbarer Komfort-Logpfad darf das VDA-Update nicht
        # stoppen. Das technische Log und der Zustandsautomat laufen weiter.
        Write-Warning "Admin-Statuslog konnte nicht aktualisiert werden: $($_.Exception.Message)"
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-OptionalPropertyValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$InputObject,

        [Parameter(Mandatory)]
        [string]$Name
    )

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }

    return $property.Value
}

function ConvertTo-VdaVersion {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }

    if ($Value.Trim() -notmatch '(?<Version>\d+(?:\.\d+){1,3})') {
        return $null
    }

    try {
        return [version]$Matches.Version
    }
    catch {
        return $null
    }
}

function Get-CitrixReleaseNumber {
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowNull()]
        [string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }

    if ($Text -match '(?<!\d)(?<Release>1[89]\d{2}|2\d{3})(?!\d)') {
        return [int]$Matches.Release
    }

    $buildToRelease = @{
        '7.41' = 2603
        '7.40' = 2503
        '7.36' = 2402
        '7.35' = 2311
        '7.34' = 2308
        '7.33' = 2305
        '7.32' = 2303
        '7.31' = 2212
        '7.24' = 2203
    }

    if ($Text -match '(?<!\d)(?<Build>7\.\d{2})(?:\.|$)') {
        $build = $Matches.Build
        if ($buildToRelease.ContainsKey($build)) {
            return [int]$buildToRelease[$build]
        }
    }

    return $null
}

function Compare-VdaProductToPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Product,

        [Parameter(Mandatory)]
        [pscustomobject]$Payload
    )

    # Bei gleicher Versionsfamilie (typischerweise 7.x) auch CUs/Hotfixes
    # vergleichen. Falls Bootstrapper und installiertes Produkt verschiedene
    # Versionsschemata verwenden, auf die Citrix-Releasekennung zurueckfallen.
    if ($null -ne $Product.Version -and $null -ne $Payload.Version -and
        $Product.Version.Major -eq $Payload.Version.Major) {
        return $Product.Version.CompareTo($Payload.Version)
    }

    if ($null -ne $Product.Release -and $null -ne $Payload.Release) {
        return [math]::Sign([int]$Product.Release - [int]$Payload.Release)
    }

    return $null
}

function Get-InstalledVda {
    [CmdletBinding()]
    param()

    $roots = @(
        'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $products = foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) {
            continue
        }

        foreach ($key in (Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            try {
                $entry = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop
                $displayName = [string](Get-OptionalPropertyValue -InputObject $entry -Name 'DisplayName')
                if ($displayName -match '(?i)Workspace|Receiver') {
                    continue
                }
                if ($displayName -notmatch '(?i)Virtual Delivery Agent|Virtual Apps and Desktops|\bVDA\b' -and
                    $key.PSChildName -ne 'Citrix Virtual Desktop Agent') {
                    continue
                }

                $displayVersion = [string](Get-OptionalPropertyValue -InputObject $entry -Name 'DisplayVersion')
                $version = ConvertTo-VdaVersion -Value $displayVersion
                $release = Get-CitrixReleaseNumber -Text "$displayName $displayVersion"

                [pscustomobject]@{
                    DisplayName    = $displayName
                    DisplayVersion = $displayVersion
                    Version        = $version
                    Release        = $release
                    RegistryPath   = [string]$key.PSPath
                }
            }
            catch {
                Write-VdaLog -Level WARN -Message "Registry-Eintrag konnte nicht gelesen werden: $($key.PSPath)"
            }
        }
    }

    $products = @($products)
    if ($products.Count -eq 0) {
        return $null
    }

    return @(
        $products |
            Sort-Object -Property @{ Expression = {
                if ($null -ne $_.Release) { [int]$_.Release } else { 0 }
            }; Descending = $true }, @{ Expression = 'Version'; Descending = $true }
    )[0]
}

function Assert-VdaBrokerAgentRunning {
    [CmdletBinding()]
    param()

    try {
        $brokerService = Get-Service -Name 'BrokerAgent' -ErrorAction Stop
    }
    catch {
        throw "Citrix Desktop Service (BrokerAgent) wurde nicht gefunden oder konnte nicht gelesen werden: $($_.Exception.Message)"
    }
    if ($brokerService.Status -ne 'Running') {
        Write-VdaLog -Level WARN -Message 'Citrix Desktop Service ist nicht gestartet; Startversuch.'
        Start-Service -Name 'BrokerAgent' -ErrorAction Stop
        $brokerService.WaitForStatus('Running', (New-TimeSpan -Seconds 30))
        $brokerService.Refresh()
    }
    if ($brokerService.Status -ne 'Running') {
        throw "Citrix Desktop Service (BrokerAgent) ist nach dem Startversuch nicht im Zustand Running: $($brokerService.Status)"
    }
}

function Test-VdaAllowedSignerIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SimpleName
    )

    return $SimpleName -in @('Citrix Systems, Inc.', 'Cloud Software Group, Inc.')
}

function Get-VdaPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Directory,

        [Parameter(Mandatory)]
        [string]$InstallArguments
    )

    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        throw "Installer-Verzeichnis wurde nicht gefunden: $Directory"
    }

    $patterns = @(
        '^VDAWorkstationSetup(?:_.+)?\.exe$'
        '^VDAWorkstationCoreSetup(?:_.+)?\.exe$'
        '^VDASingleSessionCoreSetup(?:_.+)?\.exe$'
        '^XenDesktopVdaSetup\.exe$'
    )
    $candidateFiles = @(
        Get-ChildItem -LiteralPath $Directory -File -Recurse -ErrorAction Stop |
            Where-Object {
                $name = $_.Name
                @($patterns | Where-Object { $name -match $_ }).Count -gt 0
            }
    )

    if ($candidateFiles.Count -eq 0) {
        throw "Kein unterstuetzter VDA-Workstation-Installer in '$Directory' gefunden."
    }

    # Nicht das Kopier- oder Aenderungsdatum entscheidet: Ein alter Installer
    # kann spaeter in den Ordner kopiert worden sein. Zuerst wird die hoechste
    # Citrix-Releasekennung, dann die hoechste Dateiversion gewaehlt.
    $candidates = @(
        foreach ($candidateFile in $candidateFiles) {
            $candidateVersionInfo = [Diagnostics.FileVersionInfo]::GetVersionInfo($candidateFile.FullName)
            $candidateRawVersion = [string]$candidateVersionInfo.ProductVersion
            if ([string]::IsNullOrWhiteSpace($candidateRawVersion)) {
                $candidateRawVersion = [string]$candidateVersionInfo.FileVersion
            }
            $candidateVersion = ConvertTo-VdaVersion -Value $candidateRawVersion
            $candidateRelease = Get-CitrixReleaseNumber -Text "$($candidateFile.Name) $candidateRawVersion"

            [pscustomobject]@{
                File          = $candidateFile
                RawVersion    = $candidateRawVersion
                Version       = $candidateVersion
                VersionSort   = if ($null -ne $candidateVersion) { $candidateVersion } else { [version]'0.0' }
                Release       = $candidateRelease
                ReleaseSort   = if ($null -ne $candidateRelease) { [int]$candidateRelease } else { 0 }
                LastWriteTime = $candidateFile.LastWriteTimeUtc
            }
        }
    )
    $selectedCandidate = @(
        $candidates |
            Sort-Object -Property `
                @{ Expression = 'ReleaseSort'; Descending = $true },
                @{ Expression = 'VersionSort'; Descending = $true },
                @{ Expression = 'LastWriteTime'; Descending = $true },
                @{ Expression = { $_.File.FullName }; Descending = $false }
    )[0]

    $installer = $selectedCandidate.File
    if ($candidates.Count -gt 1) {
        $ignoredNames = @(
            $candidates |
                Where-Object { $_.File.FullName -ne $installer.FullName } |
                ForEach-Object { "$($_.File.Name) (Release=$($_.Release), Version=$($_.RawVersion))" }
        )
        Write-VdaLog -Level WARN -Message "Mehrere VDA-Installer gefunden. Hoechste erkannte Version wird verwendet: $($installer.Name) (Release=$($selectedCandidate.Release), Version=$($selectedCandidate.RawVersion)). Ignoriert: $($ignoredNames -join '; ')"
    }

    $signature = Get-AuthenticodeSignature -LiteralPath $installer.FullName
    $signer = ''
    $signerSimpleName = ''
    if ($null -ne $signature.SignerCertificate) {
        $signer = [string]$signature.SignerCertificate.Subject
        $signerSimpleName = [string]$signature.SignerCertificate.GetNameInfo(
            [Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
            $false
        )
    }
    if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid) {
        throw "Authenticode-Signatur des Installers ist nicht gueltig: $($signature.Status) - $($signature.StatusMessage)"
    }
    if (-not (Test-VdaAllowedSignerIdentity -SimpleName $signerSimpleName)) {
        throw "Installer ist gueltig signiert, aber der exakte Publisher ist nicht zugelassen: Subject='$signer', SimpleName='$signerSimpleName'."
    }

    $rawVersion = [string]$selectedCandidate.RawVersion
    $version = $selectedCandidate.Version
    $release = $selectedCandidate.Release
    if ($null -eq $version -and $null -eq $release) {
        throw "Zielversion konnte weder aus Dateiversion noch Dateiname bestimmt werden: $($installer.FullName)"
    }

    return [pscustomobject]@{
        InstallerPath   = $installer.FullName
        InstallerName   = $installer.Name
        VersionRaw      = $rawVersion
        Version         = $version
        Release         = $release
        SignatureStatus = [string]$signature.Status
        Signer           = $signer
        Arguments        = $InstallArguments
    }
}

function Copy-VdaInstallerToState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SourceInstallerPath,

        [Parameter(Mandatory)]
        [string]$StateDirectory
    )

    if (-not (Test-Path -LiteralPath $SourceInstallerPath -PathType Leaf)) {
        throw "Installer-Quelldatei fehlt: $SourceInstallerPath"
    }

    Assert-ExpectedVdaStateDirectory -Path $StateDirectory
    Assert-VdaRuntimeRootGuardHeld
    $paths = Get-VdaUpdatePaths -Root $StateDirectory
    $payloadRoot = $paths.PayloadDir
    Assert-NoReparsePointsInAncestors -Path $payloadRoot
    if (-not (Test-Path -LiteralPath $payloadRoot -PathType Container)) {
        throw "Protected payload namespace is missing: $payloadRoot"
    }
    Assert-NoReparsePointsInAncestors -Path $payloadRoot
    Assert-NoReparsePointsBelow -Path $payloadRoot
    Assert-VdaFileSystemObjectAclProtected -Path $payloadRoot

    Initialize-VdaNativePathGuard
    $payloadNamespaceGuard = $null
    try {
        $payloadNamespaceGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($payloadRoot)

        # Eindeutiger Ordner pro Lauf: keine rekursive Loeschung eines alten
        # Payloads erforderlich und Support-Artefakte bleiben nachvollziehbar.
        $stagedDirectory = Join-Path $payloadRoot ((Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $stagedDirectory -ItemType Directory -Force
        Assert-VdaPayloadDirectory -Path $stagedDirectory
        Assert-NoReparsePointsInAncestors -Path $stagedDirectory
        Assert-NoReparsePointsBelow -Path $stagedDirectory
        Set-ProtectedVdaDirectoryAcl -Path $stagedDirectory

        Copy-Item -LiteralPath $SourceInstallerPath -Destination $stagedDirectory -Force

        return $stagedDirectory
    }
    finally {
        if ($null -ne $payloadNamespaceGuard) {
            $payloadNamespaceGuard.Dispose()
        }
    }
}

function Assert-VdaFileSystemObjectAclProtected {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if ($env:OS -ne 'Windows_NT') {
        throw 'ACL integrity validation is available only on Windows.'
    }

    $allowedOwners = @(
        'S-1-5-18',       # SYSTEM
        'S-1-5-32-544',   # Administrators
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464' # TrustedInstaller
    )
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $ownerSid = try {
        ([Security.Principal.NTAccount]$acl.Owner).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    catch {
        [string]$acl.Owner
    }
    if ($ownerSid -notin $allowedOwners) {
        throw "Executable path component has an untrusted owner: '$Path' (Owner='$ownerSid')."
    }

    $dangerousRights = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::CreateFiles -bor
        [Security.AccessControl.FileSystemRights]::CreateDirectories -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    foreach ($rule in $rules) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) {
            continue
        }
        $sid = [string]$rule.IdentityReference.Value
        if ($sid -notin $allowedOwners -and ($rule.FileSystemRights -band $dangerousRights) -ne 0) {
            throw "Executable path component is writable by an untrusted principal: '$Path' (SID='$sid', Rights='$($rule.FileSystemRights)')."
        }
    }
}

function Close-VdaHandleCollection {
    [CmdletBinding()]
    param(
        [Parameter()]
        [object]$Handles
    )

    if ($null -eq $Handles) {
        return
    }
    if ($null -ne $Handles.PSObject.Properties['Count']) {
        for ($index = [int]$Handles.Count - 1; $index -ge 0; $index--) {
            $handle = $Handles[$index]
            if ($null -ne $handle) {
                $handle.Dispose()
            }
        }
        return
    }
    if ($null -ne $Handles) {
        $Handles.Dispose()
    }
}

function New-VdaRetainedDirectoryChain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DirectoryPath
    )

    if ($env:OS -ne 'Windows_NT') {
        throw 'Retained directory-chain validation is available only on Windows.'
    }
    Initialize-VdaNativePathGuard
    $canonicalDirectory = ConvertTo-CanonicalWindowsPath -Path $DirectoryPath
    $volumeRoot = [IO.Path]::GetPathRoot($canonicalDirectory)
    if ([string]::IsNullOrWhiteSpace($volumeRoot)) {
        throw "Directory chain has no volume root: '$DirectoryPath'."
    }
    $relativePath = $canonicalDirectory.Substring($volumeRoot.Length).Trim('\', '/')
    $segments = @($relativePath -split '[\\/]' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($segments.Count -eq 0) {
        throw "Refusing to lease a volume root as a directory chain: '$canonicalDirectory'."
    }

    $guards = New-Object System.Collections.Generic.List[object]
    try {
        $currentPath = $volumeRoot.TrimEnd('\', '/')
        foreach ($segment in $segments) {
            if ($currentPath.EndsWith(':', [StringComparison]::Ordinal)) {
                $currentPath = "$currentPath\$segment"
            }
            else {
                $currentPath = Join-Path $currentPath $segment
            }
            if (-not (Test-Path -LiteralPath $currentPath -PathType Container)) {
                throw "Directory-chain component is missing or not a directory: '$currentPath'."
            }
            $guard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($currentPath)
            $null = $guards.Add($guard)
            $item = Get-Item -LiteralPath $currentPath -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Directory-chain component is a reparse point: '$currentPath'."
            }
        }
        return ,$guards
    }
    catch {
        Close-VdaHandleCollection -Handles $guards
        throw "Unable to freeze retained no-follow directory chain '$canonicalDirectory': $($_.Exception.Message)"
    }
}

function Assert-VdaTrustedExecutable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string[]]$AllowedRoots,

        [Parameter(Mandatory)]
        [string[]]$AllowedSignerSimpleNames
    )

    if (-not (Test-VdaPathWithinRoots -Path $Path -AllowedRoots $AllowedRoots)) {
        throw "Executable is outside the allowed executable roots: '$Path'."
    }
    $canonicalPath = [IO.Path]::GetFullPath($Path)
    $matchingRoot = @(
        $AllowedRoots |
            Where-Object { Test-VdaPathWithinRoots -Path $canonicalPath -AllowedRoots @($_) } |
            Sort-Object -Property Length -Descending
    )[0]
    $rootParent = Split-Path -Parent (ConvertTo-CanonicalWindowsPath -Path $matchingRoot)
    if ([string]::IsNullOrWhiteSpace($rootParent)) {
        throw "Executable root has no verifiable parent: '$matchingRoot'."
    }
    $directoryGuards = $null
    $fileGuard = $null
    try {
        $directoryGuards = New-VdaRetainedDirectoryChain -DirectoryPath (Split-Path -Parent $canonicalPath)
        Assert-NoReparsePointsInAncestors -Path $canonicalPath
        $fileGuard = [VdaSecurity.NoDeletePathGuard]::OpenReadLocked($canonicalPath)
        $item = Get-Item -LiteralPath $canonicalPath -Force -ErrorAction Stop
        if (-not ($item -is [IO.FileInfo])) {
            throw "Executable path is not a regular file: '$canonicalPath'."
        }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Executable must not be a reparse point: '$canonicalPath'."
        }

        $rootParentAcl = Get-Acl -LiteralPath $rootParent -ErrorAction Stop
        $allowedRootParentOwners = @('S-1-5-18', 'S-1-5-32-544')
        try {
            $rootParentOwnerSid = ([Security.Principal.NTAccount]$rootParentAcl.Owner).Translate(
                [Security.Principal.SecurityIdentifier]
            ).Value
        }
        catch {
            $rootParentOwnerSid = [string]$rootParentAcl.Owner
        }
        if ($rootParentOwnerSid -notin $allowedRootParentOwners) {
            throw "Executable root parent has an untrusted owner and can replace the root: '$rootParent' (Owner='$rootParentOwnerSid')."
        }
        $rootParentDangerousRights = [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
            [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
            [Security.AccessControl.FileSystemRights]::TakeOwnership
        $rootParentRules = $rootParentAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
        foreach ($rule in $rootParentRules) {
            if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) {
                continue
            }
            $sid = [string]$rule.IdentityReference.Value
            if ($sid -notin $allowedRootParentOwners -and
                ($rule.FileSystemRights -band $rootParentDangerousRights) -ne 0) {
                throw "Executable root parent allows an untrusted principal to replace the root or escalate permissions/ownership: '$rootParent' (SID='$sid', Rights='$($rule.FileSystemRights)')."
            }
        }
        $current = $item
        while ($null -ne $current) {
            Assert-VdaFileSystemObjectAclProtected -Path $current.FullName
            if ((ConvertTo-CanonicalWindowsPath -Path $current.FullName).Equals(
                    (ConvertTo-CanonicalWindowsPath -Path $matchingRoot),
                    [StringComparison]::OrdinalIgnoreCase)) {
                break
            }
            if ($current -is [IO.FileInfo]) {
                $current = $current.Directory
            }
            else {
                $current = $current.Parent
            }
        }
        if ($null -eq $current) {
            throw "Executable ACL walk escaped its allowed root: '$canonicalPath'."
        }

        $signature = Get-AuthenticodeSignature -LiteralPath $canonicalPath
        if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
            $null -eq $signature.SignerCertificate) {
            throw "Authenticode signature of cached executable is not valid: '$canonicalPath' ($($signature.Status))."
        }
        $simpleName = [string]$signature.SignerCertificate.GetNameInfo(
            [Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
            $false
        )
        if ($simpleName -notin $AllowedSignerSimpleNames) {
            throw "Cached executable publisher is not allowed: '$simpleName'."
        }
        $lease = [pscustomobject]@{
            Path      = $canonicalPath
            FileGuard = $fileGuard
        }
        $fileGuard = $null
        return $lease
    }
    finally {
        Close-VdaHandleCollection -Handles $directoryGuards
        if ($null -ne $fileGuard) {
            $fileGuard.Dispose()
        }
    }
}

function Close-VdaTrustedExecutableLease {
    [CmdletBinding()]
    param(
        [Parameter()]
        [object]$Lease
    )

    if ($null -eq $Lease) {
        return
    }
    $fileGuardProperty = $Lease.PSObject.Properties['FileGuard']
    if ($null -ne $fileGuardProperty -and $null -ne $fileGuardProperty.Value) {
        $fileGuardProperty.Value.Dispose()
    }
}

function Assert-VdaTrustedCitrixExecutable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    return Assert-VdaTrustedExecutable `
        -Path $Path `
        -AllowedRoots @(
            'C:\ProgramData\Citrix\XenDesktopSetup',
            'C:\Program Files\Citrix\XenDesktopVdaSetup'
        ) `
        -AllowedSignerSimpleNames @('Citrix Systems, Inc.', 'Cloud Software Group, Inc.')
}

function Find-CachedVdaSetup {
    [CmdletBinding()]
    param(
        [Parameter()]
        [switch]$PreferRemotePc,

        [Parameter()]
        [string]$CacheDirectory = 'C:\ProgramData\Citrix\XenDesktopSetup',

        [Parameter()]
        [string]$LegacySetupPath = 'C:\Program Files\Citrix\XenDesktopVdaSetup\XenDesktopVdaSetup.exe',

        [Parameter()]
        [switch]$SkipMetaInstall
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    if ($PreferRemotePc) {
        $candidates.Add((Join-Path $cacheDirectory 'XenDesktopRemotePCSetup.exe'))
    }
    $candidates.Add((Join-Path $cacheDirectory 'XenDesktopVdaSetup.exe'))
    $candidates.Add((Join-Path $cacheDirectory 'XenDesktopRemotePCSetup.exe'))
    $candidates.Add($LegacySetupPath)

    if (-not $SkipMetaInstall) {
        $metaInstall = Get-ItemProperty -LiteralPath 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Citrix\MetaInstall' -ErrorAction SilentlyContinue
        if ($null -ne $metaInstall) {
            $location = [string](Get-OptionalPropertyValue -InputObject $metaInstall -Name 'MetaInstallerInstallLocation')
            if (-not [string]::IsNullOrWhiteSpace($location)) {
                if ($location -match '(?i)\.exe$') {
                    $candidates.Insert(0, $location)
                }
                else {
                    if ($PreferRemotePc) {
                        $candidates.Insert(0, (Join-Path $location 'XenDesktopRemotePCSetup.exe'))
                        $candidates.Insert(1, (Join-Path $location 'XenDesktopVdaSetup.exe'))
                    }
                    else {
                        $candidates.Insert(0, (Join-Path $location 'XenDesktopVdaSetup.exe'))
                        $candidates.Insert(1, (Join-Path $location 'XenDesktopRemotePCSetup.exe'))
                    }
                }
            }
        }
    }

    foreach ($candidate in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and
            (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            try {
                return Assert-VdaTrustedCitrixExecutable -Path $candidate
            }
            catch {
                Write-VdaLog -Level WARN -Message "Gecachter Citrix-Launcher wurde als nicht vertrauenswuerdig verworfen: '$candidate'. $($_.Exception.Message)"
            }
        }
    }

    return $null
}

function Test-VdaResumeRequired {
    return Test-Path -LiteralPath 'C:\ProgramData\Citrix\XenDesktopSetup\CitrixVirtualDesktopAgent.xml'
}

function Get-PendingRebootReasons {
    [CmdletBinding()]
    param()

    $reasons = New-Object System.Collections.Generic.List[string]
    $keys = @{
        'ComponentBasedServicing' = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
        'WindowsUpdate'            = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
        'ComputerRename'           = 'Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName'
    }

    foreach ($name in @('ComponentBasedServicing', 'WindowsUpdate')) {
        if (Test-Path -LiteralPath $keys[$name]) {
            $reasons.Add($name)
        }
    }

    $sessionManager = Get-ItemProperty -LiteralPath 'Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue
    if ($null -ne $sessionManager) {
        $pendingRename = Get-OptionalPropertyValue -InputObject $sessionManager -Name 'PendingFileRenameOperations'
        if ($null -ne $pendingRename -and @($pendingRename).Count -gt 0) {
            $reasons.Add('PendingFileRenameOperations')
        }
    }

    $activeName = Get-ItemProperty -LiteralPath $keys.ComputerRename -ErrorAction SilentlyContinue
    $pendingName = Get-ItemProperty -LiteralPath 'Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -ErrorAction SilentlyContinue
    if ($null -ne $activeName -and $null -ne $pendingName) {
        $activeValue = [string](Get-OptionalPropertyValue -InputObject $activeName -Name 'ComputerName')
        $pendingValue = [string](Get-OptionalPropertyValue -InputObject $pendingName -Name 'ComputerName')
        if ($activeValue -ne $pendingValue) {
            $reasons.Add('ComputerRename')
        }
    }

    if (Test-VdaResumeRequired) {
        $reasons.Add('CitrixVdaResume')
    }

    return @($reasons.ToArray())
}

function Get-BootMarker {
    try {
        $operatingSystem = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        return ([datetime]$operatingSystem.LastBootUpTime).ToUniversalTime().ToString('o')
    }
    catch {
        # TickCount und aktuelle Zeit laufen gleich schnell. Ihre Differenz
        # ergibt eine ueber mehrere Aufrufe stabile, minutenweise Bootkennung.
        $approximateBoot = (Get-Date).ToUniversalTime().AddMilliseconds(-1 * [double][Environment]::TickCount)
        return $approximateBoot.ToString('yyyy-MM-ddTHH:mm')
    }
}

function Stop-ProcessTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 2147483647)]
        [int]$ProcessId
    )

    $taskkill = "$env:SystemRoot\System32\taskkill.exe"
    $process = Start-Process -FilePath $taskkill -ArgumentList @('/PID', $ProcessId, '/T', '/F') -PassThru -Wait -WindowStyle Hidden
    return [int]$process.ExitCode
}

function Invoke-MonitoredProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,

        [Parameter()]
        [AllowEmptyString()]
        [string]$Arguments = '',

        [Parameter(Mandatory)]
        [string]$Operation,

        [Parameter(Mandatory)]
        [ValidateRange(1, 720)]
        [int]$TimeoutMinutes
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "$Operation konnte nicht gestartet werden; Datei fehlt: $FilePath"
    }

    Write-VdaLog -Message "Starte $Operation`: `"$FilePath`" $Arguments"
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = $Arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true

    $process = [Diagnostics.Process]::Start($startInfo)
    if ($null -eq $process) {
        throw "$Operation konnte nicht gestartet werden."
    }

    Write-VdaLog -Message "$Operation laeuft als PID $($process.Id)."
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    $nextStatus = 60

    while (-not $process.WaitForExit(5000)) {
        if ($stopwatch.Elapsed.TotalSeconds -ge $nextStatus) {
            Write-VdaLog -Message "$Operation laeuft noch (PID $($process.Id), $([math]::Floor($stopwatch.Elapsed.TotalMinutes)) Minute(n))."
            $nextStatus += 60
        }

        if ($stopwatch.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
            try {
                $killExitCode = Stop-ProcessTree -ProcessId $process.Id
                Write-VdaLog -Level WARN -Message "$Operation-Prozessbaum wurde nach Timeout beendet (taskkill Exitcode $killExitCode)."
            }
            catch {
                Write-VdaLog -Level WARN -Message "$Operation-Prozessbaum konnte nach Timeout nicht beendet werden: $($_.Exception.Message)"
            }
            throw "$Operation hat das Timeout von $TimeoutMinutes Minuten ueberschritten."
        }
    }

    $stopwatch.Stop()
    Write-VdaLog -Message "$Operation beendet: Exitcode $($process.ExitCode), Dauer $([math]::Round($stopwatch.Elapsed.TotalMinutes, 1)) Minute(n)."
    return [int]$process.ExitCode
}

function Initialize-VdaNativePathGuard {
    [CmdletBinding()]
    param()

    if ($null -ne ('VdaSecurity.NoDeletePathGuard' -as [type])) {
        return
    }

    $typeDefinition = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace VdaSecurity
{
    public static class NoDeletePathGuard
    {
        private const uint FILE_SHARE_READ = 0x00000001;
        private const uint FILE_SHARE_WRITE = 0x00000002;
        private const uint FILE_SHARE_DELETE = 0x00000004;
        private const uint GENERIC_READ = 0x80000000;
        private const uint FILE_LIST_DIRECTORY = 0x00000001;
        private const uint FILE_READ_ATTRIBUTES = 0x00000080;
        private const uint FILE_WRITE_ATTRIBUTES = 0x00000100;
        private const uint READ_CONTROL = 0x00020000;
        private const uint WRITE_DAC = 0x00040000;
        private const uint WRITE_OWNER = 0x00080000;
        private const uint DELETE = 0x00010000;
        private const uint OPEN_EXISTING = 3;
        private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        private const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        private const uint FILE_ATTRIBUTE_READONLY = 0x00000001;
        private const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x00000400;
        private const uint FILE_ATTRIBUTE_NORMAL = 0x00000080;
        private const int FileBasicInfo = 0;
        private const int FileDispositionInfo = 4;
        private const int FileAttributeTagInfo = 9;
        private const uint OWNER_SECURITY_INFORMATION = 0x00000001;
        private const uint DACL_SECURITY_INFORMATION = 0x00000004;
        private const uint PROTECTED_DACL_SECURITY_INFORMATION = 0x80000000;
        private const int SE_FILE_OBJECT = 1;

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_ATTRIBUTE_TAG_INFO
        {
            public uint FileAttributes;
            public uint ReparseTag;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_BASIC_INFO
        {
            public long CreationTime;
            public long LastAccessTime;
            public long LastWriteTime;
            public long ChangeTime;
            public uint FileAttributes;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_DISPOSITION_INFO
        {
            [MarshalAs(UnmanagedType.Bool)]
            public bool DeleteFile;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct BY_HANDLE_FILE_INFORMATION
        {
            public uint FileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(
            string fileName,
            uint desiredAccess,
            uint shareMode,
            IntPtr securityAttributes,
            uint creationDisposition,
            uint flagsAndAttributes,
            IntPtr templateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandleEx(
            SafeFileHandle fileHandle,
            int fileInformationClass,
            out FILE_ATTRIBUTE_TAG_INFO fileInformation,
            uint bufferSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandleEx(
            SafeFileHandle fileHandle,
            int fileInformationClass,
            out FILE_BASIC_INFO fileInformation,
            uint bufferSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetFileInformationByHandle(
            SafeFileHandle fileHandle,
            int fileInformationClass,
            ref FILE_BASIC_INFO fileInformation,
            uint bufferSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetFileInformationByHandle(
            SafeFileHandle fileHandle,
            int fileInformationClass,
            ref FILE_DISPOSITION_INFO fileInformation,
            uint bufferSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandle(
            SafeFileHandle fileHandle,
            out BY_HANDLE_FILE_INFORMATION fileInformation);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(
            string stringSecurityDescriptor,
            uint stringSDRevision,
            out IntPtr securityDescriptor,
            out uint securityDescriptorSize);

        [DllImport("advapi32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetSecurityDescriptorOwner(
            IntPtr securityDescriptor,
            out IntPtr owner,
            out bool ownerDefaulted);

        [DllImport("advapi32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetSecurityDescriptorDacl(
            IntPtr securityDescriptor,
            out bool daclPresent,
            out IntPtr dacl,
            out bool daclDefaulted);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern uint SetSecurityInfo(
            IntPtr handle,
            int objectType,
            uint securityInformation,
            IntPtr owner,
            IntPtr group,
            IntPtr dacl,
            IntPtr sacl);

        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr memory);

        public static SafeFileHandle Open(string path)
        {
            SafeFileHandle handle = CreateFileW(
                path,
                FILE_READ_ATTRIBUTES | READ_CONTROL | WRITE_DAC | WRITE_OWNER,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to acquire a no-delete handle for '" + path + "'.");
            }

            FILE_ATTRIBUTE_TAG_INFO information;
            if (!GetFileInformationByHandleEx(
                    handle,
                    FileAttributeTagInfo,
                    out information,
                    (uint)Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO))))
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to inspect the retained handle for '" + path + "'.");
            }
            if ((information.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
            {
                handle.Dispose();
                throw new InvalidOperationException("Path is a reparse point and cannot be protected: '" + path + "'.");
            }
            return handle;
        }

        public static SafeFileHandle OpenReadLocked(string path)
        {
            SafeFileHandle handle = CreateFileW(
                path,
                GENERIC_READ | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to acquire a retained no-follow read handle for '" + path + "'.");
            }

            FILE_ATTRIBUTE_TAG_INFO information;
            if (!GetFileInformationByHandleEx(
                    handle,
                    FileAttributeTagInfo,
                    out information,
                    (uint)Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO))))
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to inspect the retained configuration handle for '" + path + "'.");
            }
            if ((information.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
            {
                handle.Dispose();
                throw new InvalidOperationException("Configuration is a reparse point and cannot be read: '" + path + "'.");
            }
            return handle;
        }

        public static SafeFileHandle OpenRuntimeRootLocked(string path)
        {
            // Probe first whether a pre-existing WRITE_DAC / WRITE_OWNER capability
            // is open against the namespace. Doing so with FILE_SHARE_NONE means
            // any hostile DACL-control handle conflicts with ERROR_SHARING_VIOLATION
            // and the entire runtime initialization fails closed before the
            // namespace is trusted. The probe is closed immediately; the
            // namespace-freezing guard below uses FILE_SHARE_READ so legitimate
            // child reads, including the SYSTEM child's command-line resolution,
            // continue to succeed.
            AcquireRootDaclControl(path);

            SafeFileHandle handle = CreateFileW(
                path,
                FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to freeze the protected runtime namespace against pre-existing write/delete handles.");
            }

            FILE_ATTRIBUTE_TAG_INFO attributes;
            if (!GetFileInformationByHandleEx(
                handle,
                FileAttributeTagInfo,
                out attributes,
                (uint)Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO))))
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to inspect the protected runtime root handle.");
            }
            if ((attributes.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
            {
                handle.Dispose();
                throw new InvalidOperationException("Protected runtime root must not be a reparse point.");
            }
            return handle;
        }

        public static void AcquireRootDaclControl(string path)
        {
            SafeFileHandle handle = CreateFileW(
                path,
                READ_CONTROL | WRITE_DAC | WRITE_OWNER,
                0,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to acquire the protected DACL control for the runtime root namespace; a pre-existing WRITE_DAC or WRITE_OWNER capability is open.");
            }
            handle.Dispose();
        }

        public static SafeFileHandle OpenCleanupLocked(string path)
        {
            SafeFileHandle handle = CreateFileW(
                path,
                FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | READ_CONTROL | WRITE_DAC | WRITE_OWNER | DELETE,
                FILE_SHARE_READ,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle.IsInvalid)
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to freeze the cleanup namespace for '" + path + "'.");
            }

            FILE_ATTRIBUTE_TAG_INFO information;
            if (!GetFileInformationByHandleEx(
                    handle,
                    FileAttributeTagInfo,
                    out information,
                    (uint)Marshal.SizeOf(typeof(FILE_ATTRIBUTE_TAG_INFO))))
            {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error, "Unable to inspect the namespace-frozen cleanup handle for '" + path + "'.");
            }
            if ((information.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
            {
                handle.Dispose();
                throw new InvalidOperationException("Cleanup path is a reparse point and cannot be deleted: '" + path + "'.");
            }
            return handle;
        }

        public static void DeleteOnClose(SafeFileHandle handle)
        {
            if (handle == null || handle.IsInvalid || handle.IsClosed)
                throw new ObjectDisposedException("handle");

            FILE_BASIC_INFO basicInformation;
            if (!GetFileInformationByHandleEx(
                    handle,
                    FileBasicInfo,
                    out basicInformation,
                    (uint)Marshal.SizeOf(typeof(FILE_BASIC_INFO))))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Unable to inspect cleanup attributes through the retained handle.");

            if ((basicInformation.FileAttributes & FILE_ATTRIBUTE_READONLY) != 0)
            {
                basicInformation.FileAttributes &= ~FILE_ATTRIBUTE_READONLY;
                if (basicInformation.FileAttributes == 0)
                    basicInformation.FileAttributes = FILE_ATTRIBUTE_NORMAL;
                if (!SetFileInformationByHandle(
                        handle,
                        FileBasicInfo,
                        ref basicInformation,
                        (uint)Marshal.SizeOf(typeof(FILE_BASIC_INFO))))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "Unable to clear the read-only cleanup attribute through the retained handle.");
            }

            FILE_DISPOSITION_INFO disposition = new FILE_DISPOSITION_INFO();
            disposition.DeleteFile = true;
            if (!SetFileInformationByHandle(
                    handle,
                    FileDispositionInfo,
                    ref disposition,
                    (uint)Marshal.SizeOf(typeof(FILE_DISPOSITION_INFO))))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Unable to mark the retained cleanup identity for deletion.");
        }

        public static string GetIdentity(SafeFileHandle handle)
        {
            if (handle == null || handle.IsInvalid || handle.IsClosed)
                throw new ObjectDisposedException("handle");
            BY_HANDLE_FILE_INFORMATION information;
            if (!GetFileInformationByHandle(handle, out information))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Unable to read the retained path identity.");
            return information.VolumeSerialNumber.ToString("X8") + ":" +
                information.FileIndexHigh.ToString("X8") + information.FileIndexLow.ToString("X8");
        }

        public static void ProtectAcl(SafeFileHandle handle)
        {
            if (handle == null || handle.IsInvalid || handle.IsClosed)
                throw new ObjectDisposedException("handle");
            IntPtr descriptor = IntPtr.Zero;
            uint descriptorSize;
            if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
                    "O:BAG:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)",
                    1,
                    out descriptor,
                    out descriptorSize))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Unable to construct the protected cleanup ACL.");
            try
            {
                IntPtr owner;
                bool ownerDefaulted;
                bool daclPresent;
                IntPtr dacl;
                bool daclDefaulted;
                if (!GetSecurityDescriptorOwner(descriptor, out owner, out ownerDefaulted) ||
                    !GetSecurityDescriptorDacl(descriptor, out daclPresent, out dacl, out daclDefaulted) ||
                    !daclPresent)
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "Unable to read the protected cleanup ACL.");
                uint result = SetSecurityInfo(
                    handle.DangerousGetHandle(),
                    SE_FILE_OBJECT,
                    OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                    owner,
                    IntPtr.Zero,
                    dacl,
                    IntPtr.Zero);
                if (result != 0)
                    throw new Win32Exception((int)result, "Unable to apply the protected cleanup ACL through its retained handle.");
            }
            finally
            {
                if (descriptor != IntPtr.Zero)
                    LocalFree(descriptor);
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $typeDefinition -Language CSharp -ErrorAction Stop
}

function New-VdaNoDeletePathGuard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if ($env:OS -ne 'Windows_NT') {
        throw 'Native no-delete path guards are available only on Windows.'
    }
    Initialize-VdaNativePathGuard
    $canonicalPath = [IO.Path]::GetFullPath($Path)
    return [VdaSecurity.NoDeletePathGuard]::Open($canonicalPath)
}

function Get-VdaPathGuardIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.SafeHandles.SafeFileHandle]$Guard
    )

    return [VdaSecurity.NoDeletePathGuard]::GetIdentity($Guard)
}

function Protect-VdaPathGuardAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Microsoft.Win32.SafeHandles.SafeFileHandle]$Guard
    )

    [VdaSecurity.NoDeletePathGuard]::ProtectAcl($Guard)
}

function Set-ProtectedVdaCleanupItemAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [Microsoft.Win32.SafeHandles.SafeFileHandle]$Guard
    )

    $expectedIdentity = Get-VdaPathGuardIdentity -Guard $Guard
    Protect-VdaPathGuardAcl -Guard $Guard

    $verificationGuard = $null
    try {
        $verificationGuard = New-VdaNoDeletePathGuard -Path $Path
        $actualIdentity = Get-VdaPathGuardIdentity -Guard $verificationGuard
        if ($actualIdentity -cne $expectedIdentity) {
            throw "Cleanup path identity changed while its ACL was being protected: '$Path'."
        }
    }
    finally {
        if ($null -ne $verificationGuard) {
            $verificationGuard.Dispose()
        }
    }

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    $verifiedAcl = Get-Acl -LiteralPath $item.FullName -ErrorAction Stop
    if (-not $verifiedAcl.AreAccessRulesProtected) {
        throw "Cleanup ACL inheritance remains enabled: '$($item.FullName)'."
    }
    Assert-VdaFileSystemObjectAclProtected -Path $item.FullName
}

function Protect-VdaCleanupTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $rootPath = [IO.Path]::GetFullPath($Path)
    $rootParent = Split-Path -Parent $rootPath
    Assert-VdaFileSystemObjectAclProtected -Path $rootParent
    $rootGuard = New-VdaNoDeletePathGuard -Path $rootPath
    try {
        Set-ProtectedVdaCleanupItemAcl -Path $rootPath -Guard $rootGuard
    }
    finally {
        $rootGuard.Dispose()
    }

    $directories = New-Object 'System.Collections.Generic.Stack[string]'
    $directories.Push($rootPath)
    while ($directories.Count -gt 0) {
        $directory = $directories.Pop()
        foreach ($child in @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)) {
            $childGuard = $null
            try {
                $childGuard = New-VdaNoDeletePathGuard -Path $child.FullName
                Set-ProtectedVdaCleanupItemAcl -Path $child.FullName -Guard $childGuard
                $lockedChild = Get-Item -LiteralPath $child.FullName -Force -ErrorAction Stop
                if ($lockedChild -is [IO.DirectoryInfo]) {
                    $directories.Push($lockedChild.FullName)
                }
            }
            catch [System.Management.Automation.ItemNotFoundException] {
                # The now-protected parent prevents an unprivileged actor from
                # replacing a child that disappeared before its handle opened.
                continue
            }
            finally {
                if ($null -ne $childGuard) {
                    $childGuard.Dispose()
                }
            }
        }
    }

    Assert-NoReparsePointsBelow -Path $rootPath
}

function Add-VdaCleanupTreeHandles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$Records,

        [Parameter(Mandatory)]
        [int]$Depth
    )

    $canonicalPath = [IO.Path]::GetFullPath($Path)
    $guard = $null
    try {
        Initialize-VdaNativePathGuard
        $guard = [VdaSecurity.NoDeletePathGuard]::OpenCleanupLocked($canonicalPath)
        Set-ProtectedVdaCleanupItemAcl -Path $canonicalPath -Guard $guard

        $item = Get-Item -LiteralPath $canonicalPath -Force -ErrorAction Stop
        $isDirectory = $item -is [IO.DirectoryInfo]
        $record = [pscustomobject]@{
            Path        = $canonicalPath
            Guard       = $guard
            IsDirectory = $isDirectory
            Depth       = $Depth
        }
        $Records.Add($record) | Out-Null
        $guard = $null

        if ($isDirectory) {
            foreach ($child in @(Get-ChildItem -LiteralPath $canonicalPath -Force -ErrorAction Stop)) {
                Add-VdaCleanupTreeHandles -Path $child.FullName -Records $Records -Depth ($Depth + 1)
            }
        }
    }
    finally {
        if ($null -ne $guard) {
            $guard.Dispose()
        }
    }
}

function Remove-VdaCleanupTreeByHandle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $records = New-Object 'System.Collections.Generic.List[object]'
    try {
        # Acquire and retain every no-follow handle before the first deletion.
        # A pre-existing writer/deleter anywhere in the tree therefore aborts
        # the operation while all original objects still exist.
        Add-VdaCleanupTreeHandles -Path $Path -Records $records -Depth 0

        foreach ($record in @($records | Sort-Object -Property @{ Expression = { $_.Depth }; Descending = $true })) {
            if ($record.IsDirectory -and
                @(Get-ChildItem -LiteralPath $record.Path -Force -ErrorAction Stop).Count -ne 0) {
                throw "Cleanup directory is not empty while its namespace is frozen: '$($record.Path)'."
            }
            [VdaSecurity.NoDeletePathGuard]::DeleteOnClose($record.Guard)
            $record.Guard.Dispose()
            $record.Guard = $null
        }
    }
    finally {
        foreach ($record in $records) {
            if ($null -ne $record.Guard) {
                $record.Guard.Dispose()
                $record.Guard = $null
            }
        }
    }
}

function Remove-PvsAgentRemnants {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    # Destruktive Operation bewusst auf genau diesen Citrix-Unterordner
    # begrenzen. Weder C:\ProgramData\Citrix noch ein variabler Elternordner
    # darf rekursiv entfernt werden.
    $expectedPath = [IO.Path]::GetFullPath('C:\ProgramData\Citrix\PvsAgent').TrimEnd('\')
    $resolvedPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (-not $resolvedPath.Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "PvsAgent-Cleanup verweigert unsicheren Pfad: '$resolvedPath'. Erlaubt ist nur '$expectedPath'."
    }

    $ancestryGuards = New-VdaRetainedDirectoryChain -DirectoryPath (Split-Path -Parent $resolvedPath)
    try {
        if (-not (Test-Path -LiteralPath $resolvedPath)) {
            Write-VdaLog -Message "Kein PvsAgent-Restordner vorhanden: $resolvedPath"
            return
        }

    $directoryItem = Get-Item -LiteralPath $resolvedPath -Force
    if (($directoryItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "PvsAgent-Cleanup verweigert ReparsePoint/Symbolic-Link: $resolvedPath"
    }
    Assert-NoReparsePointsInAncestors -Path $resolvedPath
    Assert-NoReparsePointsBelow -Path $resolvedPath

    Write-VdaLog -Level WARN -Message "Bereinige alten PvsAgent-Restordner: $resolvedPath"

    # Nur Dienste und Prozesse stoppen, deren ausfuehrbare Datei direkt aus
    # dem freigegebenen PvsAgent-Verzeichnis stammt.
    $pathPrefix = $resolvedPath.TrimEnd('\') + '\'
    $services = @(
        Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue |
            Where-Object {
                $servicePath = [string]$_.PathName
                if ($servicePath -match '^\s*"(?<Exe>[^"]+)"') {
                    $serviceExecutable = $Matches.Exe
                }
                else {
                    $serviceExecutable = ($servicePath -split '\s+')[0].Trim('"')
                }
                -not [string]::IsNullOrWhiteSpace($serviceExecutable) -and
                    $serviceExecutable.StartsWith($pathPrefix, [StringComparison]::OrdinalIgnoreCase)
            }
    )
    foreach ($service in $services) {
        Write-VdaLog -Level WARN -Message "Stoppe PvsAgent-Dienst '$($service.Name)' vor der Bereinigung."
        Stop-Service -Name $service.Name -Force -ErrorAction SilentlyContinue
    }

    $processes = @(
        Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue |
            Where-Object {
                $executablePath = [string]$_.ExecutablePath
                -not [string]::IsNullOrWhiteSpace($executablePath) -and
                    $executablePath.StartsWith($pathPrefix, [StringComparison]::OrdinalIgnoreCase)
            }
    )
    foreach ($process in $processes) {
        Write-VdaLog -Level WARN -Message "Beende PvsAgent-Prozess PID $($process.ProcessId) ('$($process.Name)')."
        Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction SilentlyContinue
    }

    # Open every object without following reparse points and without sharing
    # write/delete access. Any pre-existing mutable handle therefore makes the
    # operation fail closed. Each exact retained identity is ACL-protected and
    # marked for deletion through that same handle; recursive path deletion is
    # deliberately not used.
    Assert-NoReparsePointsInAncestors -Path $resolvedPath
    Assert-VdaFileSystemObjectAclProtected -Path (Split-Path -Parent $resolvedPath)
    Remove-VdaCleanupTreeByHandle -Path $resolvedPath
    if (Test-Path -LiteralPath $resolvedPath) {
        throw "PvsAgent-Restordner ist nach dem Loeschversuch weiterhin vorhanden: $resolvedPath"
    }

        Write-VdaLog -Message "PvsAgent-Restordner erfolgreich entfernt: $resolvedPath"
    }
    finally {
        Close-VdaHandleCollection -Handles $ancestryGuards
    }
}

function Add-RequiredInstallArguments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Arguments
    )

    $result = $Arguments.Trim()
    foreach ($required in @('/quiet', '/noreboot', '/noresume')) {
        $name = $required.TrimStart('/')
        if ($result -notmatch "(?i)(^|\s)/$name(?:\s|$)") {
            $result = "$result $required".Trim()
        }
    }
    return $result
}

function Get-EffectiveVdaInstallArguments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Payload
    )

    $result = Add-RequiredInstallArguments -Arguments ([string]$Payload.Arguments)

    # Die Core-Installer unterstuetzen nur einen Teil der Optionen des vollen
    # Workstation-Installers. /components VDA ist dort nicht erforderlich.
    if ($Payload.InstallerName -match '(?i)CoreSetup' -and
        $result -match '(?i)(^|\s)/components\s+VDA(?=\s|$)') {
        $result = ($result -replace '(?i)(^|\s)/components\s+VDA(?=\s|$)', ' ').Trim()
        $result = $result -replace '\s{2,}', ' '
        Write-VdaLog -Level WARN -Message '/components VDA wurde fuer den Core-Installer entfernt; der Core-Installer installiert den VDA automatisch.'
    }

    return $result
}

function Get-CitrixResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int]$ExitCode
    )

    $map = @{
        0  = 'Success'
        1  = 'Failed'
        2  = 'PartialSuccess'
        3  = 'PartialSuccessAndRebootNeeded'
        4  = 'FailureAndRebootNeeded'
        5  = 'UserCanceled'
        6  = 'BadCommandLineArgument'
        7  = 'NewerVersionFound'
        8  = 'SuccessRebootNeeded'
        9  = 'FileLockReboot'
        10 = 'Aborted'
        11 = 'FailedMedia'
        12 = 'FailedLicense'
        13 = 'FailedPrecheck'
        14 = 'AbortedPendingRebootCheck'
        15 = 'PrecheckPass'
        16 = 'PrecheckFail'
        17 = 'OptionalSoftwareFailed'
        1641 = 'MicrosoftSuccessRebootInitiated'
        3010 = 'MicrosoftSuccessRebootNeeded'
    }

    if ($map.ContainsKey($ExitCode)) {
        return $map[$ExitCode]
    }
    return 'Unknown'
}

function New-VdaState {
    return @{
        SchemaVersion           = 2
        Phase                   = 'Detect'
        Status                  = 'Running'
        NextPhase               = ''
        StartedAt               = (Get-Date).ToString('o')
        LastRunAt               = ''
        CompletedAt             = ''
        RebootCount             = 0
        RebootBootMarker        = ''
        RebootReason            = ''
        PreflightRebootDone     = $false
        UninstallAttempts       = 0
        PvsCleanupAttempts      = 0
        InstallAttempts         = 0
        ResumeAttempts          = 0
        OldVersion              = ''
        TargetVersion           = ''
        TargetRelease           = $null
        InstallerPath           = ''
        LastExitCode            = $null
        LastCitrixResult        = ''
        LastMessage             = ''
        LastError               = ''
    }
}

function Save-VdaState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$State,

        [Parameter(Mandatory)]
        [string]$Path
    )

    Assert-VdaRuntimeRootGuardHeld
    Assert-NoReparsePointsInAncestors -Path $Path
    Assert-VdaFileSystemObjectAclProtected -Path (Split-Path -Parent $Path)

    $State.LastRunAt = (Get-Date).ToString('o')
    $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $backupPath = "$Path.$([guid]::NewGuid().ToString('N')).bak"
    $stateBytes = (New-Object Text.UTF8Encoding($false, $true)).GetBytes(
        ($State | ConvertTo-Json -Depth 6)
    )
    $stateStream = $null
    try {
        $stateStream = New-Object IO.FileStream(
            $temporaryPath,
            [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write,
            ([IO.FileShare]::Read -bor [IO.FileShare]::Delete),
            4096,
            [IO.FileOptions]::WriteThrough
        )
        $stateStream.Write($stateBytes, 0, $stateBytes.Length)
        $stateStream.Flush($true)

        $temporaryItem = Get-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        if (-not ($temporaryItem -is [IO.FileInfo]) -or
            ($temporaryItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Temporary state is not a regular no-follow file: $temporaryPath"
        }
        Assert-VdaFileSystemObjectAclProtected -Path $temporaryPath

        # Windows PowerShell 5.1/.NET Framework rejects a null backup path in
        # File.Replace and cannot replace the source while this write handle is
        # still open. Close the durable stream first and use a unique backup in
        # the same protected State directory to preserve atomic replacement.
        $stateStream.Dispose()
        $stateStream = $null

        $replacementComplete = $false
        for ($attempt = 1; $attempt -le 20; $attempt++) {
            try {
                if (Test-Path -LiteralPath $Path -PathType Leaf) {
                    [IO.File]::Replace($temporaryPath, $Path, $backupPath, $true)
                }
                else {
                    [IO.File]::Move($temporaryPath, $Path)
                }
                $replacementComplete = $true
                break
            }
            catch {
                $baseException = $_.Exception
                while ($null -ne $baseException.InnerException) {
                    $baseException = $baseException.InnerException
                }
                $nativeError = $baseException.HResult -band 0xffff
                if ($attempt -ge 20 -or $nativeError -notin @(32, 33)) {
                    throw
                }
                Start-Sleep -Milliseconds 100
            }
        }
        if (-not $replacementComplete) {
            throw "State replacement did not complete: $Path"
        }
        if (Test-Path -LiteralPath $backupPath) {
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction Stop
        }
        Assert-NoReparsePointsInAncestors -Path $Path
        Assert-VdaFileSystemObjectAclProtected -Path $Path
        Write-VdaAdminStatus -State $State
    }
    finally {
        if ($null -ne $stateStream) {
            $stateStream.Dispose()
        }
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $backupPath) {
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-VdaJsonInteger {
    [CmdletBinding()]
    param([object]$Value)

    if ($null -eq $Value) {
        return $false
    }
    return $Value -is [byte] -or
        $Value -is [sbyte] -or
        $Value -is [int16] -or
        $Value -is [uint16] -or
        $Value -is [int32] -or
        $Value -is [uint32] -or
        $Value -is [int64] -or
        $Value -is [uint64]
}

function ConvertFrom-VdaStateObject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$RawState
    )

    $state = New-VdaState
    $expectedKeys = @($state.Keys)
    foreach ($property in @($RawState.PSObject.Properties)) {
        if ([string]$property.Name -notin $expectedKeys) {
            throw "Unknown state key '$($property.Name)'."
        }
    }
    foreach ($key in $expectedKeys) {
        if ($null -eq $RawState.PSObject.Properties[$key]) {
            throw "Persistent state is missing required key '$key'."
        }
    }

    $stringKeys = @(
        'Phase', 'Status', 'NextPhase',
        'RebootBootMarker', 'RebootReason', 'OldVersion', 'TargetVersion',
        'InstallerPath', 'LastCitrixResult', 'LastMessage', 'LastError'
    )
    foreach ($key in $stringKeys) {
        $value = $RawState.PSObject.Properties[$key].Value
        if ($null -eq $value -or $value -isnot [string]) {
            throw "Persistent state key '$key' must be a string."
        }
        if ($value.Length -gt 32768) {
            throw "Persistent state key '$key' exceeds the maximum supported length."
        }
        $state[$key] = [string]$value
    }

    foreach ($key in @('StartedAt', 'LastRunAt', 'CompletedAt')) {
        $value = $RawState.PSObject.Properties[$key].Value
        if ($value -is [string]) {
            if (-not [string]::IsNullOrEmpty($value)) {
                $parsedTimestamp = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse(
                        $value,
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::RoundtripKind,
                        [ref]$parsedTimestamp)) {
                    throw "Persistent state key '$key' must contain an ISO 8601 timestamp or an empty string."
                }
            }
            $state[$key] = [string]$value
        }
        elseif ($value -is [datetime]) {
            $state[$key] = ([datetime]$value).ToString('o')
        }
        elseif ($value -is [datetimeoffset]) {
            $state[$key] = ([datetimeoffset]$value).ToString('o')
        }
        else {
            throw "Persistent state key '$key' must contain an ISO 8601 timestamp or an empty string."
        }
    }

    $counterKeys = @(
        'RebootCount', 'UninstallAttempts', 'PvsCleanupAttempts',
        'InstallAttempts', 'ResumeAttempts'
    )
    foreach ($key in $counterKeys) {
        $value = $RawState.PSObject.Properties[$key].Value
        if (-not (Test-VdaJsonInteger -Value $value) -or [int64]$value -lt 0 -or [int64]$value -gt 1000) {
            throw "Persistent state key '$key' must be an integer between 0 and 1000."
        }
        $state[$key] = [int]$value
    }

    $schemaVersion = $RawState.PSObject.Properties['SchemaVersion'].Value
    if (-not (Test-VdaJsonInteger -Value $schemaVersion) -or [int64]$schemaVersion -ne 2) {
        throw "Persistent state key 'SchemaVersion' must be integer 2."
    }
    $state.SchemaVersion = 2

    $preflightRebootDone = $RawState.PSObject.Properties['PreflightRebootDone'].Value
    if ($preflightRebootDone -isnot [bool]) {
        throw "Persistent state key 'PreflightRebootDone' must be Boolean."
    }
    $state.PreflightRebootDone = [bool]$preflightRebootDone

    foreach ($key in @('TargetRelease', 'LastExitCode')) {
        $value = $RawState.PSObject.Properties[$key].Value
        if ($null -ne $value -and -not (Test-VdaJsonInteger -Value $value)) {
            throw "Persistent state key '$key' must be an integer or null."
        }
        $state[$key] = if ($null -eq $value) { $null } else { [int]$value }
    }

    $allowedPhases = @(
        'Detect', 'Uninstall', 'PostUninstall', 'CleanupPvsAgent', 'Install',
        'ResumeInstall', 'Verify', 'AwaitingReboot', 'Completed', 'Failed'
    )
    if ([string]$state.Phase -notin $allowedPhases) {
        throw "Persistent state key 'Phase' contains an unsupported value: '$($state.Phase)'."
    }
    if ([string]$state.Status -notin @('Running', 'Completed', 'Failed')) {
        throw "Persistent state key 'Status' contains an unsupported value: '$($state.Status)'."
    }
    if (-not [string]::IsNullOrEmpty([string]$state.NextPhase) -and
        [string]$state.NextPhase -notin @('Detect', 'Uninstall', 'PostUninstall', 'CleanupPvsAgent', 'Install', 'ResumeInstall', 'Verify')) {
        throw "Persistent state key 'NextPhase' contains an unsupported value: '$($state.NextPhase)'."
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$state.InstallerPath)) {
        try {
            $canonicalInstaller = ConvertTo-CanonicalWindowsPath -Path ([string]$state.InstallerPath)
            $separator = $canonicalInstaller.LastIndexOf('\')
            if ($separator -le 2) {
                throw 'missing parent'
            }
            Assert-VdaPayloadDirectory -Path $canonicalInstaller.Substring(0, $separator)
            $state.InstallerPath = $canonicalInstaller
        }
        catch {
            throw "Persistent state key 'InstallerPath' must identify a file below the protected payload root."
        }
    }
    return $state
}

function Read-VdaState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return New-VdaState
    }

    $stateFile = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($stateFile.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Persistent state file must not be a reparse point: '$Path'."
    }
    if ($stateFile.Length -gt 1MB) {
        throw "Persistent state file exceeds the 1 MiB safety limit: '$Path'."
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Persistent state JSON is invalid: $($_.Exception.Message)"
    }
    return ConvertFrom-VdaStateObject -RawState $raw
}

function Set-VdaPhase {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$State,

        [Parameter(Mandatory)]
        [string]$Phase,

        [Parameter(Mandatory)]
        [string]$StateFile,

        [Parameter()]
        [string]$Message = ''
    )

    $State.Phase = $Phase
    if (-not [string]::IsNullOrWhiteSpace($Message)) {
        $State.LastMessage = $Message
    }
    Save-VdaState -State $State -Path $StateFile
    if (-not [string]::IsNullOrWhiteSpace($Message)) {
        Write-VdaLog -Message $Message
    }
}

function Disable-VdaTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    $task = Get-VdaScheduledTaskByExactName -Name $Name
    if ($null -eq $task) {
        return
    }

    $paths = Get-VdaUpdatePaths -Root ([string]$script:VdaConfiguration.StateDirectory)
    if (-not (Test-VdaScheduledTaskOwnership -Task $task -Paths $paths)) {
        throw "Scheduled task '$Name' does not match the protected orchestrator action and cannot be safely disabled."
    }

    Disable-ScheduledTask -TaskName $Name -ErrorAction Stop | Out-Null
    $disabledTask = Get-VdaScheduledTaskByExactName -Name $Name
    if ($null -eq $disabledTask) {
        return
    }
    if (-not (Test-VdaScheduledTaskOwnership -Task $disabledTask -Paths $paths)) {
        throw "Scheduled task '$Name' changed identity while its terminal state was being secured."
    }
    if (-not (Test-VdaScheduledTaskDisabled -Task $disabledTask)) {
        throw "Scheduled task '$Name' remained enabled after terminal-state cleanup."
    }
}

function Complete-VdaUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$State,

        [Parameter(Mandatory)]
        [string]$StateFile,

        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [string]$Message
    )

    $State.Phase = 'Completed'
    $State.Status = 'Completed'
    $State.CompletedAt = (Get-Date).ToString('o')
    $State.LastMessage = $Message
    $State.LastError = ''
    Save-VdaState -State $State -Path $StateFile
    Write-VdaLog -Message $Message
    Disable-VdaTask -Name $TaskName
}

function Fail-VdaUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$State,

        [Parameter(Mandatory)]
        [string]$StateFile,

        [Parameter(Mandatory)]
        [string]$TaskName,

        [Parameter(Mandatory)]
        [string]$Message
    )

    $State.Phase = 'Failed'
    $State.Status = 'Failed'
    $State.LastMessage = 'VDA-Update wurde wegen eines Fehlers beendet.'
    $State.LastError = $Message
    Save-VdaState -State $State -Path $StateFile
    Write-VdaLog -Level ERROR -Message $Message
    Disable-VdaTask -Name $TaskName
}

function Invoke-VdaShutdownCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    $shutdownPath = "$env:SystemRoot\System32\shutdown.exe"
    $process = Start-Process `
        -FilePath $shutdownPath `
        -ArgumentList $Arguments `
        -PassThru `
        -Wait `
        -WindowStyle Hidden
    return [int]$process.ExitCode
}

function Request-VdaReboot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$State,

        [Parameter(Mandatory)]
        [string]$StateFile,

        [Parameter(Mandatory)]
        [string]$NextPhase,

        [Parameter(Mandatory)]
        [string]$Reason,

        [Parameter(Mandatory)]
        [int]$MaxReboots,

        [Parameter(Mandatory)]
        [int]$DelaySeconds,

        [Parameter()]
        [switch]$NoReboot
    )

    if ([int]$State.RebootCount -ge $MaxReboots) {
        throw "Maximale Anzahl von $MaxReboots Neustarts erreicht. Letzter Grund: $Reason"
    }

    $State.RebootCount = [int]$State.RebootCount + 1
    $State.Phase = 'AwaitingReboot'
    $State.NextPhase = $NextPhase
    $State.RebootReason = $Reason
    $State.LastMessage = "Neustart angefordert. Danach: $NextPhase. Grund: $Reason"
    $State.RebootBootMarker = Get-BootMarker
    Save-VdaState -State $State -Path $StateFile
    Write-VdaLog -Level WARN -Message "Neustart $($State.RebootCount)/$MaxReboots angefordert. Danach: $NextPhase. Grund: $Reason"

    if ($NoReboot) {
        Write-VdaLog -Level WARN -Message 'NoReboot ist gesetzt; Neustart muss extern ausgefuehrt werden.'
        return 3010
    }

    $comment = 'Citrix VDA Update wird nach dem Neustart automatisch fortgesetzt.'
    $rebootArguments = @('/r', '/t', $DelaySeconds, '/d', 'p:2:4', '/c', "`"$comment`"")
    $shutdownExitCode = Invoke-VdaShutdownCommand -Arguments $rebootArguments

    if ($shutdownExitCode -eq 1190) {
        # ERROR_SHUTDOWN_IS_SCHEDULED: Citrix, Windows, or a deployment tool has
        # bereits einen Shutdown/Neustart-Countdown angelegt. Wenn moeglich,
        # ersetzen wir ihn durch unseren definierten Neustart. Schlaegt das
        # Abbrechen fehl, bleibt der vorhandene Countdown gueltig und der
        # gespeicherte AwaitingReboot-Zustand darf nicht auf Failed wechseln.
        Write-VdaLog -Level WARN -Message 'Windows meldet Exitcode 1190: Ein Herunterfahren/Neustart ist bereits geplant. Bestehender Countdown wird kontrolliert uebernommen.'
        $abortExitCode = Invoke-VdaShutdownCommand -Arguments @('/a')
        if ($abortExitCode -eq 0) {
            Write-VdaLog -Message 'Bereits geplanter Shutdown wurde abgebrochen; eigener VDA-Neustart wird neu geplant.'
            $shutdownExitCode = Invoke-VdaShutdownCommand -Arguments $rebootArguments
            if ($shutdownExitCode -eq 0) {
                return 3010
            }
        }

        if ($shutdownExitCode -eq 1190 -or $abortExitCode -ne 0) {
            $State.LastMessage = "Ein Windows-Neustart war bereits geplant und wird als gueltig akzeptiert. Danach: $NextPhase."
            Save-VdaState -State $State -Path $StateFile
            Write-VdaLog -Level WARN -Message "Vorhandener geplanter Neustart wird akzeptiert (shutdown /a Exitcode $abortExitCode). Der Orchestrator setzt nach dem naechsten Systemstart mit $NextPhase fort."
            return 3010
        }
    }

    if ($shutdownExitCode -ne 0) {
        throw "Neustart konnte nicht geplant werden. shutdown.exe Exitcode $shutdownExitCode."
    }
    return 3010
}

function Install-VdaUpdateTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ExecutingScriptContent,

        [Parameter(Mandatory)]
        [string]$StateDirectory,

        [Parameter(Mandatory)]
        [hashtable]$Configuration,

        [Parameter(Mandatory)]
        [string]$TaskName
    )

    if (-not (Test-IsAdministrator)) {
        throw 'Action Start muss als Administrator oder SYSTEM ausgefuehrt werden.'
    }

    $paths = Initialize-VdaUpdateDirectory -Root $StateDirectory
    Initialize-VdaTaskHandoffDirectory -Paths $paths
    $config = $Configuration

    # Preflight vor jeder Aenderung: neuer Installer muss vorhanden und
    # vertrauenswuerdig sein.
    $sourcePayload = Get-VdaPayload `
        -Directory ([string]$config.InstallerDirectory) `
        -InstallArguments ([string]$config.InstallArguments)

    $stagedDirectory = Copy-VdaInstallerToState `
        -SourceInstallerPath $sourcePayload.InstallerPath `
        -StateDirectory $StateDirectory

    # Kopie erneut pruefen, bevor die alte VDA-Installation angefasst wird.
    $payload = Get-VdaPayload `
        -Directory $stagedDirectory `
        -InstallArguments ([string]$config.InstallArguments)

    $taskNamespaceGuard = $null
    try {
        foreach ($artifact in @($paths.ScriptCopy, $paths.ConfigCopy)) {
            if (Test-Path -LiteralPath $artifact) {
                $existingArtifact = Get-Item -LiteralPath $artifact -Force -ErrorAction Stop
                if (-not ($existingArtifact -is [IO.FileInfo]) -or
                    ($existingArtifact.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refusing to replace a non-regular or reparse-point task artifact: $($existingArtifact.FullName)"
                }
                Remove-Item -LiteralPath $artifact -Force -ErrorAction Stop
            }
        }
        try {
            $taskNamespaceGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($paths.TaskDir)
        }
        catch {
            throw "Unable to retain the protected Task namespace through SYSTEM child binding: $($_.Exception.Message)"
        }
        foreach ($artifact in @($paths.ScriptCopy, $paths.ConfigCopy)) {
            if (Test-Path -LiteralPath $artifact) {
                throw "Task artifact path reappeared after namespace binding: $artifact"
            }
        }
        Write-VdaTrustedTaskArtifacts `
            -ScriptPath $paths.ScriptCopy `
            -ConfigPath $paths.ConfigCopy `
            -ExecutingScriptContent $ExecutingScriptContent `
            -Configuration $Configuration
    foreach ($artifact in @($paths.ScriptCopy, $paths.ConfigCopy)) {
        $copiedArtifact = Get-Item -LiteralPath $artifact -Force -ErrorAction Stop
        if (($copiedArtifact.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Copied task artifact unexpectedly became a reparse point: $($copiedArtifact.FullName)"
        }
        Assert-NoReparsePointsInAncestors -Path $copiedArtifact.FullName
        Assert-VdaFileSystemObjectAclProtected -Path $copiedArtifact.FullName
    }
    Get-VdaConfiguration -Path $paths.ConfigCopy | Out-Null

    $state = New-VdaState
    $state.InstallerPath = $payload.InstallerPath
    $state.TargetVersion = $payload.VersionRaw
    $state.TargetRelease = $payload.Release
    $state.LastMessage = 'VDA-Update vorbereitet; die SYSTEM-Aufgabe startet den Ablauf.'
    Save-VdaState -State $state -Path $paths.StateFile

    $taskPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    if (-not (Test-Path -LiteralPath $taskPowerShell -PathType Leaf)) {
        throw "Windows PowerShell executable for the SYSTEM task was not found: $taskPowerShell"
    }
    $handoffNonce = [guid]::NewGuid().ToString('N')
    $acknowledgementPath = Get-VdaTaskHandoffAcknowledgementPath `
        -Paths $paths `
        -HandoffNonce $handoffNonce
    if (Test-Path -LiteralPath $acknowledgementPath) {
        throw "Fresh scheduled-task handoff acknowledgement path unexpectedly exists: $acknowledgementPath"
    }
    $taskArguments = New-VdaScheduledTaskArguments `
        -Paths $paths `
        -HandoffNonce $handoffNonce
    $taskAction = New-ScheduledTaskAction -Execute $taskPowerShell -Argument $taskArguments
    $startupTrigger = New-ScheduledTaskTrigger -AtStartup
    $pollTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
        -RepetitionInterval (New-TimeSpan -Minutes 10) `
        -RepetitionDuration (New-TimeSpan -Days 7)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew `
        -StartWhenAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Hours 4) `
        -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 5)
    $task = New-ScheduledTask -Action $taskAction -Trigger @($startupTrigger, $pollTrigger) -Principal $principal -Settings $settings

    if ($null -ne (Get-VdaScheduledTaskByExactName -Name $TaskName)) {
        throw "Scheduled task '$TaskName' already exists. Refusing to replace it; inspect it and use Action RemoveTask only if it belongs to this orchestrator."
    }
    Assert-VdaRuntimeRootGuardHeld
    # The protected Start-VdaScheduledTaskWithHandoff is invoked through Register-VdaScheduledTaskWithProtectedHandoff below.
    $postRegistrationLogMessages = @(
        "SYSTEM-Aufgabe registriert: $TaskName",
        "Vorab gepruefter Quell-Installer: $($sourcePayload.InstallerPath)",
        "Persistenter Payload: $stagedDirectory",
        "Verwendeter Installer: $($payload.InstallerPath), Version='$($payload.VersionRaw)', Release='$($payload.Release)', Signatur=$($payload.SignatureStatus)"
    )
    Register-VdaScheduledTaskWithProtectedHandoff `
        -TaskName $TaskName `
        -TaskDefinition $task `
        -Paths $paths `
        -HandoffNonce $handoffNonce `
        -TaskNamespaceGuard $taskNamespaceGuard `
        -LogMessages $postRegistrationLogMessages
    }
    finally {
        if ($null -ne $taskNamespaceGuard) {
            $taskNamespaceGuard.Dispose()
        }
    }
}

function Invoke-VdaUpdateRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$StateDirectory,

        [Parameter(Mandatory)]
        [string]$TaskName
    )

    if (-not (Test-IsAdministrator)) {
        throw 'Action Run muss als Administrator oder SYSTEM ausgefuehrt werden.'
    }

    $paths = Initialize-VdaUpdateDirectory -Root $StateDirectory
    $script:VdaLogFile = $paths.LogFile
    $config = $script:VdaConfiguration
    $state = Read-VdaState -Path $paths.StateFile

    Write-VdaLog -Message "Lauf gestartet. Phase=$($state.Phase), Reboots=$($state.RebootCount), Uninstall=$($state.UninstallAttempts), Install=$($state.InstallAttempts), Resume=$($state.ResumeAttempts)"

    if ($state.Phase -eq 'Completed' -or $state.Phase -eq 'Failed') {
        Write-VdaLog -Message "Keine Aktion: Zustand ist $($state.Phase)."
        Disable-VdaTask -Name $TaskName
        return 0
    }

    try {
        # Maximal zehn direkte Phasenwechsel; ein Neustart beendet den Lauf.
        for ($transition = 1; $transition -le 10; $transition++) {
            if ($state.Phase -eq 'AwaitingReboot') {
                $currentBootMarker = Get-BootMarker
                if ($currentBootMarker -eq [string]$state.RebootBootMarker) {
                    Write-VdaLog -Level WARN -Message "Angeforderter Neustart ist noch nicht erfolgt: $($state.RebootReason)"
                    # The original request already persisted the transition and,
                    # unless NoReboot was set, scheduled the countdown. Repeated
                    # task triggers on the same boot are intentionally idempotent.
                    return 3010
                }

                $nextPhase = [string]$state.NextPhase
                $state.NextPhase = ''
                $state.RebootReason = ''
                $state.RebootBootMarker = ''
                Set-VdaPhase -State $state -Phase $nextPhase -StateFile $paths.StateFile -Message "Neustart erkannt. Fortsetzung mit Phase $nextPhase."
                Start-Sleep -Seconds 15
                continue
            }

            $payloadDirectory = Split-Path -Parent ([string]$state.InstallerPath)
            if ([string]::IsNullOrWhiteSpace($payloadDirectory)) {
                throw 'Persistenter Pfad des VDA-Installers fehlt im Zustand.'
            }
            Assert-VdaPayloadDirectory -Path $payloadDirectory
            $payload = Get-VdaPayload `
                -Directory $payloadDirectory `
                -InstallArguments ([string]$config.InstallArguments)
            $state.InstallerPath = $payload.InstallerPath
            $state.TargetVersion = $payload.VersionRaw
            $state.TargetRelease = $payload.Release
            Save-VdaState -State $state -Path $paths.StateFile

            switch ([string]$state.Phase) {
                'Detect' {
                    $installedVda = Get-InstalledVda
                    if ($null -ne $installedVda) {
                        $comparison = Compare-VdaProductToPayload -Product $installedVda -Payload $payload
                        Write-VdaLog -Message "Installierter VDA: $($installedVda.DisplayName), Version=$($installedVda.DisplayVersion), Release=$($installedVda.Release). Ziel: Version=$($payload.VersionRaw), Release=$($payload.Release)."
                        if ($null -ne $comparison -and $comparison -ge 0) {
                            Assert-VdaBrokerAgentRunning
                            Complete-VdaUpdate -State $state -StateFile $paths.StateFile -TaskName $TaskName -Message 'Zielversion oder neuerer VDA ist bereits installiert.'
                            return 0
                        }
                        $state.OldVersion = $installedVda.DisplayVersion
                    }

                    $pendingReasons = @(Get-PendingRebootReasons)
                    if ($pendingReasons.Count -gt 0 -and -not [bool]$state.PreflightRebootDone) {
                        $state.PreflightRebootDone = $true
                        Save-VdaState -State $state -Path $paths.StateFile
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'Detect' `
                            -Reason "Ausstehender Neustart vor VDA-Aenderung: $($pendingReasons -join ', ')" `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }

                    if ($null -ne $installedVda) {
                        Set-VdaPhase -State $state -Phase 'Uninstall' -StateFile $paths.StateFile -Message 'Alter VDA erkannt; starte Deinstallationsphase.'
                    }
                    else {
                        Set-VdaPhase -State $state -Phase 'CleanupPvsAgent' -StateFile $paths.StateFile -Message 'Kein VDA installiert; alte PvsAgent-Dateien werden vor der Installation bereinigt.'
                    }
                    continue
                }

                'Uninstall' {
                    $installedVda = Get-InstalledVda
                    if ($null -eq $installedVda) {
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'CleanupPvsAgent' `
                            -Reason 'VDA ist deinstalliert; Neustart vor PvsAgent-Bereinigung und Neuinstallation.' `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }

                    if ([int]$state.UninstallAttempts -ge [int]$config.MaxUninstallAttempts) {
                        throw "VDA ist nach $($config.MaxUninstallAttempts) Deinstallationsversuchen weiterhin installiert."
                    }

                    $uninstallerLease = Find-CachedVdaSetup
                    if ($null -eq $uninstallerLease) {
                        $uninstaller = $payload.InstallerPath
                        Write-VdaLog -Level WARN -Message 'Gecachter Citrix-Uninstaller fehlt; der bereitgestellte VDA-Installer wird mit /removeall verwendet.'
                    }
                    else {
                        $uninstaller = [string]$uninstallerLease.Path
                    }

                    try {
                        $state.UninstallAttempts = [int]$state.UninstallAttempts + 1
                        Save-VdaState -State $state -Path $paths.StateFile
                        $uninstallArguments = '/removeall /quiet /noreboot /noresume /disableexperiencemetrics'
                        $exitCode = Invoke-MonitoredProcess `
                            -FilePath $uninstaller `
                            -Arguments $uninstallArguments `
                            -Operation "VDA-Deinstallation $($state.UninstallAttempts)/$($config.MaxUninstallAttempts)" `
                            -TimeoutMinutes ([int]$config.ProcessTimeoutMinutes)
                    }
                    finally {
                        Close-VdaTrustedExecutableLease -Lease $uninstallerLease
                    }
                    $state.LastExitCode = $exitCode
                    $state.LastCitrixResult = Get-CitrixResult -ExitCode $exitCode
                    Save-VdaState -State $state -Path $paths.StateFile

                    if ($exitCode -in @(0, 2, 3, 4, 8, 9, 14)) {
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'PostUninstall' `
                            -Reason "VDA-Deinstallation Exitcode $exitCode ($($state.LastCitrixResult))." `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }

                    if ([int]$state.UninstallAttempts -lt [int]$config.MaxUninstallAttempts) {
                        Write-VdaLog -Level WARN -Message "Deinstallation meldet Exitcode $exitCode. Ein weiterer Versuch folgt nach Neustart."
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'Uninstall' `
                            -Reason "Fehlertoleranter Wiederholungsversuch nach Exitcode $exitCode." `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }

                    throw "VDA-Deinstallation fehlgeschlagen: Exitcode $exitCode ($($state.LastCitrixResult))."
                }

                'PostUninstall' {
                    if ($null -eq (Get-InstalledVda)) {
                        Set-VdaPhase -State $state -Phase 'CleanupPvsAgent' -StateFile $paths.StateFile -Message 'Deinstallation verifiziert; PvsAgent-Restdateien werden vor der Neuinstallation bereinigt.'
                        continue
                    }

                    if ([int]$state.UninstallAttempts -lt [int]$config.MaxUninstallAttempts) {
                        Set-VdaPhase -State $state -Phase 'Uninstall' -StateFile $paths.StateFile -Message 'VDA ist nach Neustart noch registriert; Deinstallation wird wiederholt.'
                    }
                    else {
                        throw "VDA ist nach $($state.UninstallAttempts) Deinstallationsversuchen weiterhin in der Uninstall-Registry registriert."
                    }
                    continue
                }

                'CleanupPvsAgent' {
                    $pvsAgentDirectory = [string]$config.PvsAgentDirectory
                    if (-not (Test-Path -LiteralPath $pvsAgentDirectory)) {
                        Set-VdaPhase -State $state -Phase 'Install' -StateFile $paths.StateFile -Message 'Kein PvsAgent-Restordner vorhanden; starte Installationsphase.'
                        continue
                    }
                    if ([int]$state.PvsCleanupAttempts -ge [int]$config.MaxPvsCleanupAttempts) {
                        throw "PvsAgent-Restordner konnte nach $($config.MaxPvsCleanupAttempts) Versuchen nicht entfernt werden: $pvsAgentDirectory"
                    }

                    $state.PvsCleanupAttempts = [int]$state.PvsCleanupAttempts + 1
                    $state.LastMessage = "PvsAgent-Cleanup $($state.PvsCleanupAttempts)/$($config.MaxPvsCleanupAttempts) wird ausgefuehrt."
                    Save-VdaState -State $state -Path $paths.StateFile
                    try {
                        Remove-PvsAgentRemnants -Path $pvsAgentDirectory
                    }
                    catch {
                        $cleanupError = $_.Exception.Message
                        Write-VdaLog -Level WARN -Message "PvsAgent-Cleanup $($state.PvsCleanupAttempts) fehlgeschlagen: $cleanupError"
                        if ([int]$state.PvsCleanupAttempts -lt [int]$config.MaxPvsCleanupAttempts) {
                            return Request-VdaReboot `
                                -State $state `
                                -StateFile $paths.StateFile `
                                -NextPhase 'CleanupPvsAgent' `
                                -Reason "PvsAgent-Dateien sind noch gesperrt oder nicht zugreifbar: $cleanupError" `
                                -MaxReboots ([int]$config.MaxReboots) `
                                -DelaySeconds ([int]$config.RebootDelaySeconds) `
                                -NoReboot:([bool]$config.NoReboot)
                        }
                        throw "PvsAgent-Restordner konnte nach $($state.PvsCleanupAttempts) Versuchen nicht entfernt werden: $cleanupError"
                    }

                    Set-VdaPhase -State $state -Phase 'Install' -StateFile $paths.StateFile -Message 'PvsAgent-Restordner erfolgreich entfernt; starte Installationsphase.'
                    continue
                }

                'Install' {
                    $installedVda = Get-InstalledVda
                    if ($null -ne $installedVda) {
                        Set-VdaPhase -State $state -Phase 'Verify' -StateFile $paths.StateFile -Message 'VDA wurde vor Installationsstart erkannt; wechsle zur Verifikation.'
                        continue
                    }
                    if ([int]$state.InstallAttempts -ge [int]$config.MaxInstallAttempts) {
                        throw "Maximale Anzahl von $($config.MaxInstallAttempts) Installationsversuchen erreicht."
                    }

                    $state.InstallAttempts = [int]$state.InstallAttempts + 1
                    Save-VdaState -State $state -Path $paths.StateFile

                    $effectiveArguments = Get-EffectiveVdaInstallArguments -Payload $payload
                    $exitCode = Invoke-MonitoredProcess `
                        -FilePath $payload.InstallerPath `
                        -Arguments $effectiveArguments `
                        -Operation "VDA-Installation $($state.InstallAttempts)/$($config.MaxInstallAttempts)" `
                        -TimeoutMinutes ([int]$config.ProcessTimeoutMinutes)

                    $state.LastExitCode = $exitCode
                    $state.LastCitrixResult = Get-CitrixResult -ExitCode $exitCode
                    Save-VdaState -State $state -Path $paths.StateFile

                    if ($exitCode -in @(0, 8, 1641, 3010)) {
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'Verify' `
                            -Reason "VDA-Installation erfolgreich: Exitcode $exitCode ($($state.LastCitrixResult))." `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }
                    if ($exitCode -in @(3, 4, 9, 14)) {
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'ResumeInstall' `
                            -Reason "VDA-Installation muss nach Neustart fortgesetzt werden: Exitcode $exitCode ($($state.LastCitrixResult))." `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }
                    if ($exitCode -eq 7) {
                        Set-VdaPhase -State $state -Phase 'Verify' -StateFile $paths.StateFile -Message 'Installer meldet eine neuere vorhandene Version; verifiziere Installation.'
                        continue
                    }

                    if ([int]$state.InstallAttempts -lt [int]$config.MaxInstallAttempts) {
                        Write-VdaLog -Level WARN -Message "Installation meldet Exitcode $exitCode. Wiederholung nach Neustart."
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'Install' `
                            -Reason "Fehlertoleranter Installationswiederholungsversuch nach Exitcode $exitCode." `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }
                    throw "VDA-Installation fehlgeschlagen: Exitcode $exitCode ($($state.LastCitrixResult))."
                }

                'ResumeInstall' {
                    if (-not (Test-VdaResumeRequired)) {
                        Set-VdaPhase -State $state -Phase 'Verify' -StateFile $paths.StateFile -Message 'Keine Citrix-Resume-Datei vorhanden; wechsle zur Verifikation.'
                        continue
                    }
                    if ([int]$state.ResumeAttempts -ge [int]$config.MaxInstallAttempts) {
                        throw "Maximale Anzahl von $($config.MaxInstallAttempts) Citrix-Resume-Versuchen erreicht."
                    }

                    $preferRemotePc = $payload.InstallerName -match '(?i)CoreSetup'
                    $resumeSetupLease = Find-CachedVdaSetup -PreferRemotePc:$preferRemotePc
                    if ($null -eq $resumeSetupLease) {
                        throw 'Citrix-Resume-Datei ist vorhanden, aber gecachter Setup-Launcher fehlt.'
                    }
                    $resumeSetup = [string]$resumeSetupLease.Path

                    try {
                        $state.ResumeAttempts = [int]$state.ResumeAttempts + 1
                        Save-VdaState -State $state -Path $paths.StateFile
                        $exitCode = Invoke-MonitoredProcess `
                            -FilePath $resumeSetup `
                            -Arguments '' `
                            -Operation "Citrix VDA Installationsfortsetzung $($state.ResumeAttempts)" `
                            -TimeoutMinutes ([int]$config.ProcessTimeoutMinutes)
                    }
                    finally {
                        Close-VdaTrustedExecutableLease -Lease $resumeSetupLease
                    }
                    $state.LastExitCode = $exitCode
                    $state.LastCitrixResult = Get-CitrixResult -ExitCode $exitCode
                    Save-VdaState -State $state -Path $paths.StateFile

                    if ($exitCode -in @(0, 8)) {
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'Verify' `
                            -Reason "Citrix-Installationsfortsetzung erfolgreich: Exitcode $exitCode." `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }
                    if ($exitCode -eq 3) {
                        return Request-VdaReboot `
                            -State $state `
                            -StateFile $paths.StateFile `
                            -NextPhase 'ResumeInstall' `
                            -Reason 'Citrix-Installationsfortsetzung fordert weiteren Neustart an (Exitcode 3).' `
                            -MaxReboots ([int]$config.MaxReboots) `
                            -DelaySeconds ([int]$config.RebootDelaySeconds) `
                            -NoReboot:([bool]$config.NoReboot)
                    }
                    throw "Citrix-Installationsfortsetzung fehlgeschlagen: Exitcode $exitCode ($($state.LastCitrixResult))."
                }

                'Verify' {
                    if (Test-VdaResumeRequired) {
                        Set-VdaPhase -State $state -Phase 'ResumeInstall' -StateFile $paths.StateFile -Message 'Citrix-Resume-Datei ist weiterhin vorhanden; Installation wird fortgesetzt.'
                        continue
                    }

                    $installedVda = Get-InstalledVda
                    if ($null -eq $installedVda) {
                        if ([int]$state.InstallAttempts -lt [int]$config.MaxInstallAttempts) {
                            Set-VdaPhase -State $state -Phase 'Install' -StateFile $paths.StateFile -Message 'Nach Installation wurde kein VDA erkannt; erneuter Installationsversuch.'
                            continue
                        }
                        throw 'Nach der Installation wurde kein VDA in der Uninstall-Registry gefunden.'
                    }

                    $comparison = Compare-VdaProductToPayload -Product $installedVda -Payload $payload
                    if ($null -eq $comparison) {
                        throw "Installierte und erwartete VDA-Version konnten nicht sicher verglichen werden. Installiert='$($installedVda.DisplayVersion)', Installer='$($payload.VersionRaw)'."
                    }
                    if ($comparison -lt 0) {
                        throw "Installierter VDA ist aelter als der bereitgestellte Installer. Installiert='$($installedVda.DisplayVersion)', Ziel='$($payload.VersionRaw)'."
                    }

                    Assert-VdaBrokerAgentRunning

                    $pendingReasons = @(Get-PendingRebootReasons)
                    if ($pendingReasons.Count -gt 0) {
                        Write-VdaLog -Level WARN -Message "Nach erfolgreicher Installation bestehen noch Neustartindikatoren: $($pendingReasons -join ', ')."
                    }

                    Complete-VdaUpdate `
                        -State $state `
                        -StateFile $paths.StateFile `
                        -TaskName $TaskName `
                        -Message "VDA-Update erfolgreich. Installiert: $($installedVda.DisplayName), Version $($installedVda.DisplayVersion); BrokerAgent laeuft."
                    return 0
                }

                default {
                    throw "Unbekannte Orchestrator-Phase: $($state.Phase)"
                }
            }
        }

        throw 'Zu viele direkte Phasenwechsel in einem Lauf; Schutzabbruch.'
    }
    catch {
        Fail-VdaUpdate -State $state -StateFile $paths.StateFile -TaskName $TaskName -Message $_.Exception.Message
        return 1
    }
}

function Show-VdaUpdateStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$StateDirectory
    )

    $paths = Get-VdaUpdatePaths -Root $StateDirectory
    if (Test-Path -LiteralPath $paths.StateFile) {
        Get-Content -LiteralPath $paths.StateFile -Raw
    }
    else {
        Write-Host "Keine Zustandsdatei gefunden: $($paths.StateFile)"
    }

    if (Test-Path -LiteralPath $paths.LogFile) {
        Write-Host ''
        Write-Host 'Letzte 30 Logzeilen:'
        Get-Content -LiteralPath $paths.LogFile -Tail 30
    }
}

$script:VdaConfiguration = Get-VdaConfiguration -Path $ConfigPath
$script:VdaBootstrapLog = [string]$script:VdaConfiguration.StateDirectory + '\Logs\Citrix-VDA-Update-Bootstrap.log'
if (-not [string]::IsNullOrEmpty($HandoffNonce) -and $Action -ne 'Run') {
    throw 'HandoffNonce is accepted only for Action Run.'
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $stateDirectory = [string]$script:VdaConfiguration.StateDirectory
    $taskName = [string]$script:VdaConfiguration.TaskName
    try {
        $pathsForEntry = Initialize-VdaUpdateDirectory -Root $stateDirectory
        $script:VdaLogFile = $pathsForEntry.LogFile
        Write-VdaBootstrapLog -Message "Laufzeitverzeichnis initialisiert: '$stateDirectory'."
    }
    catch {
        Write-Error "Laufzeitverzeichnis konnte nicht initialisiert werden: $($_.Exception.Message)"
        exit 1
    }

    if ($Action -eq 'Run' -and -not [string]::IsNullOrEmpty($HandoffNonce)) {
        try {
            Write-VdaTaskHandoffAcknowledgement `
                -Paths $pathsForEntry `
                -HandoffNonce $HandoffNonce
        }
        catch {
            Write-VdaBootstrapLog -Level ERROR -Message "Geschuetzte SYSTEM-Handoff-Bestaetigung fehlgeschlagen: $($_.Exception.Message)"
            exit 1
        }
    }

    # A 32-bit software-distribution agent must not relaunch the mutable source
    # path. Stage the already parsed script and validated configuration below
    # the protected runtime root, then hand those immutable bytes to Sysnative.
    if (-not [Environment]::Is64BitProcess -and
        -not [string]::IsNullOrWhiteSpace($env:PROCESSOR_ARCHITEW6432)) {
        $bootstrapRoot = $pathsForEntry.BootstrapDir
        $bootstrapRunDirectory = Join-Path $bootstrapRoot ([guid]::NewGuid().ToString('N'))
        $bootstrapScript = Join-Path $bootstrapRunDirectory 'VDA-Update-Orchestrator.ps1'
        $bootstrapConfig = Join-Path $bootstrapRunDirectory 'vda-update.config.psd1'
        $bootstrapNamespaceGuard = $null
        $bootstrapRunDirectoryGuard = $null
        try {
            Assert-VdaRuntimeRootGuardHeld
            try {
                $bootstrapNamespaceGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($pathsForEntry.BootstrapDir)
            }
            catch {
                throw "Unable to freeze protected Bootstrap namespace before Sysnative staging: $($_.Exception.Message)"
            }
            Assert-NoReparsePointsInAncestors -Path $bootstrapRoot
            Assert-NoReparsePointsBelow -Path $bootstrapRoot
            Assert-VdaFileSystemObjectAclProtected -Path $bootstrapRoot

            Assert-NoReparsePointsInAncestors -Path $bootstrapRunDirectory
            $null = New-Item -ItemType Directory -Path $bootstrapRunDirectory -ErrorAction Stop
            Assert-NoReparsePointsInAncestors -Path $bootstrapRunDirectory
            Assert-NoReparsePointsBelow -Path $bootstrapRunDirectory
            Set-ProtectedVdaDirectoryAcl -Path $bootstrapRunDirectory
            try {
                $bootstrapRunDirectoryGuard = [VdaSecurity.NoDeletePathGuard]::OpenRuntimeRootLocked($bootstrapRunDirectory)
            }
            catch {
                throw "Unable to retain protected Sysnative run namespace: $($_.Exception.Message)"
            }
            Assert-NoReparsePointsInAncestors -Path $bootstrapRunDirectory
            Assert-NoReparsePointsBelow -Path $bootstrapRunDirectory
            Assert-VdaFileSystemObjectAclProtected -Path $bootstrapRunDirectory

            Write-VdaTrustedTaskArtifacts `
                -ScriptPath $bootstrapScript `
                -ConfigPath $bootstrapConfig `
                -ExecutingScriptContent $script:VdaExecutingScriptContent `
                -Configuration $script:VdaConfiguration
            foreach ($artifact in @($bootstrapScript, $bootstrapConfig)) {
                Assert-NoReparsePointsInAncestors -Path $artifact
                Assert-VdaFileSystemObjectAclProtected -Path $artifact
            }

            $nativePowerShell = "$env:SystemRoot\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
            if (-not (Test-Path -LiteralPath $nativePowerShell -PathType Leaf)) {
                throw "64-Bit-PowerShell wurde nicht gefunden: $nativePowerShell"
            }
            $nativeArguments = @(
                '-NoLogo',
                '-NoProfile',
                '-NonInteractive',
                '-ExecutionPolicy',
                'Bypass',
                '-File',
                "`"$bootstrapScript`"",
                '-Action',
                $Action,
                '-ConfigPath',
                "`"$bootstrapConfig`""
            )
            Assert-VdaRuntimeRootGuardHeld
            $nativeProcess = Start-Process `
                -FilePath $nativePowerShell `
                -ArgumentList $nativeArguments `
                -Wait `
                -PassThru `
                -WindowStyle Hidden
            exit [int]$nativeProcess.ExitCode
        }
        catch {
            Write-VdaBootstrapLog -Level ERROR -Message "64-Bit-Neustart aus geschuetzten In-Memory-Artefakten fehlgeschlagen: $($_.Exception.Message)"
            exit 1
        }
        finally {
            if ($null -ne $bootstrapRunDirectoryGuard) {
                $bootstrapRunDirectoryGuard.Dispose()
                $bootstrapRunDirectoryGuard = $null
            }
            if ($null -ne $bootstrapNamespaceGuard) {
                $bootstrapNamespaceGuard.Dispose()
                $bootstrapNamespaceGuard = $null
            }
            foreach ($artifact in @($bootstrapScript, $bootstrapConfig)) {
                if (Test-Path -LiteralPath $artifact) {
                    $item = Get-Item -LiteralPath $artifact -Force -ErrorAction SilentlyContinue
                    if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                        Remove-Item -LiteralPath $artifact -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            if (Test-Path -LiteralPath $bootstrapRunDirectory -PathType Container) {
                Remove-Item -LiteralPath $bootstrapRunDirectory -Force -ErrorAction SilentlyContinue
            }
        }
    }

    switch ($Action) {
        'Start' {
            if ($null -ne (Get-VdaScheduledTaskByExactName -Name $taskName)) {
                throw "Scheduled task '$taskName' already exists. Refusing to replace or disable it; inspect it before using this orchestrator."
            }
            try {
                $startingState = New-VdaState
                $startingState.LastMessage = 'VDA-Update gestartet; Installer und Konfiguration werden vorab geprueft.'
                Save-VdaState -State $startingState -Path $pathsForEntry.StateFile
                Install-VdaUpdateTask `
                    -ExecutingScriptContent $script:VdaExecutingScriptContent `
                    -StateDirectory $stateDirectory `
                    -Configuration $script:VdaConfiguration `
                    -TaskName $taskName
                Write-VdaLog -Message 'Start successful: the orchestrator was handed off to the SYSTEM task. Exit code 0.'
                Write-VdaBootstrapLog -Message 'Start successful; returning exit code 0 to the calling deployment tool.'
                exit 0
            }
            catch {
                $startError = $_.Exception.Message
                Write-VdaBootstrapLog -Level ERROR -Message "Start failed; returning exit code 1 to the calling deployment tool. Error: $startError"
                try {
                    $failedState = Read-VdaState -Path $pathsForEntry.StateFile
                    Fail-VdaUpdate `
                        -State $failedState `
                        -StateFile $pathsForEntry.StateFile `
                        -TaskName $taskName `
                        -Message $startError
                }
                catch {
                    Write-VdaBootstrapLog -Level ERROR -Message "Fehlerstatus konnte nicht geschrieben werden: $($_.Exception.Message)"
                }
                exit 1
            }
        }
        'Run' {
            $result = Invoke-VdaUpdateRun -StateDirectory $stateDirectory -TaskName $taskName
            Write-VdaBootstrapLog -Message "SYSTEM-Aufgabenlauf beendet; Exitcode=$result."
            exit [int]$result
        }
        'Status' {
            Show-VdaUpdateStatus -StateDirectory $stateDirectory
        }
        'RemoveTask' {
            if (-not (Test-IsAdministrator)) {
                throw 'Action RemoveTask muss als Administrator oder SYSTEM ausgefuehrt werden.'
            }
            $task = Get-VdaScheduledTaskByExactName -Name $taskName
            if ($null -ne $task) {
                if (-not (Test-VdaScheduledTaskOwnership -Task $task -Paths $pathsForEntry)) {
                    throw "Scheduled task '$taskName' does not match this orchestrator's protected action and will not be removed."
                }
                Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
                Write-VdaLog -Message "Geplante Aufgabe entfernt: $taskName"
            }
            else {
                Write-VdaLog -Level WARN -Message "Geplante Aufgabe wurde nicht gefunden: $taskName"
            }
        }
    }
    }
    finally {
        if ($null -ne $script:VdaRuntimeRootGuard) {
            $script:VdaRuntimeRootGuard.Dispose()
            $script:VdaRuntimeRootGuard = $null
        }
    }
}
