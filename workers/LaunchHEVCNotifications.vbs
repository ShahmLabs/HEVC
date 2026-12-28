' Summary: Launch Invoke-HEVCNotificationPoll.ps1
' Description: Run the configured worker without a console and wait for completion.
' Name: LaunchHEVCNotifications.vbs
' Component: HEVC
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Media\HEVC\SendNotifications
' Parameters: None
' Dependencies: PowerShell 7 and Windows Script Host, Invoke-HEVCNotificationPoll.ps1
' Permissions: HEVC operator with access to the configured media and worker paths
' Inputs: Run the notification sender and redact output before logging.
' Outputs: Worker execution via Invoke-HEVCNotificationPoll.ps1
' Logging: D:\Services\HEVC\Logs
' ExitCodes: Forwards child status or reports a launcher error.
' SideEffects: Starts a child process that may send messages.
' Recovery: Check the daily poll log before retrying.
' Example: Scheduled action for \HomeLab\Media\HEVC\SendNotifications
Option Explicit

Dim shell, cmd, rc, fso, log

Set shell = CreateObject("WScript.Shell")

cmd = Chr(34) & "C:\Program Files\PowerShell\7\pwsh.exe" & Chr(34)
cmd = cmd & " -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "
cmd = cmd & Chr(34) & "D:\Services\HEVC\Workers\Invoke-HEVCNotificationPoll.ps1" & Chr(34)

On Error Resume Next

rc = shell.Run(cmd, 0, True)

If Err.Number <> 0 Then
    Dim errCode
    errCode = Err.Number
    Err.Clear

    Set fso = CreateObject("Scripting.FileSystemObject")
    Set log = fso.OpenTextFile("D:\Services\HEVC\Logs\Notifications\Launcher-Errors.log", 8, True)

    log.WriteLine Now & " | Launcher error: " & errCode
    log.Close

    WScript.Quit 1
End If

WScript.Quit rc