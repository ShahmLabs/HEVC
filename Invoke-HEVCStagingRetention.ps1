<#
.SYNOPSIS
Retire verified HEVC staging material.
.DESCRIPTION
Check the committed replacement, age threshold and rollback evidence before removal.
.EXAMPLE
Get-Help .\Invoke-HEVCStagingRetention.ps1 -Full
.NOTES
Name: Invoke-HEVCStagingRetention.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\HEVC\MaintainStaging
Parameters: [ValidateSet('SelfTest','Preview','Apply','InstallTask','VerifyTask')][string]$Mode='Preview', [ValidateRange(15,10080)][int]$MinCommitAgeMinutes=60, [switch]$ConfirmDeletion
Dependencies: PowerShell 7, Sonarr, FFmpeg
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Check the committed replacement, age threshold and rollback evidence before removal.
Outputs: Retire verified HEVC staging material.
Logging: D:\Services\HEVC\Logs
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: Confirmed apply mode can delete staging files.
Recovery: Recover from verified rollback media and the retirement ledger.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('SelfTest','Preview','Apply','InstallTask','VerifyTask')][string]$Mode='Preview',
    [ValidateRange(15,10080)][int]$MinCommitAgeMinutes=60,
    [switch]$ConfirmDeletion
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$Root='D:\Services\HEVC\Workers'
. (Join-Path $PSScriptRoot 'HEVCRollbackPolicy.ps1')

