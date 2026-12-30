<#
.SYNOPSIS
Coordinate a controlled HEVC trial.
.DESCRIPTION
Validate the worker and commit helper before processing staged media.
.EXAMPLE
Get-Help .\Invoke-HEVCCoordinator.ps1 -Full
.NOTES
Name: Invoke-HEVCCoordinator.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Operator invocation
Trigger: Operator invocation
Parameters: [ValidateSet('Preview','SelfTest','Install','Trial')][string]$Mode='Preview', [switch]$CommitValidated
Dependencies: PowerShell 7, Sonarr
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Validate the worker and commit helper before processing staged media.
Outputs: Coordinate a controlled HEVC trial.
Logging: Calling process output and errors
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: An authorized trial can change the library.
Recovery: Reconcile processing history and retain the original file.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Preview','SelfTest','Install','Trial')][string]$Mode='Preview',
    [switch]$CommitValidated
)
$ErrorActionPreference='Stop'
$Root='D:\Services\HEVC\Workers'
$Worker=Join-Path $Root 'Test-HEVCEncoding.ps1'
$Commit=Join-Path $Root 'Invoke-HEVCCommit.ps1'
$Journal=Join-Path 'D:\Services\HEVC' 'State\ProcessingHistory.jsonl'
$StageRoot='F:\Media\HEVC\Staging'
$Destination=Join-Path $Root 'Invoke-HEVCCoordinator.ps1'
$TaskName='ValidateEncoding'
$ExpectedWorkerHash='EF3CD819C380AB925CFA713B04AF057246E070942F5EE34CC41E6C5DB6725B23'
$ExpectedCommitHash='CD17655077FCD4BF10FD86F140F4BE0CCBF76D8B5AF29094F0D937BEFE707425'
function Assert([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Hash([string]$File) { return (Get-FileHash -LiteralPath $File -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant() }
function Read-History([string]$Path) {
    $latest=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return ,$latest }
    $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try {
        $reader=[IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false),$true)
        try {
            $lineNum=0
            while ($null -ne ($line=$reader.ReadLine())) {
                $lineNum++
                Assert (-not [string]::IsNullOrWhiteSpace($line)) "Empty journal line $lineNum"
                try {$event=ConvertFrom-Json -InputObject $line -ErrorAction Stop}
                catch {throw "Corrupt journal at line $lineNum : $($_.Exception.Message)"}
                Assert (-not [string]::IsNullOrWhiteSpace([string]$event.Key)) "Missing journal key at line $lineNum"
                Assert ([string]$event.Status -in @('STARTED','VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED','COMMITTED')) "Unexpected journal state at line $lineNum"
                $latest[[string]$event.Key]=$event
            }
        } finally {$reader.Dispose()}
    } finally {$stream.Dispose()}
    return ,$latest
}
function EligibleNewEvent($Before,$After) {
    $new=@($After.Values | Where-Object {-not $Before.ContainsKey([string]$_.Key)})
    Assert ($new.Count -le 1) 'More than one new source version detected; automatic commit refused'
    if ($new.Count -eq 0) {return $null}
    Assert ([string]$new[0].Status -eq 'VALIDATED_STAGED_ONLY') "New source finished with $($new[0].Status); commit refused"
    $id=[int]$new[0].EpisodeFileId
    Assert ($id -gt 0) 'Invalid new episode-file ID'
    $manifestFile=Join-Path (Join-Path $StageRoot ([string]$id)) 'Result.json'
    Assert (Test-Path -LiteralPath $manifestFile -PathType Leaf) 'Validated manifest missing'
    $manifest=Get-Content -LiteralPath $manifestFile -Raw -ErrorAction Stop | ConvertFrom-Json -Depth 30
    Assert ([string]$manifest.Status -eq 'VALIDATED_STAGED_ONLY') 'Manifest status mismatch'
    Assert ([string]$manifest.HistoryKey -ceq [string]$new[0].Key) 'Manifest history key mismatch'
    Assert ([string]$manifest.SourceSHA256 -ieq [string]$new[0].SourceSHA256) 'Manifest source hash mismatch'
    Assert ([int]$manifest.EpisodeFileId -eq $id) 'Manifest episode-file ID mismatch'
    return $id
}
function Check-Prerequisites {
    $task=Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -ErrorAction Stop
    Assert ($task.State -eq 'Disabled') "Worker task must be Disabled, currently $($task.State)"
    Assert (Test-Path -LiteralPath $Worker -PathType Leaf) 'Installed worker missing'
    Assert (Test-Path -LiteralPath $Commit -PathType Leaf) 'Commit engine missing'
    Assert ((Hash $Worker) -eq $ExpectedWorkerHash) 'Worker hash differs from installed Step 2 version'
    Assert ((Hash $Commit) -eq $ExpectedCommitHash) 'Commit engine hash differs from installed Step 3 version'
    $active=@(Get-CimInstance Win32_Process | Where-Object {
        $_.Name -eq 'pwsh.exe' -and $_.ProcessId -ne $PID -and
        ($_.CommandLine -match 'Test-HEVCEncoding\.ps1|Invoke-HEVCCommit\.ps1|Invoke-HEVCCoordinator\.ps1')
    })
    Assert ($active.Count -eq 0) 'HEVC worker, commit, or coordinator process already running'
}
function Run-Checked([string]$File,[string[]]$Arguments) {
    . (Join-Path $PSScriptRoot 'Set-HEVCProcessContainment.ps1')
    $code=Invoke-HEVCBackgroundChild $File $Arguments {param($line) Write-Host $line}
    Assert ($code -eq 0) "Command failed (exit $code): $File"
}
# Self-test avoids production media, APIs, credentials, and journal modifications.
function Invoke-SelfTest {
    $temp=Join-Path $env:TEMP ('hevc-coordinator-test-'+[guid]::NewGuid().ToString('N'))
    New-Item -Path $temp -ItemType Directory -ErrorAction Stop | Out-Null
    try {
        $file=Join-Path $temp 'history.jsonl'
        $hash=('A'*64)
        $key=('7|'+$hash+'|f:\media\tv shows\sample.mkv')
        $before=Read-History $file
        Assert ($before.Count -eq 0) 'Missing journal should produce zero events'
        $event=[ordered]@{Key=$key;EpisodeFileId=7;SourceSHA256=$hash;Status='STARTED'}
        ($event|ConvertTo-Json -Compress) | Set-Content -LiteralPath $file -Encoding utf8
        $after=Read-History $file
        Assert ($after.Count -eq 1) 'Journal parsing failed'
        Assert ([string]$after[$key].Status -eq 'STARTED') 'Journal state incorrect'
        $event.Status='VALIDATED_STAGED_ONLY'
        ($event|ConvertTo-Json -Compress) | Add-Content -LiteralPath $file -Encoding utf8
        $newer=Read-History $file
        Assert ([string]$newer[$key].Status -eq 'VALIDATED_STAGED_ONLY') 'Latest-state journal replay failed'
        Write-Host 'SELFTEST PASS: journal replay, state transition, and missing-history handling.'
    } finally {Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue}
}
$mutex=$null
$held=$false
try {
    if ($Mode -eq 'SelfTest') {Invoke-SelfTest;return}
    Check-Prerequisites
    if ($Mode -eq 'Preview') {
        $hist=Read-History $Journal
        Write-Host 'PREVIEW PASS: Step 2 worker and Step 3 commit engine hashes verified.'
        Write-Host "Scheduled task: Disabled. Existing tracked source versions: $($hist.Count)"
        Write-Host 'Integration will invoke encoding first and commit only a NEW, validated history entry.'
        Write-Host 'No scheduled tasks, journal, torrents, or library media modified.'
        return
    }
    if ($Mode -eq 'Install') {
        Assert (-not (Test-Path -LiteralPath $Destination)) 'Coordinator already exists, refusing overwrite'
        Invoke-SelfTest
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        Copy-Item -LiteralPath $PSCommandPath -Destination $Destination -ErrorAction Stop
        Assert ((Hash $Destination) -eq (Hash $PSCommandPath)) 'Installed coordinator hash mismatch'
        Write-Host "INSTALLED: $Destination"
        Write-Host 'The disabled scheduled task and its action remain unchanged. No encoding or replacement performed.'
        return
    }
    Assert ($Mode -eq 'Trial') 'Invalid mode'
    $mutex=[Threading.Mutex]::new($false,'Local\MediaHEVCCoordinator')
    try {$held=$mutex.WaitOne(0)} catch [Threading.AbandonedMutexException] {$held=$true}
    Assert $held 'Coordinator already running'
    $before=Read-History $Journal
    Write-Host 'TRIAL: running exactly one staging-only worker cycle.'
    Run-Checked $Worker @('-Mode','RunOnce')
    $after=Read-History $Journal
    $id=EligibleNewEvent $before $after
    if ($null -eq $id) {Write-Host 'TRIAL: no newly validated source version. No commit.';return}
    Write-Host "TRIAL: new validated episode-file ID $id. Running guarded commit preview."
    Run-Checked $Commit @('-Mode','Preview','-EpisodeFileId',[string]$id)
    if (-not $CommitValidated.IsPresent) {
        Write-Host 'TRIAL STAGED ONLY: add -CommitValidated for an explicitly approved production replacement.'
        return
    }
    Write-Host 'TRIAL: explicit commit authorization supplied. Original will be backed up and torrent hardlink preserved.'
    Run-Checked $Commit @('-Mode','Commit','-EpisodeFileId',[string]$id,'-AllowCommit')
    Write-Host 'COMMIT ENGINE FINISHED. Manual Sonarr rescan and Jellyfin verification are still required.'
    Write-Host 'The journal retains VALIDATED_STAGED_ONLY until a subsequent verified reconciliation step is implemented.'
} finally {
    if ($held) {$mutex.ReleaseMutex()}
    if ($null -ne $mutex) {$mutex.Dispose()}
}
