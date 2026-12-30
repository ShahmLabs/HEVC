' Summary: Launch Invoke-HEVCUnattended.ps1
' Description: Run the configured worker without a console and wait for completion.
' Name: LaunchHEVCUnattended.vbs
' Component: HEVC
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Media\HEVC\CoordinateEncoding
' Parameters: None
' Dependencies: PowerShell 7 and Windows Script Host, Invoke-HEVCUnattended.ps1
' Permissions: HEVC operator with access to the configured media and worker paths
' Inputs: Drain between transactions and validate staging evidence before replacement.
' Outputs: Worker execution via Invoke-HEVCUnattended.ps1
' Logging: Worker logs and Task Scheduler history
' ExitCodes: Forwards child status or reports a launcher error.
' SideEffects: Authorized runs can replace library media.
' Recovery: Reconcile pending transactions against rollback records.
' Example: Scheduled action for \HomeLab\Media\HEVC\CoordinateEncoding
WScript.Quit(CreateObject("WScript.Shell").Run("""D:\Services\HEVC\Workers\HEVCBackgroundSupervisor.exe"" --config ""D:\Services\HEVC\Configuration\Tasks\HEVCUnattendedCoordinator.xml""", 0, True))
