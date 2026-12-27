' Summary: Launch Set-TorrentCalendarPolicy.ps1
' Description: Run the configured worker without a console and wait for completion.
' Name: LaunchTorrentCalendarPolicy.vbs
' Component: HEVC
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Media\Torrents\EnforceSharingPolicy
' Parameters: None
' Dependencies: PowerShell 7 and Windows Script Host, Set-TorrentCalendarPolicy.ps1
' Permissions: HEVC operator with access to the configured media and worker paths
' Inputs: Read the local queue and defer while HEVC operations are busy.
' Outputs: Worker execution via Set-TorrentCalendarPolicy.ps1
' Logging: Worker logs and Task Scheduler history
' ExitCodes: Forwards child status or reports a launcher error.
' SideEffects: May update torrent sharing limits.
' Recovery: Restore the previous qBittorrent limits.
' Example: Scheduled action for \HomeLab\Media\Torrents\EnforceSharingPolicy
WScript.Quit(CreateObject("WScript.Shell").Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\Services\HEVC\Workers\Set-TorrentCalendarPolicy.ps1""", 0, True))
