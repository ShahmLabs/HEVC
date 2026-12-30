' Summary: Launch Invoke-HEVCIdleCleanup.ps1
' Description: Run the configured worker without a console and wait for completion.
' Name: LaunchHEVCTorrentCleanup.vbs
' Component: HEVC
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Media\HEVC\CleanTorrents
' Parameters: None
' Dependencies: PowerShell 7 and Windows Script Host, Invoke-HEVCIdleCleanup.ps1
' Permissions: HEVC operator with access to the configured media and worker paths
' Inputs: Check processes and scheduler state before starting the torrent cleanup worker.
' Outputs: Worker execution via Invoke-HEVCIdleCleanup.ps1
' Logging: Worker logs and Task Scheduler history
' ExitCodes: Waits for the worker without forwarding its exit code.
' SideEffects: May start authorized torrent removal.
' Recovery: Inspect the cleanup ledger before another attempt.
' Example: Scheduled action for \HomeLab\Media\HEVC\CleanTorrents
WScript.Quit(CreateObject("WScript.Shell").Run("""D:\Services\HEVC\Workers\HEVCBackgroundSupervisor.exe"" --config ""D:\Services\HEVC\Configuration\Tasks\HEVCTorrentCleanup.xml""", 0, True))
