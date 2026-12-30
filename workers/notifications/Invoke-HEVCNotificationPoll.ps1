<#
.SYNOPSIS
Capture notification polling results.
.DESCRIPTION
Run the notification sender and redact output before logging.
.EXAMPLE
Get-Help .\Invoke-HEVCNotificationPoll.ps1 -Full
.NOTES
Name: Invoke-HEVCNotificationPoll.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\HEVC\SendNotifications
Parameters: None
Dependencies: PowerShell 7
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Run the notification sender and redact output before logging.
Outputs: Capture notification polling results.
Logging: D:\Services\HEVC\Logs
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: Starts a child process that may send messages.
Recovery: Check the daily poll log before retrying.
#>
#requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root='D:\Services\HEVC\Workers'
$source=Join-Path $root 'Send-HEVCNotifications.ps1'
$logDir=Join-Path 'D:\Services\HEVC' 'Logs\Notifications'
. (Join-Path $PSScriptRoot 'Set-HEVCProcessContainment.ps1')
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$dayLog=Join-Path $logDir ('Poll-'+(Get-Date -Format 'yyyyMMdd')+'.log')
$runId=(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$PID
function Redact([string]$v) {
    $v=[regex]::Replace($v,'(?i)Bearer\s+[^\s"''<>]+','Bearer [REDACTED]')
    $v=[regex]::Replace($v,'https://(?:discord(?:app)?\.com)/api/webhooks/[^\s"''<>]+','[REDACTED DISCORD WEBHOOK]')
    return $v
}
function Record([string]$message) {
    $entry='['+(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')+'] '+(Redact $message)
    [IO.File]::AppendAllText($dayLog,$entry+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
}
$code=1
try {
    Record ('START: HEVC notification poll pid='+$PID+' run='+$runId)
    if(-not (Test-Path -LiteralPath $source -PathType Leaf)){throw 'Installed notification bridge missing'}
    $code=Invoke-HEVCBackgroundChild $source @('-Mode','Run') {param($line) Record ('BRIDGE: '+$line)}
    if($code -ne 0){Record ('FAIL: bridge exited code='+$code)}else{Record 'COMPLETE: exit=0'}
} catch {
    Record ('FATAL: '+$_.Exception.Message)
    $code=1
}
exit $code