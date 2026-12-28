' Summary: Launch Test-HEVCEncoding.ps1
' Description: Run the configured worker without a console and wait for completion.
' Name: LaunchHEVCValidation.vbs
' Component: HEVC
' Maintainer: HomeLab
' Execution: Scheduled
' Trigger: \HomeLab\Media\HEVC\ValidateEncoding
' Parameters: None
' Dependencies: PowerShell 7 and Windows Script Host, Test-HEVCEncoding.ps1
' Permissions: HEVC operator with access to the configured media and worker paths
' Inputs: Check source identity, audio and video quality before reporting validation.
' Outputs: Worker execution via Test-HEVCEncoding.ps1
' Logging: Worker logs and Task Scheduler history
' ExitCodes: Waits for the worker without forwarding its exit code.
' SideEffects: Creates staged encodes, hashes and reports.
' Recovery: Keep the source intact and repeat validation after resolving errors.
' Example: Scheduled action for \HomeLab\Media\HEVC\ValidateEncoding
CreateObject("WScript.Shell").Run """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -ExecutionPolicy Bypass -File ""D:\Services\HEVC\Workers\Test-HEVCEncoding.ps1"" -Mode RunOnce", 0, True
