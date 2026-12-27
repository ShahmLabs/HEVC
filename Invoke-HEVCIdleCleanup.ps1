<#
.SYNOPSIS
Wait for an idle cleanup window.
.DESCRIPTION
Check processes and scheduler state before starting the torrent cleanup worker.
.EXAMPLE
Get-Help .\Invoke-HEVCIdleCleanup.ps1 -Full
.NOTES
Name: Invoke-HEVCIdleCleanup.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\HEVC\CleanTorrents
Parameters: [ValidateSet('SelfTest','Apply')][string]$Mode='Apply', [ValidateRange(1,365)][int]$MaximumAgeDays=14, [ValidateRange(1,2147483647)][int]$MaxDeletes=2147483647, [switch]$AuthorizeTorrentDeletion, [ValidateRange(5,300)][int]$RecheckSeconds=20, [ValidateRange(1,48)][int]$MaximumWaitHours=24
Dependencies: PowerShell 7, qBittorrent
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Check processes and scheduler state before starting the torrent cleanup worker.
Outputs: Wait for an idle cleanup window.
Logging: D:\Services\HEVC\Logs
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: May start authorized torrent removal.
Recovery: Inspect the cleanup ledger before another attempt.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('SelfTest','Apply')][string]$Mode='Apply',
    [ValidateRange(1,365)][int]$MaximumAgeDays=14,
    [ValidateRange(1,2147483647)][int]$MaxDeletes=2147483647,
    [switch]$AuthorizeTorrentDeletion,
    [ValidateRange(5,300)][int]$RecheckSeconds=20,
    [ValidateRange(1,48)][int]$MaximumWaitHours=24
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSCommandPath
if($Mode -eq 'Apply') {
    $containmentModule=Join-Path $root 'Set-HEVCProcessContainment.ps1'
    if(-not (Test-Path -LiteralPath $containmentModule -PathType Leaf)){throw 'HEVC process-containment module missing. Refusing to launch curl or cleanup worker.'}
    . $containmentModule
    Initialize-HEVCProcessContainment -Role CleanupLauncher -ScriptPath $PSCommandPath | Out-Null
}
$worker=Join-Path $root 'Invoke-HEVCTorrentCleanup.ps1'
$logDir=Join-Path 'D:\Services\HEVC' 'Logs\Torrent-Cleanup'
$script:log=$null
function Say([string]$message) {
    $line='[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$message
    Write-Host $line
    if($script:log) {[IO.File]::AppendAllText($script:log,$line+"`n",[Text.UTF8Encoding]::new($false))}
}
function Busy {
    $processes=@(Get-CimInstance Win32_Process | Where-Object {
        $_.ProcessId -ne $PID -and $_.Name -in @('pwsh.exe','powershell.exe') -and $_.CommandLine -and
        $_.CommandLine -match 'Test-HEVCEncoding|Invoke-HEVCUnattended\.ps1|Invoke-HEVCCommit|Run-Media-HEVC-Overnight'
    })
    $taskNames=@('CoordinateEncoding','ValidateEncoding','MaintainStaging')
    $busyTask=$false
    foreach($name in $taskNames){$task=Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $name -ErrorAction Stop;if($task.State -eq 'Running'){$busyTask=$true}}
    return ($processes.Count -gt 0 -or $busyTask)
}
if($Mode -eq 'SelfTest') {
    $tokens=$null;$parseErrors=$null
    $null=[Management.Automation.Language.Parser]::ParseFile($PSCommandPath,[ref]$tokens,[ref]$parseErrors)
    if(@($parseErrors).Count -gt 0){throw "PowerShell parser rejected idle wrapper: $($parseErrors[0].Message)"}
    if(-not (Test-Path -LiteralPath $worker -PathType Leaf)){throw 'Installed V3 cleanup worker missing'}
    $source=[IO.File]::ReadAllText($worker)
    if($source -notmatch 'ValidateRange\(1,2147483647\)' -or $source -notmatch 'DEFERRED: an HEVC operation became active' -or $source -notmatch 'Local\\MediaHEVCUnattendedController' -or $source -notmatch 'GetStageRetirementStates') {throw 'Cleanup worker retirement-ledger/shared-lock reconciliation is not installed'}
    Say 'SELFTEST PASS: installed worker includes unlimited limit, idle-race deferral, shared controller mutex and staging-retirement ledger support'
    return
}
if(-not $AuthorizeTorrentDeletion){throw 'Apply requires existing -AuthorizeTorrentDeletion argument'}
if(-not (Test-Path -LiteralPath $worker -PathType Leaf)){throw 'Installed cleanup worker missing'}
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$script:log=Join-Path $logDir ('IdleWait-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$PID+'.log')
$deadline=(Get-Date).AddHours($MaximumWaitHours)
Say 'START: idle-aware cleanup launcher, original integrity validation remains in V3 worker'
$wasDeferred=$false
$lastStatus=[DateTime]::MinValue
while($true) {
    # MEDIA-MAINTENANCE-DRAIN-V1
    if (Test-Path -LiteralPath (Join-Path 'D:\Services\HEVC' 'State\MaintenanceDrain.request.json')) {
        Say 'DEFERRED: maintenance drain requested, no torrent cleanup attempted'
        exit 0
    }
    if((Get-Date) -ge $deadline){Say 'DEFERRED: maximum wait reached, next scheduled run can retry';exit 0}
    if(Busy) {
        if(-not $wasDeferred){Say 'DEFERRED: HEVC encoder or coordinator active, waiting without starting cleanup';$wasDeferred=$true}
        if(((Get-Date)-$lastStatus).TotalMinutes -ge 15){Say 'WAIT: HEVC operation still active';$lastStatus=Get-Date}
        Start-Sleep -Seconds $RecheckSeconds
        continue
    }
    # NOV24-RECOVERY-V1: do not invoke destructive worker during dependency outage.
    try {
        $http=& curl.exe --noproxy '*' -s --connect-timeout 3 --max-time 8 -o NUL -w '%{http_code}' 'http://127.0.0.1:9432/' 2>$null
        $ready=($LASTEXITCODE -eq 0 -and "$http" -match '^(200|401|403)$')
    } catch {$ready=$false}
    if(-not $ready){
        if(((Get-Date)-$lastStatus).TotalMinutes -ge 15){Say 'DEFERRED: qBittorrent HTTP unavailable; no cleanup attempted';$lastStatus=Get-Date}
        Start-Sleep -Seconds $RecheckSeconds
        continue
    }
    Say 'IDLE: starting V3 cleanup with existing integrity checks'
    & (Get-Command pwsh -ErrorAction Stop).Source -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $worker -Mode Apply -MaximumAgeDays $MaximumAgeDays -MaxDeletes $MaxDeletes -AuthorizeTorrentDeletion
    $result=$LASTEXITCODE
    if($result -eq 75) {
        Say 'DEFERRED: encoder started at worker lock boundary, returning to idle checks'
        $wasDeferred=$true
        Start-Sleep -Seconds $RecheckSeconds
        continue
    }
    if($result -ne 0){Say "FAILED: V3 worker exit=$result";exit $result}
    Say 'COMPLETE: V3 cleanup executed successfully'
    exit 0
}