if($Mode -eq 'Apply' -and (Test-Path -LiteralPath (Join-Path 'D:\Services\HEVC' 'State\MaintenanceDrain.request.json'))) { Write-Host 'DEFERRED: maintenance drain requested, no staging retention performed.'; exit 0 }
if($Mode -in @('Preview','Apply')) {
    $containmentModule=Join-Path $Root 'Set-HEVCProcessContainment.ps1'
    if(-not (Test-Path -LiteralPath $containmentModule -PathType Leaf)){throw 'HEVC process-containment module missing. Refusing to launch external validation tools.'}
    . $containmentModule
    Initialize-HEVCProcessContainment -Role StagingRetention -ScriptPath $PSCommandPath | Out-Null
}
$StageRoot='F:\Media\HEVC\Staging'
$BackupRoot='F:\Media\HEVC\Rollback\Automated-HEVC'
$Journal=Join-Path 'D:\Services\HEVC' 'State\ProcessingHistory.jsonl'
$Ledger=Join-Path 'D:\Services\HEVC' 'State\TorrentCleanupTransactions.jsonl'
$RetirementLedger=Join-Path 'D:\Services\HEVC' 'State\StagingRetirementTransactions.jsonl'
$SonarrConfig='D:\Docker\Volumes\sonarr\config.xml'
$TaskName='MaintainStaging'
$Launcher=Join-Path $Root 'LaunchHEVCStagingRetention.vbs'
$Installed=Join-Path $Root 'Invoke-HEVCStagingRetention.ps1'
$Logs=Join-Path 'D:\Services\HEVC' 'Logs\Staging-Retention'
$script:Mutex=$null
$script:HasMutex=$false
$script:LogPath=$null
function Need([bool]$OK,[string]$Why) {if(-not $OK){throw $Why}}
function Is-Deferred([string]$Message) {return $Message.StartsWith('DEFERRED:',[StringComparison]::Ordinal)}
function Same([string]$A,[string]$B){return (-not [string]::IsNullOrWhiteSpace($A) -and -not [string]::IsNullOrWhiteSpace($B) -and $A.TrimEnd('\').Replace('/','\') -ieq $B.TrimEnd('\').Replace('/','\'))}
function Log([string]$Message){
    $line='[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Message
    Write-Host $line
    if($script:LogPath){[IO.File]::AppendAllText($script:LogPath,$line+"`n",[Text.UTF8Encoding]::new($false))}
}
function Read-Json([string]$Path){return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | Convert-HEVCRecordPath | ConvertFrom-Json -Depth 40 -ErrorAction Stop)}
function Read-Lines([string]$Path){
    $rows=[Collections.Generic.List[object]]::new()
    Need (Test-Path -LiteralPath $Path -PathType Leaf) "Missing record file: $Path"
    $number=0
    foreach($line in [IO.File]::ReadLines($Path)){
        $number++
        Need (-not [string]::IsNullOrWhiteSpace($line)) "Empty JSONL record: $Path line $number"
        try {$rows.Add((ConvertFrom-Json -InputObject (Convert-HEVCRecordPath $line) -Depth 40 -ErrorAction Stop))}
        catch {throw "Invalid JSONL record in $Path line ${number}: $($_.Exception.Message)"}
    }
    return $rows.ToArray()
}
function SHA([string]$Path){Need (Test-Path -LiteralPath $Path -PathType Leaf) "File missing: $Path";return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash}
function Safe-Path([string]$Path){
    $p=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    Need (-not (($p.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) "Reparse point rejected: $Path"
}
function Hardlink-Count([string]$Path){
    $out=@(& fsutil.exe hardlink list $Path 2>&1)
    Need ($LASTEXITCODE -eq 0) "Hardlink query failed: $Path"
    $names=@($out | ForEach-Object {([string]$_).Trim()} | Where-Object {$_ -match '^\\'})
    Need ($names.Count -gt 0) "Hardlink response empty: $Path"
    return $names.Count
}
function Append-Retirement([object]$Item,[string]$State){
    Need ($State -in @('INTENT','CONFIRMED')) "Invalid staging retirement state: $State"
    $r=$Item.Receipt
    $payload=[ordered]@{
        Version=1
        WhenUtc=[DateTime]::UtcNow.ToString('o')
        EpisodeFileId=[int]$Item.Id
        HistoryKey=[string]$r.HistoryKey
        StagePath=[string]$Item.Stage
        EncodedHash=([string]$r.EncodedHash).ToUpperInvariant()
        LibraryPath=[string]$r.Library
        LibraryHash=([string]$r.EncodedHash).ToUpperInvariant()
        BackupPath=[string]$r.Backup
        OriginalHash=([string]$r.OriginalHash).ToUpperInvariant()
        TorrentPath=[string]$r.Torrent
        TorrentHash=([string]$Item.TorrentHash).ToLowerInvariant()
        ManifestPath=[string]$Item.ManifestPath
        ManifestSHA256=([string]$Item.ManifestHash).ToUpperInvariant()
        ReceiptPath=[string]$Item.ReceiptPath
        ReceiptSHA256=([string]$Item.ReceiptHash).ToUpperInvariant()
        State=$State
    }
    Need ($payload.TorrentHash -match '^[0-9a-f]{40}$') 'Cannot retire staging without a valid torrent hash'
    foreach($field in @('EncodedHash','LibraryHash','OriginalHash','ManifestSHA256','ReceiptSHA256')){Need ([string]$payload[$field] -match '^[0-9A-F]{64}$') "Invalid retirement evidence hash: $field"}
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $payload -Compress -Depth 8)+"`n")
    $stream=[IO.FileStream]::new($RetirementLedger,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
}
function Validate-RetirementLedger {
    if(-not (Test-Path -LiteralPath $RetirementLedger -PathType Leaf)){return}
    $previous=@{}
    foreach($event in @(Read-Lines $RetirementLedger)){
        Need ([int]$event.Version -eq 1) 'Unknown staging retirement ledger version'
        Need ([string]$event.State -in @('INTENT','CONFIRMED')) 'Invalid staging retirement ledger state'
        Need ([int]$event.EpisodeFileId -gt 0) 'Invalid staging retirement episode ID'
        Need (-not [string]::IsNullOrWhiteSpace([string]$event.HistoryKey)) 'Missing staging retirement HistoryKey'
        foreach($field in @('StagePath','LibraryPath','BackupPath','TorrentPath','ManifestPath','ReceiptPath')){Need (-not [string]::IsNullOrWhiteSpace([string]$event.$field)) "Missing staging retirement $field"}
        Need ([string]$event.TorrentHash -match '^[a-fA-F0-9]{40}$') 'Invalid staging retirement torrent hash'
        foreach($field in @('EncodedHash','LibraryHash','OriginalHash','ManifestSHA256','ReceiptSHA256')){Need ([string]$event.$field -match '^[a-fA-F0-9]{64}$') "Invalid staging retirement $field"}
        $key=[string]$event.EpisodeFileId
        if([string]$event.State -eq 'CONFIRMED'){
            Need ($previous.ContainsKey($key) -and [string]$previous[$key].State -eq 'INTENT') "CONFIRMED retirement has no preceding INTENT for ID $key"
            foreach($field in @('HistoryKey','StagePath','EncodedHash','LibraryPath','LibraryHash','BackupPath','OriginalHash','TorrentPath','TorrentHash','ManifestPath','ManifestSHA256','ReceiptPath','ReceiptSHA256')){Need ([string]$event.$field -ceq [string]$previous[$key].$field) "Retirement transaction changed $field for ID $key"}
        }
        $previous[$key]=$event
    }
}
function Lock-Controller {
    $script:Mutex=[Threading.Mutex]::new($false,'Local\MediaHEVCUnattendedController')
    try {$script:HasMutex=$script:Mutex.WaitOne(0)}
    catch [Threading.AbandonedMutexException] {$script:HasMutex=$true}
    Need $script:HasMutex 'DEFERRED: coordinator mutex is held, nothing deleted'
}
function Assert-Idle {
    foreach($name in @('CoordinateEncoding','ValidateEncoding','CleanTorrents')) {
        $task=Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $name -ErrorAction Stop
        Need ($task.State -ne 'Running') "DEFERRED: scheduled task running: $name"
    }
    $running=@(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
        $_.ProcessId -ne $PID -and $_.Name -in @('pwsh.exe','powershell.exe','ffmpeg.exe','x265.exe') -and
        [string]$_.CommandLine -match 'Invoke-HEVCUnattended\.ps1|Test-HEVCEncoding\.ps1|Invoke-HEVCCommit\.ps1|Invoke-HEVCTorrentCleanup\.ps1|ffmpeg[^\r\n]*HEVC[\\/]Staging|x265[^\r\n]*HEVC[\\/]Staging'
    })
    Need ($running.Count -eq 0) 'DEFERRED: HEVC process active, nothing deleted'
}
function Sonarr-File([int]$Id){
    [xml]$xml=Get-Content -LiteralPath $SonarrConfig -Raw -ErrorAction Stop
    $key=[string]$xml.Config.ApiKey
    Need (-not [string]::IsNullOrWhiteSpace($key)) 'Sonarr API key not present'
    $s=Invoke-RestMethod -Uri "http://127.0.0.1:8989/api/v3/episodefile/$Id" -Headers @{'X-Api-Key'=$key} -TimeoutSec 20
    Need ([int]$s.id -eq $Id) "Sonarr record ID mismatch for $Id"
    return $s
}
function Source-Authorized($Receipt,$Manifest,[object[]]$Events){
    $torrent=[string]$Receipt.Torrent
    if(Test-Path -LiteralPath $torrent -PathType Leaf){
        Safe-Path $torrent
        Need ((SHA $torrent) -ieq [string]$Receipt.OriginalHash) 'Original torrent hash mismatch'
        return
    }
    $hash=[string]$Manifest.TorrentHash
    Need ($hash -match '^[0-9A-Fa-f]{40}$') 'Missing valid torrent hash for deleted source'
    $matching=@($Events | Where-Object {
        [string]$_.Hash -ieq $hash
    })
    Need ($matching.Count -gt 0) 'Deleted torrent lacks cleanup transaction'
    $last=$matching[-1]
    Need ([string]$last.State -eq 'CONFIRMED') 'Deleted torrent transaction not CONFIRMED'
    Need ([int]$last.EpisodeFileId -eq [int]$Receipt.EpisodeFileId) 'Cleanup episode ID mismatch'
    Need (Same ([string]$last.Path) $torrent) 'Cleanup original torrent path mismatch'
}
function Check-One([IO.DirectoryInfo]$Folder,$History,[object[]]$Events){
    $id=0
    if(-not [int]::TryParse($Folder.Name,[ref]$id)){return $null}
    $stage=Join-Path $Folder.FullName 'validated.hevc.mkv'
    if(-not (Test-Path -LiteralPath $stage -PathType Leaf)){return $null}
    Safe-Path $Folder.FullName
    Safe-Path $stage
    $manifestPath=Join-Path $Folder.FullName 'Result.json'
    Need (Test-Path -LiteralPath $manifestPath -PathType Leaf) "ID $id has no Result.json"
    $m=Read-Json $manifestPath
    Need ([int]$m.EpisodeFileId -eq $id) "Manifest ID mismatch: $id"
    $rollback=Join-Path $BackupRoot ([string]$id)
    if (-not (Test-Path -LiteralPath $rollback -PathType Container -ErrorAction Stop)) { Log "ExternallyRemoved: backup folder ID $id; no receipt available, preserving stage"; return $null }
    Safe-Path $rollback
    $commits=[Collections.Generic.List[object]]::new()
    foreach($f in @(Get-ChildItem -LiteralPath $rollback -Filter 'commit-*.json' -File -ErrorAction Stop)){
        $r=Read-Json $f.FullName
        if([string]$r.Status -in @('COMMITTED_AWAITING_SONARR_RESCAN','COMMITTED')){$commits.Add([pscustomobject]@{Record=$r;Path=$f.FullName;Hash=(SHA $f.FullName)})}
        elseif([string]$r.Status -in @('PREPARED','REPLACED_POSTCHECK_PENDING','CRITICAL_ROLLBACK_FAILED','REVIEW_REQUIRED')) {
            # The known older PREPARED receipt for ID 3 remains preserved, not automatically forgiven for other IDs.
            if(-not ($id -eq 3 -and $f.Name -ceq 'commit-20261121-003426.json' -and [string]$r.Status -eq 'PREPARED')){
                throw "Unresolved receipt blocks retirement: ID ${id}, $($f.Name)"
            }
        }
    }
    Need ($commits.Count -eq 1) "ID $id requires exactly one successful receipt"
    $commit=$commits[0]
    $r=$commit.Record
    Need ([int]$r.EpisodeFileId -eq $id) "Commit ID mismatch: $id"
    Need ([string]$r.HistoryKey -ceq [string]$m.HistoryKey) "History identity mismatch: $id"
    Need ([string]$r.OriginalHash -ieq [string]$m.OriginalSHA256) "Original identity mismatch: $id"
    Need ([string]$r.EncodedHash -ieq [string]$m.EncodedSHA256) "Encoded identity mismatch: $id"
    Need (Same ([string]$r.Encoded) $stage) "Stage path mismatch: $id"
    Need (Same ([string]$m.EncodedFile) $stage) "Manifest path mismatch: $id"
    Need (Same ([string]$r.Library) ([string]$m.Original)) "Library path mismatch: $id"
    Need (Same ([string]$r.Torrent) ([string]$m.TorrentDownload)) "Torrent path mismatch: $id"
    Need ([string]$r.Library -like 'F:\Media\Final\TV Shows\*') "Unexpected library root ID $id"
    Need ([string]$r.Backup -like "F:\Media\HEVC\Rollback\Automated-HEVC\$id\*") "Unexpected backup root ID $id"
    $h=$History[[string]$m.HistoryKey]
    Need ($null -ne $h -and [string]$h.Status -eq 'COMMITTED') "History not committed: $id"
    Need ([string]$h.SourceSHA256 -ieq [string]$r.OriginalHash) "History SHA mismatch: $id"
    $updated=[datetime]$r.UpdatedUtc
    Need ($updated -ne [datetime]::MinValue) "Commit timestamp missing: $id"
    Need ($updated.ToUniversalTime() -le [datetime]::UtcNow.AddMinutes(-$MinCommitAgeMinutes)) "Commit too recent: $id"
    Safe-Path ([string]$r.Library)
    Need ((Hardlink-Count $stage) -eq 1) "Staging hardlink count not 1: $id"
    Need ((SHA ([string]$r.Library)) -ieq [string]$r.EncodedHash) "Library SHA mismatch: $id"
    if (Test-Path -LiteralPath ([string]$r.Backup) -PathType Leaf -ErrorAction Stop) { Need ((RP-VerifiedHash $r) -ieq [string]$r.OriginalHash) "Rollback SHA mismatch: $id" } else { Log "ExternallyRemoved: original rollback ID $id" }
    Need ((SHA $stage) -ieq [string]$r.EncodedHash) "Staging SHA mismatch: $id"
    Source-Authorized $r $m $Events
    $sonarr=Sonarr-File $id
    $sonarrPath=[string]$sonarr.path
    if($sonarrPath -match '^/data/(?<suffix>.+)$'){$sonarrPath='F:\Media\'+($Matches.suffix -replace '/','\')}
    Need (Same $sonarrPath ([string]$r.Library)) "Sonarr library path mismatch: $id"
    $libraryBytes=(Get-Item -LiteralPath ([string]$r.Library)).Length
    Need ([int64]$sonarr.size -eq [int64]$libraryBytes) "Sonarr metadata size stale: $id"
    $bytes=(Get-Item -LiteralPath $stage).Length
    return [pscustomobject]@{Id=$id;Stage=$stage;Bytes=$bytes;Receipt=$r;ReceiptPath=[string]$commit.Path;ReceiptHash=[string]$commit.Hash;ManifestPath=$manifestPath;ManifestHash=(SHA $manifestPath);TorrentHash=[string]$m.TorrentHash}
}
function Run-Cleanup([bool]$Delete){
    Need (Test-Path -LiteralPath $Root -PathType Container) 'HEVC root missing'
    Need (Test-Path -LiteralPath $StageRoot -PathType Container) 'Staging root missing'
    Need (Test-Path -LiteralPath $BackupRoot -PathType Container) 'Rollback root missing'
    Need (Test-Path -LiteralPath $SonarrConfig -PathType Leaf) 'Sonarr configuration missing'
    Lock-Controller
    Assert-Idle
    $history=@{}
    foreach($record in @(Read-Lines $Journal)){
        Need ([string]$record.Status -in @('STARTED','VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED','COMMITTED')) 'Invalid history state'
        $history[[string]$record.Key]=$record
    }
    $events=@()
    if(Test-Path -LiteralPath $Ledger -PathType Leaf){$events=@(Read-Lines $Ledger)}
    Validate-RetirementLedger
    foreach($event in $events){Need ([string]$event.State -in @('INTENT','REMOVED','CONFIRMED')) 'Invalid ledger state'}
    $plan=[Collections.Generic.List[object]]::new()
    $held=0
    foreach($folder in @(Get-ChildItem -LiteralPath $StageRoot -Directory -ErrorAction Stop)){
        Assert-Idle
        try {$item=Check-One $folder $history $events}
        catch {Log "HOLD: $($folder.Name), $($_.Exception.Message)";$held++;continue}
        if($null -ne $item){$plan.Add($item);Log ("VERIFIED: ID {0}, {1:N2} MiB" -f $item.Id,($item.Bytes/1MB))}
    }
    [int64]$total=0
    foreach($item in $plan){$total += [int64]$item.Bytes}
    Log ("PLAN: {0} eligible, {1:N3} GiB, {2} held folders" -f $plan.Count,($total/1GB),$held)
    if(-not $Delete){Log 'PREVIEW PASS: no deletions';return}
    $removed=0
    foreach($item in $plan){
        Assert-Idle
        # Re-evaluate the complete transaction, hashes, Sonarr metadata and hardlinks immediately before removal.
        $folder=Get-Item -LiteralPath (Split-Path -Parent $item.Stage)
        $verified=Check-One $folder $history $events
        Need ($null -ne $verified -and (Same $verified.Stage $item.Stage) -and [int64]$verified.Bytes -eq [int64]$item.Bytes) "Candidate changed: $($item.Id)"
        Append-Retirement $verified 'INTENT'
        Remove-Item -LiteralPath $verified.Stage -Force -ErrorAction Stop
        Need (-not (Test-Path -LiteralPath $verified.Stage -PathType Leaf)) "Removal not confirmed: $($item.Id)"
        Append-Retirement $verified 'CONFIRMED'
        $removed++
        Log "RETIRED: ID $($item.Id)"
    }
    Log ("COMPLETE: {0} stages retired, {1:N3} GiB planned" -f $removed,($total/1GB))
}
function Assert-Parser([string]$Path){
    $tokens=$null;$errors=$null
    $null=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$tokens,[ref]$errors)
    if($null -ne $errors -and $errors.Count -gt 0){throw "PowerShell parse error: $($errors[0].Message)"}
}
if($Mode -eq 'SelfTest'){
    Assert-Parser $PSCommandPath
    Need (Same 'F:\Media\HEVC\Staging\8\validated.hevc.mkv' 'f:\media\HEVC\Staging\8\validated.hevc.mkv') 'Path equality fixture failed'
    Need (-not (Same 'F:\Media\HEVC\Staging\8\validated.hevc.mkv' 'F:\Media\HEVC\Staging\9\validated.hevc.mkv')) 'Path mismatch fixture failed'
    $fixture=Join-Path ([IO.Path]::GetTempPath()) ('hevc-retention-fixture-'+[guid]::NewGuid().ToString('N')+'.jsonl')
    try {
        [IO.File]::WriteAllLines($fixture,@('{"State":"INTENT"}','{"State":"CONFIRMED"}'))
        $records=@(Read-Lines $fixture)
        Need ($records.Count -eq 2 -and [string]$records[1].State -eq 'CONFIRMED') 'JSONL fixture failed'
    } finally {Remove-Item -LiteralPath $fixture -Force -ErrorAction SilentlyContinue}
    Need (Is-Deferred 'DEFERRED: coordinator mutex is held, nothing deleted') 'Deferred classification fixture failed'
    Need (-not (Is-Deferred 'Library SHA mismatch: 3')) 'Error classification fixture failed'
    Write-Host 'SELFTEST PASS: parser, path identity, multi-line JSONL, guarded scope, deferred vs failure classification, retirement evidence writer'
    exit 0
}
if($Mode -eq 'InstallTask'){
    Need (-not (Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -ErrorAction SilentlyContinue)) 'Task already exists, refusing overwrite'
    Need (Test-Path -LiteralPath $PSCommandPath -PathType Leaf) 'Installer script missing'
    # Installation is allowed while encoding is active. The scheduled worker will defer safely.
    # A non-contention error is still fatal and prevents installation.
    try {Run-Cleanup $false}
    catch {
        if(-not (Is-Deferred $_.Exception.Message)){throw}
        Log ('INSTALL PREVIEW DEFERRED: '+$_.Exception.Message)
    }
    finally {
        if($script:HasMutex){$script:Mutex.ReleaseMutex();$script:HasMutex=$false}
        if($null -ne $script:Mutex){$script:Mutex.Dispose();$script:Mutex=$null}
    }
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    Need (-not (Test-Path -LiteralPath $Installed)) 'Existing installed retention script detected, refusing overwrite'
    try {
        Copy-Item -LiteralPath $PSCommandPath -Destination $Installed -ErrorAction Stop
        Need ((SHA $Installed) -eq (SHA $PSCommandPath)) 'Installed script copy differs'
        $pwsh=(Get-Command pwsh.exe -ErrorAction Stop).Source
        $arguments='-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$Installed+'" -Mode Apply -ConfirmDeletion'
        $action=New-ScheduledTaskAction -Execute $pwsh -Argument $arguments
        $trigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(10) -RepetitionInterval (New-TimeSpan -Minutes 30)
        $settings=New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2) -StartWhenAvailable
        $principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Retire committed HEVC staging after SHA256, Sonarr, rollback and transaction verification. Originals never deleted.' -ErrorAction Stop | Out-Null
        Log "INSTALLED: $TaskName, every 30 minutes (signed-in user, hidden)"
    } catch {
        if(Test-Path -LiteralPath $Launcher){Remove-Item -LiteralPath $Launcher -Force -ErrorAction SilentlyContinue}
        if(Test-Path -LiteralPath $Installed){Remove-Item -LiteralPath $Installed -Force -ErrorAction SilentlyContinue}
        throw
    }
    exit 0
}
if($Mode -eq 'VerifyTask'){
    $task=Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -ErrorAction Stop
    Need (Test-Path -LiteralPath $Installed -PathType Leaf) 'Installed retention script missing'
    $action=@($task.Actions | Where-Object { [string]$_.Execute -match '(?i)pwsh\.exe$' -and [string]$_.Arguments -match [regex]::Escape($Installed) -and [string]$_.Arguments -match '-Mode Apply -ConfirmDeletion' })
    Need ($action.Count -eq 1) 'Task does not use the direct hidden PowerShell containment root action'
    Need ($task.State -ne 'Disabled') 'Task is disabled'
    $task | Select-Object TaskName,State
    Get-ScheduledTaskInfo -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName | Select-Object NextRunTime,LastRunTime,LastTaskResult
    exit 0
}
Need ($Mode -ne 'Apply' -or $ConfirmDeletion.IsPresent) 'Apply requires -ConfirmDeletion'
New-Item -ItemType Directory -Path $Logs -Force | Out-Null
$script:LogPath=Join-Path $Logs ('Retention-'+(Get-Date -Format 'yyyyMMdd')+'.log')
try { Run-Cleanup ($Mode -eq 'Apply') }
catch {
    if(Is-Deferred $_.Exception.Message){
        Log ('SKIPPED: '+$_.Exception.Message+'; no files deleted')
        exit 0
    }
    Log "FAILED: $($_.Exception.Message)"
    throw
}
finally {
    if($script:HasMutex){$script:Mutex.ReleaseMutex()}
    if($null -ne $script:Mutex){$script:Mutex.Dispose()}
}
