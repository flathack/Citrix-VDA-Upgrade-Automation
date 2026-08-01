@{
    # Directory containing the Citrix-signed VDA installer. The orchestrator selects the
    # highest detectable VDA release/version from supported installer filenames.
    InstallerDirectory    = 'C:\VDA-Installer'

    # Start with these safe unattended arguments. Add deployment-specific options such
    # as /controllers only after validating them against your Citrix documentation.
    InstallArguments      = '/quiet /noreboot /noresume'

    # Security-sensitive SYSTEM runtime location. This exact path and task name are
    # intentionally fixed; the script creates and verifies restrictive ACLs before
    # staging the script, configuration, state, logs, or payload.
    StateDirectory        = 'C:\ProgramData\Citrix-VDA-Update'
    TaskName              = 'Citrix VDA Update Orchestrator'

    # Optional compact status file. Leave empty, or use only the protected child path
    # C:\ProgramData\Citrix-VDA-Update\AdminStatus with a file name (not a path).
    AdminStatusDirectory  = ''
    AdminStatusLogName    = 'Citrix-VDA-Update-Status.log'

    # This is the only path that can be recursively removed by the cleanup phase.
    PvsAgentDirectory     = 'C:\ProgramData\Citrix\PvsAgent'

    # Safety limits. Attempt/reboot values must be integers from 1 through 10,
    # ProcessTimeoutMinutes from 1 through 720, and RebootDelaySeconds from 0
    # through 3600. Other types or values fail closed.
    MaxUninstallAttempts  = 3
    MaxPvsCleanupAttempts = 3
    MaxInstallAttempts    = 3
    MaxReboots            = 5
    ProcessTimeoutMinutes = 120
    RebootDelaySeconds    = 30

    # Set to $true only when a tested external deployment system owns reboot control.
    NoReboot              = $false
}
