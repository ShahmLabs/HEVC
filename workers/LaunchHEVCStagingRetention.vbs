' Summary: Launch Invoke-HEVCStagingRetention.ps1
' Description: Run the configured worker without a console and wait for completion.
' Name: LaunchHEVCStagingRetention.vbs
' Component: HEVC
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Media\HEVC\MaintainStaging
' Parameters: None
' Dependencies: PowerShell 7 and Windows Script Host, Invoke-HEVCStagingRetention.ps1
' Permissions: HEVC operator with access to the configured media and worker paths
' Inputs: Check the committed replacement, age threshold and rollback evidence before removal.
' Outputs: Worker execution via Invoke-HEVCStagingRetention.ps1
' Logging: Worker logs and Task Scheduler history
' ExitCodes: Forwards child status or reports a launcher error.
' SideEffects: Confirmed apply mode can delete staging files.
' Recovery: Recover from verified rollback media and the retirement ledger.
' Example: Scheduled action for \HomeLab\Media\HEVC\MaintainStaging
Set sh = CreateObject("WScript.Shell")
cmd = "pwsh.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " & Chr(34) & "D:\Services\HEVC\Workers\Invoke-HEVCStagingRetention.ps1" & Chr(34) & " -Mode Apply -ConfirmDeletion"
WScript.Quit sh.Run(cmd, 0, True)