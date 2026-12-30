<#
.SYNOPSIS
Coordinate unattended HEVC encoding.
.DESCRIPTION
Drain between transactions and validate staging evidence before replacement.
.EXAMPLE
Get-Help .\Invoke-HEVCUnattended.ps1 -Full
.NOTES
Name: Invoke-HEVCUnattended.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\HEVC\CoordinateEncoding
Parameters: [ValidateSet('Preview','SelfTest','CommitReady','RunOnce','Audit','InstallTask','DisableTask','ReconcileOnly','LifecycleAudit','Expire')]
    [string]$Mode='Preview', [ValidateRange(0,2147483647)][int]$MaxCycles=0, [switch]$AuthorizeLibraryReplacement
Dependencies: PowerShell 7, Sonarr, Radarr, Jellyfin, Seerr, qBittorrent, FFmpeg and Python
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Drain between transactions and validate staging evidence before replacement.
Outputs: Coordinate unattended HEVC encoding.
Logging: D:\Services\HEVC\Logs
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing. 75 signals a deferred operation.
SideEffects: Authorized runs can replace library media.
Recovery: Reconcile pending transactions against rollback records.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Preview','SelfTest','CommitReady','RunOnce','Audit','InstallTask','DisableTask','ReconcileOnly','LifecycleAudit','Expire')]
    [string]$Mode='Preview',
    [ValidatePattern('\A((?:local-)?[1-9][0-9]*|[a-f0-9]{40}/[0-9]+)\z')][string]$ExpiryKey,
    [ValidateRange(0,2147483647)][int]$MaxCycles=0,
    [switch]$AuthorizeLibraryReplacement
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$Root='D:\Services\HEVC\Workers'
. (Join-Path $PSScriptRoot 'HEVCRollbackPolicy.ps1')
. (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')

$ContainmentModule=Join-Path $Root 'Set-HEVCProcessContainment.ps1'
if($Mode -in @('Preview','CommitReady','RunOnce','Audit','ReconcileOnly','Expire')) {
    if(-not (Test-Path -LiteralPath $ContainmentModule -PathType Leaf)){throw 'HEVC process-containment module missing. Refusing to launch child processes.'}
    . $ContainmentModule
    Initialize-HEVCProcessContainment -Role Coordinator -ScriptPath $PSCommandPath | Out-Null
}
$Worker=Join-Path $Root 'Test-HEVCEncoding.ps1'
$Commit=Join-Path $Root 'Invoke-HEVCCommit.ps1'
$Journal=Join-Path 'D:\Services\HEVC' 'State\ProcessingHistory.jsonl'
$StageRoot='F:\Media\HEVC\Staging'
$RollbackRoot='F:\Media\HEVC\Rollback\Automated-HEVC'
$OldTask='ValidateEncoding'
$NewTask='CoordinateEncoding'
$Installed=Join-Path $Root 'Invoke-HEVCUnattended.ps1'
$Launcher=Join-Path $Root 'LaunchHEVCUnattended.vbs'
$Logs=Join-Path 'D:\Services\HEVC' 'Logs\Unattended'
$ExpectedWorker='EF3CD819C380AB925CFA713B04AF057246E070942F5EE34CC41E6C5DB6725B23'
$ExpectedCommit='CD17655077FCD4BF10FD86F140F4BE0CCBF76D8B5AF29094F0D937BEFE707425'
$SonarrBase='http://127.0.0.1:8989/api/v3'
$SonarrConfig='D:\Docker\Volumes\sonarr\config.xml'
$script:LogFile=$null
$script:Lock=$null
$script:Held=$false
function Assert([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function SHA([string]$Path) {
    Assert (Test-Path -LiteralPath $Path -PathType Leaf) "Missing file: $Path"
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
}
function Log([string]$Message) {
    $line='[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Message
    Write-Host $line
    if ($null -ne $script:LogFile) {
        for($retry=0;;$retry++){
            try {
                [IO.File]::AppendAllText($script:LogFile,$line+"`n",[Text.UTF8Encoding]::new($false))
                break
            } catch [IO.IOException] {
                if (($_.Exception.HResult -band 65535) -notin 32,33 -or $retry -ge 4) {throw}
                Start-Sleep -Milliseconds (100 * ($retry+1))
            }
        }
    }
}
function Start-Log {
    New-Item -Path $Logs -ItemType Directory -Force | Out-Null
    $script:LogFile=Join-Path $Logs ('Run-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$PID+'.log')
    Log "Start mode=$Mode pid=$PID script=$PSCommandPath"
}
function Read-History {
    $latest=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if (-not (Test-Path -LiteralPath $Journal -PathType Leaf)) {return ,$latest}
    $n=0
    foreach($line in [IO.File]::ReadLines($Journal)) {
        $n++
        Assert (-not [string]::IsNullOrWhiteSpace($line)) "Blank journal record at line $n"
        try {$r=ConvertFrom-Json -InputObject (Convert-HEVCRecordPath $line) -ErrorAction Stop}
        catch {throw "Corrupt journal at line ${n}: $($_.Exception.Message)"}
        Assert (-not [string]::IsNullOrWhiteSpace([string]$r.Key)) "Missing history key at line $n"
        Assert ([string]$r.Status -in @('STARTED','VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED','COMMITTED')) "Unknown history state at line $n"
        $latest[[string]$r.Key]=$r
    }
    return ,$latest
}
function Assert-WorkerBuild([string]$WorkerPath,[string]$CommitPath) {
    Assert ((SHA $WorkerPath) -eq $ExpectedWorker) 'Worker SHA256 differs from approved build, refuse to run'
    Assert ((SHA $CommitPath) -eq $ExpectedCommit) 'Commit engine SHA256 differs from approved build, refuse to run'
}
function Assert-Preflight {
    Assert ((Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $OldTask -ErrorAction Stop).State -eq 'Disabled') 'Original staging worker task must remain disabled'
    Assert-WorkerBuild $Worker $Commit
    Assert (Test-Path -LiteralPath $Journal -PathType Leaf) 'History journal missing'
    Assert (Test-Path -LiteralPath $SonarrConfig -PathType Leaf) 'Sonarr config missing'
    foreach($name in @('pwsh','ffmpeg','ffprobe')) {Assert ($null -ne (Get-Command $name -ErrorAction SilentlyContinue)) "Executable missing: $name"}
    $null=Read-History
}
function Lock-Controller {
    $script:Lock=[Threading.Mutex]::new($false,'Local\MediaHEVCUnattendedController')
    try {$script:Held=$script:Lock.WaitOne(0)}
    catch [Threading.AbandonedMutexException] {$script:Held=$true; Log 'Recovered abandoned controller mutex'}
    Assert $script:Held 'Another unattended coordinator is already running'
    $running=@(Get-CimInstance Win32_Process | Where-Object {
        $_.ProcessId -ne $PID -and  $_.Name -match '^(pwsh|powershell)\.exe$' -and
        $_.CommandLine -match 'Run-Media-HEVC-Overnight|Invoke-HEVCCoordinator\.ps1|Invoke-HEVCUnattended\.ps1|Test-HEVCEncoding\.ps1|Invoke-HEVCCommit\.ps1'
    })
    Assert ($running.Count -eq 0) 'Another unattended coordinator is already running'
    $encoders=@(Get-CimInstance Win32_Process | Where-Object {
        $_.Name -match '^(ffmpeg|ffprobe|x265)\.exe$' -and $_.CommandLine -match '(?i)HEVC[\\/]Staging|HEVC[\\/]Rollback|HEVC-Manual-Test'
    })
    Assert ($encoders.Count -eq 0) 'Another unattended coordinator is already running'
}
function Invoke-Child([string]$File,[string[]]$Arguments) {
    Log ('Executing: {0} {1}' -f (Split-Path -Leaf $File),($Arguments -join ' '))
    $output = [System.Collections.Generic.List[string]]::new()
    $timer = [Diagnostics.Stopwatch]::StartNew()

    $childExit=Invoke-HEVCBackgroundChild $File $Arguments {
        param($text)
        Log $text
        [void]$output.Add($text)
    }
    $timer.Stop()

    Log "CHILD COMPLETE: exit=$childExit duration=$($timer.Elapsed)"

    Assert ($childExit -eq 0) "Child failed with exit $childExit : $File"
    if ($File -eq $Worker -and $output -ccontains 'DEFERRED: AWAC HEVC admission closed') {
        throw 'HEVC_ADMISSION_DEFERRED'
    }
    return $output.ToArray()
}
# HEVC_SONARR_READ_RETRY_B1: GET only. Never retry a modifying operation.
function Invoke-HEVCSonarrRead {
    param([string]$Uri, [System.Collections.IDictionary]$Headers,
          [int]$Attempts=7, [int]$DelaySeconds=30, [int]$TimeoutSeconds=15)
    for ($attempt=1; $attempt -le $Attempts; $attempt++) {
        try {
            Invoke-RestMethod -Uri $Uri -Headers $Headers -Method Get -TimeoutSec $TimeoutSeconds -ErrorAction Stop
            return
        } catch {
            $e = $_.Exception
            $status = $null
            $transient = $false
            for ($cause=$e; $null -ne $cause; $cause=$cause.InnerException) {
                $responseProperty = $cause.PSObject.Properties['Response']
                if ($responseProperty -and $responseProperty.Value) {
                    $statusProperty = $responseProperty.Value.PSObject.Properties['StatusCode']
                    if ($statusProperty -and $null -ne $statusProperty.Value) { $status=[int]$statusProperty.Value }
                }
                if ($cause -is [System.Net.Sockets.SocketException] -and $cause.SocketErrorCode -in @('ConnectionRefused','ConnectionReset','ConnectionAborted','TimedOut','NetworkUnreachable','HostUnreachable','NetworkDown')) { $transient=$true }
                if ($cause -is [System.TimeoutException] -or $cause -is [System.Threading.Tasks.TaskCanceledException]) { $transient=$true }
                if ($cause -is [System.Net.Http.HttpRequestException]) {
                    $kind=$cause.PSObject.Properties['HttpRequestError']
                    if ($kind -and [string]$kind.Value -in @('ConnectionError','ResponseEnded')) { $transient=$true }
                }
            }
            if ($null -ne $status) { $transient=$status -in @(502,503,504) }
            if (-not $transient -or $attempt -ge $Attempts) { throw }
            Write-Host "SONARR GET RETRY: attempt $attempt/$Attempts failed; retrying in $DelaySeconds seconds. HTTP=$status"
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

function Get-SonarrRecord([int]$Id) {
    [xml]$cfg=Get-Content -LiteralPath $SonarrConfig -Raw
    $key=[string]$cfg.Config.ApiKey
    Assert (-not [string]::IsNullOrWhiteSpace($key)) 'Sonarr API key missing'
    $headers=@{'X-Api-Key'=$key}
    $record=Invoke-HEVCSonarrRead -Uri "$SonarrBase/episodefile/$Id" -Headers $headers
    Assert ([int]$record.id -eq $Id) "Sonarr returned mismatching episode ID $Id"
    return $record
}
# B4-B8: recovery never replaces a library file directly.
function Read-BRecoveryJson([string]$Path) {
    Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | Convert-HEVCRecordPath | ConvertFrom-Json -Depth 60 -AsHashtable -ErrorAction Stop
}
function Write-BRecoveryJson([string]$Path,[object]$Data) {
    $temp="$Path.tmp-$([guid]::NewGuid().ToString('N'))"
    try {
        $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($Data | ConvertTo-Json -Depth 60))
        $stream=[IO.FileStream]::new($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
        try {$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)} finally {$stream.Dispose()}
        [IO.File]::Move($temp,$Path,$true)
    } finally {if ([IO.File]::Exists($temp)) {[IO.File]::Delete($temp)}}
}
function Backup-BRecoveryFile([string]$Path) {
    $hash=SHA $Path
    $backup="$Path.before-B4B8-$hash.bak"
    if (-not [IO.File]::Exists($backup)) {[IO.File]::Copy($Path,$backup,$false)}
    Assert ((SHA $backup) -eq $hash) "Recovery evidence backup mismatch: $Path"
}
function Test-BSonarrMetadata([object]$Record,[string]$Library) {
    if ((Local-Path ([string]$Record.path)) -ine $Library) {throw 'Sonarr library path mismatch'}
    $media=$Record.PSObject.Properties['mediaInfo']
    if (-not $media -or -not $media.Value) {return $false}
    $codec=$media.Value.PSObject.Properties['videoCodec']
    if (-not $codec) {return $false}
    return ([int64]$Record.size -eq (Get-Item -LiteralPath $Library).Length -and [string]$codec.Value -in @('x265','hevc','h265','h.265'))
}
function Get-BRecoveryDecision([object]$Record,[object]$Manifest,[bool]$HasReceipt) {
    if ($HasReceipt) {return 'BLOCK_RECEIPT'}
    if ($null -eq $Manifest) {return 'REVIEW'}
    if ([string]$Manifest['HistoryKey'] -cne [string]$Record.Key -or [int]$Manifest['EpisodeFileId'] -ne [int]$Record.EpisodeFileId -or [string]$Manifest['SourceSHA256'] -ine [string]$Record.SourceSHA256 -or [string]$Manifest['Original'] -ine [string]$Record.Source) {return 'BLOCK_IDENTITY'}
    switch ([string]$Manifest['Status']) {
        'VALIDATED_STAGED_ONLY' {return 'VERIFY_VALIDATED'}
        'FAILED_REVIEW_REQUIRED' {return 'REVIEW'}
        'RUNNING' {return 'REVIEW'}
        default {return 'BLOCK_IDENTITY'}
    }
}
function Add-BRecoveryEvent([object]$Record,[string]$Status,[string]$Detail) {
    Assert ($Status -in @('VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED')) 'Invalid recovery event'
    $last=Get-LatestRecord ([string]$Record.Key)
    Assert ([string]$last.Status -eq 'STARTED') 'Recovery journal changed'
    $entry=[ordered]@{TimeUtc=[DateTime]::UtcNow.ToString('o');Key=[string]$Record.Key;EpisodeFileId=[int]$Record.EpisodeFileId;Source=[string]$Record.Source;SourceSHA256=[string]$Record.SourceSHA256;TorrentHash=[string]$Record.TorrentHash;Status=$Status;Detail=$Detail}
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($entry | ConvertTo-Json -Compress)+"`n")
    $stream=[IO.FileStream]::new($Journal,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try {$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)} finally {$stream.Dispose()}
    Log "RECOVERY: ID $($Record.EpisodeFileId) $Status"
}
function Assert-BValidatedRecovery([object]$Record,[System.Collections.IDictionary]$Manifest,[string]$Folder) {
    Assert ([string]$Manifest['ValidationMethod'] -ceq 'frame-index-aligned-full-video') 'Missing full-frame validation method'
    Assert ([double]::IsFinite([double]$Manifest['VMAF']) -and [double]$Manifest['VMAF'] -ge 95 -and [double]$Manifest['SavingsPct'] -ge 10) 'Recovery quality gate failed'
    Assert ([int64]$Manifest['MatchedFrames'] -gt 0 -and [string]$Manifest['FrameRate'] -match '^[1-9][0-9]*/[1-9][0-9]*$') 'Missing frame evidence'
    Assert ([string]$Manifest['OriginalSHA256'] -ieq [string]$Record.SourceSHA256) 'Original fingerprint mismatch'
    $target=Join-Path $Folder 'validated.hevc.mkv'
    Assert ([string]$Manifest['EncodedFile'] -ieq $target) 'Unexpected encoded path'
    Assert ((SHA $target) -eq [string]$Manifest['EncodedSHA256']) 'Encoded fingerprint mismatch'
    Assert ((Get-Item -LiteralPath $target).Length -eq [int64]$Manifest['EncodedBytes']) 'Encoded byte count mismatch'
    Assert ((SHA ([string]$Manifest['TorrentDownload'])) -eq [string]$Record.SourceSHA256) 'Torrent fingerprint mismatch'
    Assert ([string]$Manifest['TorrentHash'] -ieq [string]$Record.TorrentHash) 'Torrent identity mismatch'
    $v=Read-HEVCVmaf (Join-Path $Folder 'vmaf.json')
    Assert ($v.MatchedFrames -eq [int64]$Manifest['MatchedFrames']) 'VMAF frame count mismatch'
    $score=$v.Score
    Assert ([double]::IsFinite($score) -and $score -ge 95 -and [math]::Abs($score-[double]$Manifest['VMAF']) -le 0.001) 'VMAF evidence mismatch'
    # Guarded commit retains independent stream, size, hardlink, Sonarr and hash preflight.
}
function Move-InterruptedAttempt([string]$Folder,[string]$Source,[string]$Fingerprint) {
    $root=Split-Path -Parent $StageRoot
    $archive=Join-Path $root 'RecoveryArchive'
    RP-Safe $archive $root
    RP-Safe $Folder $root
    RP-Safe $Source 'F:\Media\Final'
    Assert ($Fingerprint -cmatch '^[A-F0-9]{64}$' -and (SHA $Source) -ceq $Fingerprint) 'Interrupted source changed'
    foreach($file in Get-ChildItem -LiteralPath $Folder -Force -Recurse){
        Assert (!($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
            $file.Name -notin 'Commit.json','Original.mkv','Rejected.mkv','Incoming.mkv') 'Unexpected recovery content'
    }
    Assert-MaintenanceBoundary
    $dest=Join-Path $archive ('Interrupted-'+[guid]::NewGuid().ToString('N'))
    [IO.Directory]::Move($Folder,$dest)
    Log "RECOVERY: incomplete attempt moved from $Folder to $dest. Original verified for normal selection."
}

function Recover-InterruptedEncodes {
    # Called only with both the coordinator and worker mutexes held.
    $members=Join-Path $StageRoot 'Members'
    if(Test-Path -LiteralPath $members){
        RP-Safe $members $StageRoot
        foreach($group in Get-ChildItem -LiteralPath $members -Directory -Force){
            RP-Safe $group.FullName $members
            $entries=@(Get-ChildItem -LiteralPath $group.FullName -Force)
            if($group.Name -cnotmatch '^[a-f0-9]{40}$' -or $entries.Count -ne 1 -or
                !$entries[0].PSIsContainer -or $entries[0].Name -notmatch '^(0|[1-9][0-9]*)$'){continue}
            $key=$group.Name+'/'+$entries[0].Name
            $path=Join-Path $entries[0].FullName 'Member.json'
            RP-Safe $path $members
            $m=RP-Json $path
            if(!(Test-HEVCInterrupted $m)){continue}
            $rollback=Join-Path (Split-Path -Parent $RollbackRoot) "Members\$key"
            Assert ($m.Member.MemberKey -ceq $key -and !(Test-Path -LiteralPath $rollback)) 'Member transaction requires review'
            RP-Safe $m.Member.Download 'F:\Media\Torrenting'
            $links=@(Get-HEVCHardlinks $m.Member.Library)
            Assert ($links.Count -eq 2 -and $links -contains $m.Member.Download.Substring(2) -and
                $links -contains $m.Member.Library.Substring(2)) 'Interrupted member links changed'
            Move-InterruptedAttempt $group.FullName $m.Member.Library $m.SourceSHA256
        }
    }
    if(Test-Path -LiteralPath $StandaloneRoot){
        RP-Safe $StandaloneRoot (Split-Path -Parent $RollbackRoot)
        foreach($dir in Get-ChildItem -LiteralPath $StandaloneRoot -Directory){
            $path=Join-Path $dir.FullName 'Encoding.json'
            if($dir.Name -notmatch '^[1-9][0-9]*$' -or !(Test-Path -LiteralPath $path) -or
                (Test-Path -LiteralPath (Join-Path $dir.FullName 'Commit.json'))){continue}
            RP-Safe $path $StandaloneRoot
            $m=RP-Json $path
            if(!(Test-HEVCInterrupted $m)){continue}
            $row=Get-StandaloneEpisode ([int]$dir.Name)
            Assert ($row.Library -ieq $m.Source -and $row.SourceSHA256 -ceq $m.SourceSHA256) 'Standalone approval changed'
            Move-InterruptedAttempt $dir.FullName $m.Source $m.SourceSHA256
        }
    }
}

function Recover-BStarted {
    param([string]$LibraryRoot='F:\Media\Final\TV Shows',[string]$WorkerMutexName='Local\MediaHEVCValidationWorker')
    $guard=[Threading.Mutex]::new($false,$WorkerMutexName)
    $held=$false
    try {
        try {$held=$guard.WaitOne(0)} catch [Threading.AbandonedMutexException] {$held=$true}
        Assert $held 'Another unattended coordinator is already running'
        if($Mode -in 'RunOnce','ReconcileOnly'){Recover-InterruptedEncodes}
        foreach ($record in @((Read-History).Values | Where-Object Status -eq 'STARTED')) {
            Assert-MaintenanceBoundary
            $id=[int]$record.EpisodeFileId
            Assert ($id -gt 0) 'Invalid recovery ID'
            $folder=Join-Path $StageRoot ([string]$id)
            $path=Join-Path $folder 'Result.json'
            $m=$null
            if (Test-Path -LiteralPath $path -PathType Leaf) {$m=Read-BRecoveryJson $path}
            $decision=Get-BRecoveryDecision $record $m (@(Read-Receipts $id).Count -gt 0)
            Assert ($decision -notlike 'BLOCK_*') "Interrupted ID $id blocked: $decision"
            $source=[IO.Path]::GetFullPath([string]$record.Source)
            Assert ($source.StartsWith(([IO.Path]::GetFullPath($LibraryRoot).TrimEnd('\')+'\'),[StringComparison]::OrdinalIgnoreCase)) 'Recovery source outside library'
            Assert ([string]$record.Key -ceq ('{0}|{1}|{2}' -f $id,([string]$record.SourceSHA256).ToUpperInvariant(),$source.ToLowerInvariant())) 'Recovery key mismatch'
            Assert ((SHA $source) -eq [string]$record.SourceSHA256) 'Interrupted source changed; review required'
            if($null -eq $m -or (Test-HEVCInterrupted $m)){
                if(Test-Path -LiteralPath $folder){
                    Assert ($null -ne $m -or !(Get-ChildItem -LiteralPath $folder -Force)) 'Unidentified stage requires review'
                    Move-InterruptedAttempt $folder $source $record.SourceSHA256
                }
                Add-BRecoveryEvent $record 'FAILED_REVIEW_REQUIRED' 'INTERRUPTED_RETRY'
                continue
            }
            if ($decision -eq 'VERIFY_VALIDATED') {
                Assert-BValidatedRecovery $record $m $folder
                Add-BRecoveryEvent $record 'VALIDATED_STAGED_ONLY' 'Recovered durable terminal manifest; guarded commit preflight still required'
            } else {
                if ($null -ne $m) {
                    Backup-BRecoveryFile $path
                    $m['Status']='FAILED_REVIEW_REQUIRED'
                    $m['Error']='Interrupted before verifiable terminal validation; preserved for review'
                    $m['FinishedAt']=[DateTime]::UtcNow.ToString('o')
                    Write-BRecoveryJson $path $m
                }
                Add-BRecoveryEvent $record 'FAILED_REVIEW_REQUIRED' 'Interrupted validation; no output authorized, all files retained'
            }
        }
    } finally {if ($held) {$guard.ReleaseMutex()};$guard.Dispose()}
}
function Complete-BSonarrReceipt([object]$ReceiptEntry,[bool]$AllowRescan) {
    $r=$ReceiptEntry.Data
    $id=[int]$r.EpisodeFileId
    $library=[string]$r.Library
    $current=Get-SonarrRecord $id
    if (-not (Test-BSonarrMetadata $current $library)) {
        if (-not $AllowRescan) {Log "PENDING: Sonarr metadata ID $id";return $false}
        Request-SonarrRescan $id
        $current=Get-SonarrRecord $id
        if (-not (Test-BSonarrMetadata $current $library)) {Log "PENDING: Sonarr metadata ID $id";return $false}
    }
    if ([string]$r.Status -ne 'COMMITTED') {
        Backup-BRecoveryFile $ReceiptEntry.File
        $data=Read-BRecoveryJson $ReceiptEntry.File
        Assert ([string]$data['HistoryKey'] -ceq [string]$r.HistoryKey -and [string]$data['Status'] -eq 'COMMITTED_AWAITING_SONARR_RESCAN') 'Receipt changed during verification'
        $data['Status']='COMMITTED'
        $data['SonarrVerifiedUtc']=[DateTime]::UtcNow.ToString('o')
        Write-BRecoveryJson $ReceiptEntry.File $data
        Log "PASS: finalized Sonarr receipt ID $id"
    }
    return $true
}
function Reconcile-BLegacyOne {
    $folder=Join-Path $StageRoot '1'
    $path=Join-Path $folder 'Result.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {return}
    $m=Read-BRecoveryJson $path
    if ([string]$m['Status'] -ne 'RUNNING' -or $m.Contains('HistoryKey')) {return}
    Assert (-not (Test-Path -LiteralPath (Join-Path $folder 'validated.hevc.mkv'))) 'Legacy stage still present; review'
    Assert (@((Read-History).Values | Where-Object EpisodeFileId -eq 1).Count -eq 0) 'Unexpected ID 1 history'
    Assert (@(Read-Receipts 1).Count -eq 0) 'Unexpected automated ID 1 receipt'
    $manual=Join-Path $folder 'Full-CRF18-V1'
    $a=Read-BRecoveryJson (Join-Path $manual 'Commit-Approval.json')
    $b=Read-BRecoveryJson (Join-Path $manual 'Commit-Audit.json')
    Assert ($a['Approved'] -eq $true -and [double]$a['VMAF'] -ge 95 -and [int]$a['Frames'] -eq 34525 -and [string]$b['Phase'] -eq 'Committed' -and [int]$b['SonarrEpisodeFileId'] -eq 1) 'Manual approval not established'
    Assert ([string]$b['Library'] -ieq [string]$m['Original'] -and [string]$b['TorrentPath'] -ieq [string]$m['TorrentDownload']) 'Manual path mismatch'
    Assert ([string]$a['OriginalSHA256'] -eq 'EC9FB72502FD1790051FD82822529DC7D5833E7E721CCE2D58918623775A26BD' -and [string]$a['OutputSHA256'] -eq '7EBA08CF6FEF90AB19F2407823BE59C7B57D866FAF30D705436272F743DFE948') 'Manual approval identity changed'
    Assert ([string]$a['OriginalSHA256'] -eq [string]$b['OriginalSHA256'] -and [string]$a['OutputSHA256'] -eq [string]$b['HEVCSHA256']) 'Manual commit identity mismatch'
    Assert ((SHA ([string]$b['Library'])) -eq [string]$a['OutputSHA256']) 'Manual library changed'
    Assert ((SHA ([string]$b['Backup'])) -eq [string]$a['OriginalSHA256'] -and (SHA ([string]$b['TorrentPath'])) -eq [string]$a['OriginalSHA256']) 'Manual original protection failed'
    Assert (Test-BSonarrMetadata (Get-SonarrRecord 1) ([string]$b['Library'])) 'Manual Sonarr metadata stale'
    Backup-BRecoveryFile $path
    $m['Status']='FAILED_REVIEW_REQUIRED'
    $m['Error']='Legacy automated stage abandoned; separate manual commit independently verified; not an automated commit'
    $m['ReconciledUtc']=[DateTime]::UtcNow.ToString('o')
    Write-BRecoveryJson $path $m
    Log 'PASS: legacy ID 1 manifest reconciled; manual evidence and files preserved'
}
function Reconcile-BLegacyThree([object]$Manifest,[object]$Success) {
    $path=Join-Path (Join-Path $RollbackRoot '3') 'commit-20261121-003426.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {return}
    $data=Read-BRecoveryJson $path
    if ([string]$data['Status'] -eq 'SUPERSEDED') {return}
    Assert ((SHA $path) -eq '867B37F08643BA258D54A7DE77C39466749331325CB1A4B93C8931775502424A') 'Unexpected old ID 3 receipt identity'
    Assert ([string]$data['Status'] -eq 'PREPARED' -and -not (Test-Path -LiteralPath ([string]$data['Backup']))) 'Old ID 3 receipt not known obsolete state'
    foreach ($field in @('HistoryKey','Library','Torrent','Encoded','OriginalHash','EncodedHash')) {
        Assert ([string]$data[$field] -ceq [string]$Success.Data.$field) "Superseded ID 3 mismatch: $field"
    }
    Assert ([string]$Success.File -ieq (Join-Path (Join-Path $RollbackRoot '3') 'commit-20261121-005929.json')) 'Unexpected successor receipt'
    Backup-BRecoveryFile $path
    $data['Status']='SUPERSEDED'
    $data['SupersededBy']=[string]$Success.File
    $data['ReconciledUtc']=[DateTime]::UtcNow.ToString('o')
    Write-BRecoveryJson $path $data
    Log 'PASS: older ID 3 receipt marked SUPERSEDED; original receipt backup retained'
}

function Request-SonarrRescan([int]$Id) {
    try {
        if (-not (Get-Variable -Name BRescanAttempted -Scope Script -ErrorAction SilentlyContinue)) {
            $script:BRescanAttempted=[Collections.Generic.HashSet[int]]::new()
        }
        if (-not $script:BRescanAttempted.Add($Id)) {Log "PENDING: rescan already attempted this run ID $Id";return}
        $record=Get-SonarrRecord $Id
        Assert ([int]$record.seriesId -gt 0) "Missing Sonarr series ID for file $Id"
        [xml]$cfg=Get-Content -LiteralPath $SonarrConfig -Raw
        $headers=@{'X-Api-Key'=[string]$cfg.Config.ApiKey}
        $commands=@(foreach ($batch in @(Invoke-HEVCSonarrRead -Uri "$SonarrBase/command" -Headers $headers)) {foreach ($item in $batch) {$item}})
        # Avoid submitting a second rescan while a scan is already in flight.
        $active=@($commands | Where-Object { $_.status -in @('queued','started','running') -and $_.name -in @('RescanSeries','RefreshSeries') })
        if ($active.Count -eq 0) {
            $body=@{name='RescanSeries';seriesId=[int]$record.seriesId} | ConvertTo-Json -Compress
            $command=Invoke-RestMethod -Uri "$SonarrBase/command" -Method Post -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 30
            Log "Sonarr RescanSeries requested: series=$($record.seriesId), command=$($command.id), episodeFile=$Id"
        } else {Log "PENDING: existing Sonarr scan command; checking metadata ID $Id"}
        for($i=0;$i -lt 12;$i++) {
            Start-Sleep -Seconds 5
            $updated=Get-SonarrRecord $Id
            if (Test-BSonarrMetadata $updated (Local-Path ([string]$record.path))) {
                Log "PASS: Sonarr rescan updated HEVC metadata for file $Id"
                return
            }
        }
        Log "PENDING: Sonarr file $Id size still stale after 60 seconds, review Sonarr task activity"
    } catch {
        Log "PENDING: Sonarr RescanSeries request/check failed for ID ${Id}: $($_.Exception.Message)"
    }
}
function Local-Path([string]$Path) {
    if ($Path -match '^/data/(?<rest>.+)$') {return 'F:\Media\'+($Matches.rest -replace '/','\')}
    return ($Path -replace '/','\')
}
function Historical-Path([string]$Path) {
    if ($Path.StartsWith('/data/TV Shows/',[StringComparison]::OrdinalIgnoreCase)) {
        $Path='/data/Final/'+$Path.Substring(6)
    }
    return Local-Path $Path
}
function Read-Receipts([int]$Id) {
    $folder=Join-Path $RollbackRoot ([string]$Id)
    $result=@()
    if (Test-Path -LiteralPath $folder -PathType Container) {
        foreach($file in @(Get-ChildItem -LiteralPath $folder -Filter 'commit-*.json' -File -ErrorAction Stop)) {
            try {$receipt=Get-Content -LiteralPath $file.FullName -Raw | Convert-HEVCRecordPath | ConvertFrom-Json -ErrorAction Stop}
            catch {throw "Invalid commit receipt $($file.FullName)"}
            $result+= [pscustomobject]@{File=$file.FullName;Data=$receipt}
        }
    }
    return $result
}
function Get-LatestRecord([string]$HistoryKey) {
    $history=Read-History
    Assert ($history.ContainsKey($HistoryKey)) "No journal entry for $HistoryKey"
    return $history[$HistoryKey]
}
function Assert-VerifiedTorrentOrCleanup([object]$Receipt,[object]$Manifest,[int]$Id) {
    $download=[string]$Receipt.Torrent
    $originalHash=([string]$Receipt.OriginalHash).ToUpperInvariant()
    if (Test-Path -LiteralPath $download -PathType Leaf) {
        Assert ((SHA $download) -eq $originalHash) 'Original torrent hash mismatch'
        return
    }
    # Only a completed, matching cleanup transaction can authorize an absent original download.
    $ledger=Join-Path 'D:\Services\HEVC' 'State\TorrentCleanupTransactions.jsonl'
    Assert (Test-Path -LiteralPath $ledger -PathType Leaf) "Missing original torrent for ID $Id without cleanup ledger"
    $found=$null
    $lineNo=0
    foreach($line in [IO.File]::ReadLines($ledger)) {
        $lineNo++
        Assert (-not [string]::IsNullOrWhiteSpace($line)) "Blank cleanup ledger line $lineNo"
        try { $event=ConvertFrom-Json -InputObject (Convert-HEVCRecordPath $line) -ErrorAction Stop }
        catch {throw "Invalid cleanup ledger line ${lineNo}: $($_.Exception.Message)"}
        Assert ([string]$event.State -in @('INTENT','REMOVED','CONFIRMED')) "Invalid cleanup ledger state at line $lineNo"
        if(([string]$event.Hash) -notmatch '^[A-Fa-f0-9]{40}$') {throw "Invalid cleanup ledger hash at line $lineNo"}
        if(([string]$event.Hash) -ieq ([string]$Manifest.TorrentHash)) {
            $found=$event
        }
    }
    Assert ($null -ne $found) "Missing original torrent for ID $Id with no matching cleanup transaction"
    Assert ([int]$found.EpisodeFileId -eq $Id) "Cleanup transaction ID mismatch for ID $Id"
    Assert ([string]$found.Path -ieq $download) "Cleanup transaction path mismatch for ID $Id"
    Assert ([string]$found.State -eq 'CONFIRMED') "Cleanup transaction not CONFIRMED for ID $Id"
    Log "PASS: original torrent deliberately removed by CONFIRMED cleanup ID $Id"
}
# V50: historical receipt identities are immutable. A changed path is accepted only
# for a finalized commit with independently verified Sonarr identity.
function Get-V50HistoricalDisposition([object]$Manifest,[object]$Receipt) {
    $oldPath=[string]$Receipt.Library
    $id=[int]$Receipt.EpisodeFileId
    if ([string]$Receipt.Status -ne 'COMMITTED') {return $null}
    $record=Get-LatestRecord ([string]$Manifest.HistoryKey)
    if ([string]$record.Status -ne 'COMMITTED') {return $null}
    Assert ([int]$record.EpisodeFileId -eq $id -and [string]$record.Key -ceq [string]$Manifest.HistoryKey -and [string]$record.Source -ieq $oldPath -and [string]$record.SourceSHA256 -ieq [string]$Receipt.OriginalHash -and [string]$record.TorrentHash -ieq [string]$Manifest.TorrentHash) 'Historical journal identity mismatch'
    [xml]$cfg=Get-Content -LiteralPath $SonarrConfig -Raw
    $headers=@{'X-Api-Key'=[string]$cfg.Config.ApiKey}
    Assert (-not [string]::IsNullOrWhiteSpace($headers['X-Api-Key'])) 'Sonarr API key missing'
    $series=@(foreach($batch in @(Invoke-HEVCSonarrRead -Uri "$SonarrBase/series" -Headers $headers)){foreach($row in $batch){$row}})
    $owners=@($series | Where-Object {$oldPath.StartsWith(((Local-Path ([string]$_.path)).TrimEnd('\')+'\'),[StringComparison]::OrdinalIgnoreCase)})
    Assert ($owners.Count -eq 1) 'Historical library series ownership ambiguous'
    $sid=[int]$owners[0].id
    $episodes=@(foreach($batch in @(Invoke-HEVCSonarrRead -Uri "$SonarrBase/episode?seriesId=$sid" -Headers $headers)){foreach($row in $batch){$row}})
    $files=@(foreach($batch in @(Invoke-HEVCSonarrRead -Uri "$SonarrBase/episodefile?seriesId=$sid" -Headers $headers)){foreach($row in $batch){$row}})
    $same=@($files | Where-Object {[int]$_.id -eq $id})
    if ($same.Count -eq 1) {
        Assert (-not (Test-Path -LiteralPath $oldPath -PathType Leaf)) 'Existing historical path has unexpected bytes'
        $p=Local-Path ([string]$same[0].path)
        Assert ($p.StartsWith(((Local-Path ([string]$owners[0].path)).TrimEnd('\')+'\'),[StringComparison]::OrdinalIgnoreCase)) 'Renamed file outside series'
        Assert (@($episodes | Where-Object {[int]$_.episodeFileId -eq $id -and $_.hasFile}).Count -gt 0) 'Renamed file has no episode owner'
        $before=Get-Item -LiteralPath $p
        Assert ($before.Length -eq [int64]$same[0].size -and $before.Length -gt 0) 'Renamed library size mismatch'
        Assert ((SHA $p) -eq [string]$Receipt.EncodedHash) 'Renamed library fingerprint mismatch'
        $after=Get-Item -LiteralPath $p
        Assert ($before.Length -eq $after.Length -and $before.LastWriteTimeUtc -eq $after.LastWriteTimeUtc) 'Renamed file changed during verification'
        return [pscustomobject]@{Disposition='RENAMED';OldId=$id;NewId=$id;CurrentPath=$p;CurrentSHA256=[string]$Receipt.EncodedHash;HistoryKey=[string]$Manifest.HistoryKey}
    }
    Assert ($same.Count -eq 0) 'Duplicate Sonarr file ID'
    $history=@(foreach($batch in @(Invoke-HEVCSonarrRead -Uri "$SonarrBase/history/series?seriesId=$sid" -Headers $headers -TimeoutSeconds 45)){foreach($row in $batch){$row}})
    $oldImports=@($history | Where-Object {$_.eventType -eq 'downloadFolderImported' -and [string]$_.data.fileId -eq [string]$id -and (Historical-Path ([string]$_.data.importedPath)) -ieq $oldPath -and [string]$_.downloadId -ieq [string]$Manifest.TorrentHash})
    Assert ($oldImports.Count -eq 1) 'Historical import identity absent or ambiguous'
    Assert ([int]$oldImports[0].seriesId -eq $sid -and [datetimeoffset]$oldImports[0].date -le [datetimeoffset]$Receipt.TimeUtc) 'Original import chronology or series identity mismatch'
    $eid=[int]$oldImports[0].episodeId
    $ep=@($episodes | Where-Object {[int]$_.id -eq $eid -and $_.hasFile})
    Assert ($ep.Count -eq 1 -and [int]$ep[0].episodeFileId -gt 0 -and [int]$ep[0].episodeFileId -ne $id) 'No distinct current episode file'
    $newId=[int]$ep[0].episodeFileId
    $current=@($files | Where-Object {[int]$_.id -eq $newId})
    Assert ($current.Count -eq 1) 'Current Sonarr file absent or ambiguous'
    $p=Local-Path ([string]$current[0].path)
    Assert ($p.StartsWith(((Local-Path ([string]$owners[0].path)).TrimEnd('\')+'\'),[StringComparison]::OrdinalIgnoreCase)) 'Replacement outside series'
    $deleted=@($history | Where-Object {$_.eventType -eq 'episodeFileDeleted' -and [int]$_.episodeId -eq $eid -and [string]$_.data.reason -ceq 'Upgrade' -and (Historical-Path ([string]$_.sourceTitle)) -ieq $oldPath -and [int64]$_.data.size -eq [int64]$Manifest.EncodedBytes -and [datetimeoffset]$_.date -ge [datetimeoffset]$Receipt.TimeUtc})
    Assert ($deleted.Count -eq 1) 'Exact historical upgrade deletion not established'
    Assert ([int]$deleted[0].seriesId -eq $sid -and [int64]$deleted[0].id -gt [int64]$oldImports[0].id) 'Upgrade deletion chronology or series identity mismatch'
    $imports=@($history | Where-Object {$_.eventType -eq 'downloadFolderImported' -and [int]$_.episodeId -eq $eid -and [string]$_.data.fileId -eq [string]$newId -and (Historical-Path ([string]$_.data.importedPath)) -ieq $p -and [int64]$_.id -gt [int64]$deleted[0].id -and [datetimeoffset]$_.date -ge [datetimeoffset]$deleted[0].date})
    Assert ($imports.Count -eq 1) 'Current replacement import not established'
    Assert ([int]$imports[0].seriesId -eq $sid -and [int]$current[0].seriesId -eq $sid -and [int]$ep[0].seriesId -eq $sid) 'Replacement series identity mismatch'
    Assert (@($episodes | Where-Object {[int]$_.episodeFileId -eq $newId}).Count -eq 1) 'Multi-episode replacement requires review'
    Assert (-not (Test-Path -LiteralPath $oldPath -PathType Leaf) -or $p -ieq $oldPath) 'Unexpected file remains at historical path'
    Assert (Test-Path -LiteralPath $p -PathType Leaf) 'Replacement media missing'
    $before=Get-Item -LiteralPath $p
    Assert ($before.Length -eq [int64]$current[0].size -and $before.Length -gt 0) 'Replacement size mismatch'
    $hash=SHA $p
    $after=Get-Item -LiteralPath $p
    Assert ($before.Length -eq $after.Length -and $before.LastWriteTimeUtc -eq $after.LastWriteTimeUtc) 'Replacement changed during verification'
    return [pscustomobject]@{Disposition='SUPERSEDED';OldId=$id;NewId=$newId;EpisodeId=$eid;SeriesId=$sid;DeleteEventId=[int]$deleted[0].id;ImportEventId=[int]$imports[0].id;CurrentPath=$p;CurrentSHA256=$hash;HistoryKey=[string]$Manifest.HistoryKey}
}

# Historical-only rollback verification. Ordinary commit verification stays unchanged.
function Get-V501HistoricalRollbackHash($Receipt,$Historical) {
    Assert ([string]$Receipt.Status -eq 'COMMITTED') 'Historical rollback requires finalized receipt'
    Assert ([string]$Historical.Disposition -in @('RENAMED','SUPERSEDED')) 'Unknown historical disposition'
    Assert ([int]$Historical.OldId -eq [int]$Receipt.EpisodeFileId -and [string]$Historical.HistoryKey -ceq [string]$Receipt.HistoryKey) 'Historical rollback identity mismatch'
    if ($Historical.Disposition -eq 'RENAMED') {
        Assert ([int]$Historical.NewId -eq [int]$Historical.OldId -and [string]$Historical.CurrentSHA256 -ieq [string]$Receipt.EncodedHash) 'Rename proof mismatch'
    } else {
        Assert ([int]$Historical.NewId -gt 0 -and [int]$Historical.NewId -ne [int]$Historical.OldId -and [int]$Historical.DeleteEventId -gt 0 -and [int]$Historical.ImportEventId -gt [int]$Historical.DeleteEventId) 'Upgrade proof mismatch'
    }
    $path=[string]$Historical.CurrentPath
    RP-Safe $path 'F:\Media\Final\TV Shows'
    $before=Get-Item -LiteralPath $path -ErrorAction Stop
    Assert ($before.Length -gt 0 -and [string]$Historical.CurrentSHA256 -match '^[a-fA-F0-9]{64}$') 'Invalid replacement identity'
    Assert ((SHA $path) -eq [string]$Historical.CurrentSHA256) 'Historical replacement changed since Sonarr verification'
    $after=Get-Item -LiteralPath $path -ErrorAction Stop
    Assert ($before.Length -eq $after.Length -and $before.LastWriteTimeUtc -eq $after.LastWriteTimeUtc) 'Replacement changed during rollback verification'
    if (Test-Path -LiteralPath ([string]$Receipt.Backup) -PathType Leaf) {return (RP-VerifiedHash $Receipt)}
    # Reproduce the retirement verifier's historical identity and receipt checks.
    # Only the obsolete live-library assertion is replaced by the proof above.
    $proof=RP-Json (RP-ProofPath $Receipt)
    RP-Require ($proof.State -eq 'CONFIRMED') 'Rollback retirement not confirmed'
    foreach($key in @('EpisodeFileId','HistoryKey','Backup','Library','Torrent','OriginalHash','EncodedHash')) {
        RP-Require ([string]$proof.$key -ceq [string]$Receipt.$key) "Retirement identity mismatch: $key"
    }
    RP-Require ((RP-Hash ([string]$proof.ReceiptPath)) -eq $proof.ReceiptSHA256) 'Retired receipt changed'
    return [string]$proof.OriginalHash
}

function Verify-Completed([object]$Manifest,[object]$Receipt) {
    $id=[int]$Manifest.EpisodeFileId
    Assert ([int]$Receipt.EpisodeFileId -eq $id) 'Receipt ID mismatch'
    Assert ([string]$Receipt.HistoryKey -ceq [string]$Manifest.HistoryKey) 'Receipt history key mismatch'
    Assert ([string]$Receipt.OriginalHash -ieq [string]$Manifest.OriginalSHA256) 'Receipt original hash mismatch'
    Assert ([string]$Receipt.EncodedHash -ieq [string]$Manifest.EncodedSHA256) 'Receipt encoded hash mismatch'
    Assert ([string]$Receipt.Status -in @('COMMITTED_AWAITING_SONARR_RESCAN','COMMITTED')) 'Not a successful commit receipt'
    foreach($field in @('Library','Torrent','Backup','Encoded')) {Assert (-not [string]::IsNullOrWhiteSpace([string]$Receipt.$field)) "Receipt missing $field"}
    Assert ([string]$Receipt.Library -ieq [string]$Manifest.Original) 'Library path mismatch'
    Assert ([string]$Receipt.Torrent -ieq [string]$Manifest.TorrentDownload) 'Torrent path mismatch'
    Assert ([string]$Receipt.Encoded -ieq [string]$Manifest.EncodedFile) 'Encoded path mismatch'
    $observedHash=$null
    if (Test-Path -LiteralPath ([string]$Receipt.Library) -PathType Leaf) {$observedHash=SHA ([string]$Receipt.Library)}
    $historical=$null
    $remux=RP-Remux $Receipt
    $expected=if($remux){$remux.OutputSHA256}else{$Receipt.EncodedHash}
    if ($observedHash -ine $expected -and !$remux) {$historical=Get-V50HistoricalDisposition $Manifest $Receipt}
    if ($null -ne $historical) {
        # Do not treat the replacement as the old encoded file. Verify old protections independently.
        if (Test-Path -LiteralPath ([string]$Receipt.Encoded) -PathType Leaf) {
            Assert ((SHA ([string]$Receipt.Encoded)) -eq [string]$Receipt.EncodedHash) 'Historical staged HEVC hash mismatch'
        }
        Assert-VerifiedTorrentOrCleanup $Receipt $Manifest $id
        Assert ((Get-V501HistoricalRollbackHash $Receipt $historical) -eq ([string]$Receipt.OriginalHash).ToUpperInvariant()) 'Historical rollback proof mismatch'
        Log ('V50.1 HISTORICAL PROOF: '+(ConvertTo-Json -InputObject $historical -Compress -Depth 5))
        return $historical
    }
    Assert ($observedHash -eq $expected) 'Committed HEVC library missing or hash mismatch'
    if (Test-Path -LiteralPath ([string]$Receipt.Encoded) -PathType Leaf) {
        Assert ((SHA ([string]$Receipt.Encoded)) -eq ([string]$Receipt.EncodedHash).ToUpperInvariant()) 'Staged HEVC hash mismatch'
    } else {
        # A committed, hash-verified library is authoritative after the staging copy is retired.
        Log "PASS: committed HEVC ID $id has no staging copy; verified library hash instead"
    }
    Assert-VerifiedTorrentOrCleanup $Receipt $Manifest $id
    Assert ((RP-VerifiedHash $Receipt) -eq ([string]$Receipt.OriginalHash).ToUpperInvariant()) 'Original rollback backup hash mismatch'
    $s=Get-SonarrRecord $id
    Assert ((Local-Path ([string]$s.path)) -ieq [string]$Receipt.Library) 'Sonarr library path does not match receipt'
    if ([int64]$s.size -eq (Get-Item -LiteralPath ([string]$Receipt.Library)).Length) {
        Log "PASS: Sonarr file metadata matches committed HEVC ID $id"
    } else {
        Log "PENDING: Sonarr file ID $id has stale size. Media hashes verified. Sonarr rescan still needed."
    }
}
function Append-CommitEvent([object]$Manifest,[string]$ReceiptPath) {
    $last=Get-LatestRecord ([string]$Manifest.HistoryKey)
    if ([string]$last.Status -eq 'COMMITTED') {Log "ALREADY COMMITTED history ID $($Manifest.EpisodeFileId)";return}
    Assert ([string]$last.Status -eq 'VALIDATED_STAGED_ONLY') "Unsafe journal state $($last.Status) for ID $($Manifest.EpisodeFileId)"
    Assert ([string]$last.SourceSHA256 -ieq [string]$Manifest.OriginalSHA256) 'Journal source identity mismatch'
    $entry=[ordered]@{
        TimeUtc=[DateTime]::UtcNow.ToString('o')
        Key=[string]$last.Key
        EpisodeFileId=[int]$last.EpisodeFileId
        Source=[string]$last.Source
        SourceSHA256=([string]$last.SourceSHA256).ToUpperInvariant()
        TorrentHash=[string]$last.TorrentHash
        Status='COMMITTED'
        Detail="Verified postcommit receipt: $ReceiptPath; Sonarr metadata may require rescan"
    }
    $payload=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $entry -Compress -Depth 6)+"`n")
    $stream=[IO.FileStream]::new($Journal,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try {$stream.Write($payload,0,$payload.Length);$stream.Flush($true)} finally {$stream.Dispose()}
    Log "APPENDED COMMITTED history ID $($Manifest.EpisodeFileId)"
}
function Get-StageCandidates {
    $items=@()
    if (-not (Test-Path -LiteralPath $StageRoot -PathType Container)) {return $items}
    foreach($folder in @(Get-ChildItem -LiteralPath $StageRoot -Directory -ErrorAction Stop)) {
        $file=Join-Path $folder.FullName 'Result.json'
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {continue}
        try {$m=Get-Content -LiteralPath $file -Raw | Convert-HEVCRecordPath | ConvertFrom-Json -Depth 30 -ErrorAction Stop}
        catch {throw "Corrupt staging manifest $file"}
        if ([string]$m.Status -ne 'VALIDATED_STAGED_ONLY') {continue}
        Assert ([int]$m.EpisodeFileId -gt 0 -and [string]$m.EpisodeFileId -eq $folder.Name) "Staging folder ID mismatch $file"
        Assert ([double]$m.VMAF -ge 95 -and [double]$m.SavingsPct -ge 10) "Staging quality threshold failed $file"
        Assert ([string]$m.HistoryKey -match '^[0-9]+\|[a-fA-F0-9]{64}\|') "Staging history key invalid $file"
        $items+=[pscustomobject]@{Id=[int]$m.EpisodeFileId;Manifest=$m;Path=$file}
    }
    return $items
}
function Recover-BReplacedReceipt([object]$Manifest,[object]$Entry,[string]$WorkerMutexName='Local\MediaHEVCValidationWorker') {
    $guard=[Threading.Mutex]::new($false,$WorkerMutexName)
    $held=$false
    try {
        try {$held=$guard.WaitOne(0)} catch [Threading.AbandonedMutexException] {$held=$true}
        Assert $held 'Another unattended coordinator is already running'
        $r=$Entry.Data
        Assert ([string]$r.Status -in @('PREPARED','REPLACED_POSTCHECK_PENDING')) 'Interrupted receipt requires manual review'
        Assert ([string](Get-LatestRecord ([string]$Manifest.HistoryKey)).Status -eq 'VALIDATED_STAGED_ONLY') 'Interrupted commit journal not validated'
        Assert ([string]$r.HistoryKey -ceq [string]$Manifest.HistoryKey) 'Interrupted receipt key mismatch'
        Assert ((SHA ([string]$r.Library)) -eq [string]$r.EncodedHash) 'Interrupted receipt not proven replaced; preserve and review'
        Assert ((SHA ([string]$r.Backup)) -eq [string]$r.OriginalHash) 'Interrupted receipt original backup unverified'
        $data=Read-BRecoveryJson $Entry.File
        $data['Status']='COMMITTED_AWAITING_SONARR_RESCAN'
        $verified=[pscustomobject]$data
        Verify-Completed $Manifest $verified
        Backup-BRecoveryFile $Entry.File
        $data['RecoveredUtc']=[DateTime]::UtcNow.ToString('o')
        Write-BRecoveryJson $Entry.File $data
        Log "RECOVERY: verified already-replaced receipt ID $($Manifest.EpisodeFileId); no media replacement"
        return [pscustomobject]@{File=$Entry.File;Data=$verified}
    } finally {if ($held) {$guard.ReleaseMutex()};$guard.Dispose()}
}
function Handle-Stage([object]$Candidate,[bool]$CommitAllowed,[bool]$Reconcile) {
    $id=$Candidate.Id
    $m=$Candidate.Manifest
    $last=Get-LatestRecord ([string]$m.HistoryKey)
    $receipts=@(Read-Receipts $id)
    $success=@($receipts | Where-Object {
        [string]$_.Data.Status -in @('COMMITTED_AWAITING_SONARR_RESCAN','COMMITTED') -and
        [string]$_.Data.HistoryKey -ceq [string]$m.HistoryKey
    })
    Assert ($success.Count -le 1) "Ambiguous successful commit receipts for ID $id"
    if ($success.Count -eq 0 -and $Reconcile) {
        $interrupted=@($receipts | Where-Object { [string]$_.Data.Status -in @('PREPARED','REPLACED_POSTCHECK_PENDING','CRITICAL_ROLLBACK_FAILED','REVIEW_REQUIRED') })
        if ($interrupted.Count -eq 1 -and [string]$interrupted[0].Data.Status -in @('PREPARED','REPLACED_POSTCHECK_PENDING')) {
            $success=@(Recover-BReplacedReceipt $m $interrupted[0])
        }
    }
    if ($success.Count -eq 1) {
        $other=@($receipts | Where-Object { $_.File -ine $success[0].File -and [string]$_.Data.Status -in @('PREPARED','REPLACED_POSTCHECK_PENDING','CRITICAL_ROLLBACK_FAILED','REVIEW_REQUIRED') })
        Assert ($other.Count -eq 0 -or ($id -eq 3 -and $other.Count -eq 1 -and (Split-Path -Leaf $other[0].File) -eq 'commit-20261121-003426.json')) 'Competing unresolved receipt requires review'
        $removed=Join-Path (Split-Path -Parent $Journal) 'RemovedMedia.json'
        if ($last.Status -eq 'COMMITTED' -and (Test-Path -LiteralPath $removed)) {
            $entries=@(Get-Content -LiteralPath $removed -Raw | Convert-HEVCRecordPath | ConvertFrom-Json | Where-Object HistoryKey -CEQ $m.HistoryKey)
            if ($entries.Count) {
                $receipt=$success[0].Data
                Assert ($entries.Count -eq 1 -and $receipt.Status -eq 'COMMITTED' -and
                    $entries[0].ManifestSHA256 -ceq (SHA $Candidate.Path) -and
                    $entries[0].ReceiptSHA256 -ceq (SHA $success[0].File)) "Removed media evidence mismatch ID $id"
                foreach($path in $receipt.Library,$receipt.Torrent,$receipt.Backup,$receipt.Encoded) {
                    Assert (!(Test-Path -LiteralPath $path)) "Removed media path in use again ID $id"
                }
                return 'REMOVED_BY_OPERATOR'
            }
        }
        $historicalProof=Verify-Completed $m $success[0].Data
        if($Mode -in @('RunOnce','LifecycleAudit') -and $last.Status -eq 'COMMITTED'){
            RP-ReviewExpiry $success[0] $historicalProof ($Mode -eq 'RunOnce' -and $CommitAllowed -and $Reconcile)
        }
        if ($null -ne $historicalProof) {
            # Verify-Completed has already proven a rename or upgrade plus historical protections.
            return 'HISTORICAL_VERIFIED'
        }
        if ($Reconcile) {
            Append-CommitEvent $m $success[0].File
            if ($id -eq 3) {Reconcile-BLegacyThree $m $success[0]}
            if (-not (Complete-BSonarrReceipt $success[0] $CommitAllowed)) {return 'PENDING_RESCAN'}
        }
        return 'COMPLETE' 
    }
    Assert ([string]$last.Status -eq 'VALIDATED_STAGED_ONLY') "Cannot commit ID $id with history $($last.Status) and no successful receipt"
    # A PREPARED or unresolved receipt is not proof of a successful or rolled-back transaction.
    $unresolved=@($receipts | Where-Object { [string]$_.Data.Status -in @('PREPARED','REPLACED_POSTCHECK_PENDING','CRITICAL_ROLLBACK_FAILED','REVIEW_REQUIRED') })
    Assert ($unresolved.Count -eq 0) "Unresolved receipt for ID $id requires manual inspection"
    if (-not $CommitAllowed) {
        Log "READY: staged ID $id VMAF=$($m.VMAF) savings=$($m.SavingsPct)%"
        if ($Mode -eq 'Audit') {$null=Invoke-Child $Commit @('-Mode','Preview','-EpisodeFileId',[string]$id)}
        return 'READY'
    }
    Log "COMMIT PREVIEW: ID $id"
    $null=Invoke-Child $Commit @('-Mode','Preview','-EpisodeFileId',[string]$id)
    Log "COMMIT: ID $id"
    $null=Invoke-Child $Commit @('-Mode','Commit','-EpisodeFileId',[string]$id,'-AllowCommit')
    $after=@(Read-Receipts $id | Where-Object { [string]$_.Data.Status -in @('COMMITTED_AWAITING_SONARR_RESCAN','COMMITTED') -and [string]$_.Data.HistoryKey -ceq [string]$m.HistoryKey })
    Assert ($after.Count -eq 1) "Commit receipt missing or ambiguous after ID $id"
    Verify-Completed $m $after[0].Data
    Append-CommitEvent $m $after[0].File
    if (-not (Complete-BSonarrReceipt $after[0] $true)) {return 'PENDING_RESCAN'}
    return 'COMMITTED'
}
# MEDIA-MAINTENANCE-DRAIN-V1: only interrupt between complete transactions.
function Test-MaintenanceDrain {
    Test-Path -LiteralPath (Join-Path 'D:\Services\HEVC' 'State\MaintenanceDrain.request.json')
}
function Assert-MaintenanceBoundary {
    if (Test-MaintenanceDrain) { throw 'MEDIA_MAINTENANCE_DRAIN_REQUESTED' }
}
function Sync-StandaloneReceipts {
    if(!(Test-Path -LiteralPath $StandaloneRoot)){return}
    RP-Safe $StandaloneRoot 'F:\Media\HEVC'
    foreach($dir in Get-ChildItem -LiteralPath $StandaloneRoot -Directory){
        $path=Join-Path $dir.FullName 'Commit.json'
        if(!(Test-Path -LiteralPath $path)){continue}
        try {
            RP-Safe $path $StandaloneRoot
            $r=RP-Json $path
            Assert ($dir.Name -cmatch '\A[1-9][0-9]*\z' -and $r.Member.ArrFileId -eq $dir.Name) 'Invalid standalone receipt'
            if($r.PSObject.Properties['Retirement']){
                Assert ($r.Retirement.State -eq 'CONFIRMED') 'Standalone retirement interrupted'
                continue
            }
            Assert ($r.Status -in 'AWAITING_LIBRARY_VERIFICATION','LIBRARY_VERIFIED') 'Standalone commit interrupted'
            if(Test-PlacementExpiry $r ([datetimeoffset]::UtcNow)){$op='RetireMember'}
            elseif($r.Status -eq 'AWAITING_LIBRARY_VERIFICATION'){$op='VerifyMember'}
            else{continue}
            Assert-MaintenanceBoundary
            $null=Invoke-Child $Commit @('-Mode',$op,'-StandaloneId',$dir.Name,'-AllowCommit')
        } catch {
            Assert-MaintenanceBoundary
            Log "HOLD standalone $($dir.Name): $($_.Exception.Message)"
        }
    }
}

function Invoke-StandaloneCycle {
    if(!(Test-Path -LiteralPath 'D:\Services\HEVC\Configuration\Standalone.json')){return 'None'}
    $free=(Get-PSDrive F).Free
    $reserve=RP-Bytes
    $eligible=@(Get-StandaloneEpisodes | Where-Object JellyfinCodec -ne 'hevc' | Sort-Object {[long]$_.Bytes})
    foreach($row in $eligible){
        $id=$row.ArrFileId
        $dir=Join-Path $StandaloneRoot $id
        $stage=Join-Path $dir 'Encoding.json'
        if(Test-Path -LiteralPath (Join-Path $dir 'Commit.json')){continue}
        $attempted=!(Test-Path -LiteralPath $dir)
        if($attempted){
            $need=2*[long]$row.Bytes
            if($reserve+$need+1MB -gt 15GB -or $free -le $need+2GB){continue}
            Assert-MaintenanceBoundary
            if((SHA $row.Library) -cne $row.SourceSHA256){Log "HOLD standalone $id source changed";continue}
            try {
                $null=Invoke-Child $Worker @('-Mode','RunOnce','-StandaloneId',$id)
            } catch {
                Assert-MaintenanceBoundary
                if(!(Test-Path -LiteralPath $stage) -or (RP-Json $stage).Status -ne 'FAILED_REVIEW_REQUIRED'){throw}
                Log "HOLD standalone $id encoding failed, original retained"
                return 'Held'
            }
            if(!(Test-Path -LiteralPath $stage)){return 'Deferred'}
        }
        if(!(Test-Path -LiteralPath $stage)){Log "HOLD standalone $id missing encoding record";continue}
        RP-Safe $stage $StandaloneRoot
        $record=RP-Json $stage
        if($record.Status -eq 'KEEP_ORIGINAL'){
            if($attempted){return 'Kept'}
            continue
        }
        if($record.Status -ne 'VALIDATED_STAGED_ONLY'){Log "HOLD standalone $id $($record.Status)";continue}
        Assert-MaintenanceBoundary
        $null=Invoke-Child $Commit @('-Mode','Commit','-StandaloneId',$id,'-AllowCommit')
        return 'Placed'
    }
    return 'None'
}

function Invoke-MemberExpiry {
    $members=Join-Path (Split-Path -Parent $RollbackRoot) 'Members'
    if(!(Test-Path -LiteralPath $members)){return}
    RP-Safe $members (Split-Path -Parent $RollbackRoot)
    foreach($file in Get-ChildItem -LiteralPath $members -Filter Commit.json -Recurse -File -ErrorAction Stop){
        Assert-MaintenanceBoundary
        RP-Safe $file.FullName $members
        $key=[IO.Path]::GetRelativePath($members,$file.DirectoryName).Replace('\','/')
        Assert ($key -cmatch '\A[0-9a-f]{40}/(0|[1-9][0-9]*)\z') 'Unexpected member receipt directory'
        $receipt=RP-Json $file.FullName
        if(!(Test-MemberExpiry $receipt ([datetimeoffset]::UtcNow))){continue}
        Assert ($receipt.Member.MemberKey -eq $key) 'Wrong member rollback identity'
        try {
            $null=Invoke-Child $Commit @('-Mode','RetireMember','-MemberKey',$key,'-AllowCommit')
            Log "Member rollback retirement checked for $key"
        } catch {
            Assert-MaintenanceBoundary
            Log "HOLD rollback $key $($_.Exception.Message)"
        }
    }
}
function Invoke-PostCommitCleanup {
    Assert-MaintenanceBoundary
    Assert $script:Held 'Controller lock required at cleanup boundary'
    $script:Lock.ReleaseMutex();$script:Held=$false
    try {
        $cleanup=Join-Path $Root 'Invoke-HEVCTorrentCleanup.ps1'
        $null=Invoke-Child $cleanup @('-Mode','Apply','-AuthorizeTorrentDeletion','-BoundaryCoordinatorPid',[string]$PID)
    } finally {
        # HEVC_CONTROLLER_REACQUIRE_V1: bounded wait, never bypass ownership.
        $deadline=[Diagnostics.Stopwatch]::StartNew()
        while (-not $script:Held -and $deadline.Elapsed.TotalSeconds -lt 60) {
            Assert-MaintenanceBoundary
            try {$script:Held=$script:Lock.WaitOne(1000)} catch [Threading.AbandonedMutexException] {$script:Held=$true; Log 'Recovered abandoned controller mutex after cleanup'}
        }
        Assert $script:Held 'Controller lock could not be reacquired after cleanup within 60 seconds; stop before next encode'
        Assert-MaintenanceBoundary
        Log 'PASS: Controller mutex reacquired after cleanup'
    }
}
function Sweep-Staging([bool]$Allow,[bool]$Reconcile) {
    # HEVC_SWEEP_CACHE_V1
    if (-not (Get-Variable -Name VerifiedSweep -Scope Script -ErrorAction SilentlyContinue)) {
        $script:VerifiedSweep=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    }
    $pending=0
    $skipped=0
    foreach($candidate in @(Get-StageCandidates | Sort-Object Id)) {
        $key=[string]$candidate.Manifest.HistoryKey
        $signature=SHA $candidate.Path
        $receipts=@(Read-Receipts $candidate.Id)
        foreach($r in @($receipts | Sort-Object File)) {
            $signature+='|'+[string]$r.File+'|'+(SHA ([string]$r.File))
        }
        $last=Get-LatestRecord $key
        if ($Allow -and $Reconcile -and [string]$last.Status -eq 'COMMITTED' -and
            $script:VerifiedSweep.ContainsKey($key) -and $script:VerifiedSweep[$key] -ceq $signature) {
            $skipped++
            continue
        }
        $outcome=Handle-Stage $candidate $Allow $Reconcile
        Log "STAGING ID $($candidate.Id) outcome=$outcome"
        if ($outcome -in @('READY','PENDING_RESCAN')) {$pending++}
        if ($Allow -and $Reconcile -and $outcome -in @('COMPLETE','COMMITTED')) {
            $last=Get-LatestRecord $key
            Assert ([string]$last.Status -eq 'COMMITTED') 'Successful staging outcome missing committed history'
            # Re-read after commit because the receipt may have been created or updated.
            $signature=SHA $candidate.Path
            foreach($r in @(Read-Receipts $candidate.Id | Sort-Object File)) {
                $signature+='|'+[string]$r.File+'|'+(SHA ([string]$r.File))
            }
            $script:VerifiedSweep[$key]=$signature
        }
    }
    if ($skipped -gt 0) {Log "RECONCILIATION: reused $skipped verified commits from this run"}
    return $pending
}
function Get-PendingMember {
    $members=Join-Path $StageRoot 'Members'
    if(!(Test-Path -LiteralPath $members)){return}
    RP-Safe $members $StageRoot
    $groups=@(Get-ChildItem -LiteralPath $members -Force -ErrorAction Stop)
    if(!$groups.Count){return}
    Assert ($groups.Count -eq 1 -and $groups[0].PSIsContainer -and $groups[0].Name -cmatch '\A[a-f0-9]{40}\z') 'Unexpected member staging group'
    RP-Safe $groups[0].FullName $StageRoot
    $items=@(Get-ChildItem -LiteralPath $groups[0].FullName -Force -ErrorAction Stop)
    Assert ($items.Count -eq 1 -and $items[0].PSIsContainer -and $items[0].Name -cmatch '\A(0|[1-9][0-9]*)\z') 'Unexpected member staging index'
    $key=$groups[0].Name+'/'+$items[0].Name
    $file=Join-Path $items[0].FullName 'Member.json'
    RP-Safe $file $StageRoot
    $stage=RP-Json $file
    Assert ($stage.Status -ceq 'STAGED_ONLY' -and $stage.Member.MemberKey -ceq $key) "Review interrupted member $key"
    return $key
}
function Read-MemberCommit([string]$Key) {
    $base=Split-Path -Parent $RollbackRoot
    $dir=Join-Path $base "Members\$Key"
    if(!(Test-Path -LiteralPath $dir)){return}
    $file=Join-Path $dir 'Commit.json'
    RP-Safe $file $base
    $receipt=RP-Json $file
    Assert ($receipt.Member.MemberKey -ceq $Key -and $receipt.Status -cin 'AWAITING_LIBRARY_VERIFICATION','LIBRARY_VERIFIED') "Review member receipt $Key"
    return $receipt.Status
}
function Invoke-MemberCycle {
    Assert ($script:Held -and $AuthorizeLibraryReplacement.IsPresent -and $Mode -eq 'RunOnce') 'Authorized controller required'
    Assert-MaintenanceBoundary
    $key=Get-PendingMember
    if(!$key){
        $null=Invoke-Child $Worker @('-Mode','RunOnce','-NextMember')
        Assert-MaintenanceBoundary
        $key=Get-PendingMember
        if(!$key){return 'None'}
    }
    if(!(Read-MemberCommit $key)){
        Assert-MaintenanceBoundary
        $null=Invoke-Child $Commit @('-Mode','Commit','-MemberKey',$key,'-AllowCommit')
        Assert ((Read-MemberCommit $key) -eq 'AWAITING_LIBRARY_VERIFICATION') "Missing commit evidence for $key"
    }
    for($attempt=1;$attempt -le 3;$attempt++){
        Assert-MaintenanceBoundary
        try {
            $null=Invoke-Child $Commit @('-Mode','VerifyMember','-MemberKey',$key,'-AllowCommit')
        }catch{
            if($_.Exception.Message -cne "Child failed with exit 75 : $Commit"){throw}
            if($attempt -eq 3){return 'Pending'}
            Start-Sleep -Seconds 15
            continue
        }
        Assert ((Read-MemberCommit $key) -eq 'LIBRARY_VERIFIED' -and !(Get-PendingMember)) "Member verification incomplete for $key"
        return 'Verified'
    }
}
function Run-WorkerOnce {
    $before=Read-History
    $childFailure=$null

    try {
        $null=Invoke-Child $Worker @('-Mode','RunOnce')
    } catch {
        $childFailure=$_
    }

    $after=Read-History
    $new=@($after.Values | Where-Object {
        -not $before.ContainsKey([string]$_.Key) -or
            ($before[$_.Key].Status -eq 'FAILED_REVIEW_REQUIRED' -and $before[$_.Key].Detail -ceq 'INTERRUPTED_RETRY' -and
             $_.TimeUtc -ne $before[$_.Key].TimeUtc)
    })

    Assert ($new.Count -le 1) 'Unexpected multiple new history keys after a worker cycle'

    if ($null -ne $childFailure) {
        if ($childFailure.Exception.Message -cne "Child failed with exit 1 : $Worker") {
            throw $childFailure
        }

        if ($new.Count -ne 1) {
            throw $childFailure
        }

        $record=$new[0]

        if ([string]$record.Status -ne 'FAILED_REVIEW_REQUIRED') {
            throw $childFailure
        }

        $reason=[string]$record.Detail
        $id=[int]$record.EpisodeFileId
        Assert ($id -gt 0) 'Invalid rejected episode ID'

        $manifestPath=Join-Path (Join-Path $StageRoot ([string]$id)) 'Result.json'
        $m=Get-Content -LiteralPath $manifestPath -Raw | Convert-HEVCRecordPath | ConvertFrom-Json

        Assert ([int]$m.EpisodeFileId -eq $id) 'Rejection ID mismatch'
        Assert ([string]$m.Status -eq 'FAILED_REVIEW_REQUIRED') 'Rejection manifest state mismatch'
        Assert ([string]$m.HistoryKey -ceq [string]$record.Key) 'Rejection history mismatch'
        Assert ([string]$m.Error -ceq $reason) 'Rejection reason mismatch'
        if (!(Test-HEVCRejection $m)) {throw $childFailure}
        Assert ([string]$m.Original -ieq [string]$record.Source) 'Rejection source mismatch'
        Assert ([string]$m.SourceSHA256 -ieq [string]$record.SourceSHA256) 'Rejection source identity mismatch'
        Assert ((SHA ([string]$record.Source)) -eq ([string]$record.SourceSHA256)) 'Rejected source hash changed'

        $receipts=@(Read-Receipts $id | Where-Object {
            [string]$_.Data.HistoryKey -ceq [string]$record.Key
        })

        Assert ($receipts.Count -eq 0) 'Unexpected commit receipt for rejected source'

        Log "REJECTED: EpisodeFile ID $id - $reason"
        Log 'PASS: Original source verified. Rejected output will not be committed.'
        Log 'CONTINUE: Processing next eligible source within cycle budget'

        return $true
    }

    if ($new.Count -eq 0) {
        Log 'No new source version recorded'
        return $false
    }

    Assert ([string]$new[0].Status -eq 'VALIDATED_STAGED_ONLY') "New episode ended with state $($new[0].Status), review required"

    Log "New validated episode file ID $($new[0].EpisodeFileId)"
    return $true
}
function Self-Test {
    Assert (Test-HEVCInterrupted @{Status='RUNNING'}) 'Orphaned run not recognized'
    Assert (Test-HEVCInterrupted @{Status='FAILED_REVIEW_REQUIRED';Error='FFmpeg failed with exit code -1. Log: Encode.log'}) 'Force stop not recognized'
    foreach($status in 'STAGED_ONLY','VALIDATED_STAGED_ONLY','KEEP_ORIGINAL','COMMITTED'){
        Assert (!(Test-HEVCInterrupted @{Status=$status})) 'Completed work must not be retried'
    }
    Assert (!(Test-HEVCInterrupted @{Status='FAILED_REVIEW_REQUIRED';Error='FFmpeg failed with exit code 1. Log: Encode.log'})) 'Normal failure treated as interruption'
    foreach($path in '/data/TV Shows/A/B.mkv','/data/Final/TV Shows/A/B.mkv'){
        Assert ((Historical-Path $path) -ceq 'F:\Media\Final\TV Shows\A\B.mkv') 'Historical Sonarr path mismatch'
    }
    Assert ((Local-Path '/data/TV Shows/A/B.mkv') -ceq 'F:\Media\TV Shows\A\B.mkv') 'Live path was rewritten'
    Assert-WorkerBuild (Join-Path $PSScriptRoot 'Test-HEVCEncoding.ps1') (Join-Path $PSScriptRoot 'Invoke-HEVCCommit.ps1')
    $temp=Join-Path ([IO.Path]::GetTempPath()) ('hevc-unattended-selftest-'+[guid]::NewGuid().ToString('N'))
    New-Item -Path $temp -ItemType Directory | Out-Null
    try {
        $file=Join-Path $temp 'events.jsonl'
        $hash='A'*64
        $record=[ordered]@{Key="7|$hash|f:\test.mkv";EpisodeFileId=7;SourceSHA256=$hash;Status='VALIDATED_STAGED_ONLY'}
        [IO.File]::WriteAllText($file,((ConvertTo-Json $record -Compress)+"`n"),[Text.UTF8Encoding]::new($false))
        $parsed=Get-Content -LiteralPath $file -Raw | Convert-HEVCRecordPath | ConvertFrom-Json
        Assert ([string]$parsed.Status -eq 'VALIDATED_STAGED_ONLY') 'Journal parse self-test failed'
        $record.Status='COMMITTED'
        [IO.File]::AppendAllText($file,((ConvertTo-Json $record -Compress)+"`n"),[Text.UTF8Encoding]::new($false))
        $lines=@(Get-Content -LiteralPath $file | ForEach-Object {$_ | ConvertFrom-Json})
        Assert ($lines.Count -eq 2 -and [string]$lines[-1].Status -eq 'COMMITTED') 'Journal transition self-test failed'
        $StageRoot=Join-Path $temp 'Staging'
        $RollbackRoot=Join-Path $temp 'Rollback\Automated-HEVC'
        $key=('a'*40)+'/0'
        Assert (!(Get-PendingMember)) 'Unexpected pending member'
        $work=[IO.Directory]::CreateDirectory((Join-Path $StageRoot "Members\$key"))
        $stage=@{Status='STAGED_ONLY';Member=@{MemberKey=$key}}
        $stage | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work.FullName 'Member.json')
        Assert ((Get-PendingMember) -ceq $key -and !(Read-MemberCommit $key)) 'New stage not recognized'
        $dir=[IO.Directory]::CreateDirectory((Join-Path $temp "Rollback\Members\$key"))
        $path=Join-Path $dir.FullName 'Commit.json'
        $stage.Status='PREPARED'
        $stage | ConvertTo-Json | Set-Content -LiteralPath $path
        $rejected=$false
        try {$null=Read-MemberCommit $key} catch {$rejected=$_.Exception.Message -like 'Review member receipt *'}
        Assert $rejected 'Uncertain transaction accepted'
        $stage.Status='AWAITING_LIBRARY_VERIFICATION'
        $stage | ConvertTo-Json | Set-Content -LiteralPath $path
        Assert ((Read-MemberCommit $key) -ceq $stage.Status) 'Pending verification not recognized'
        Log 'SELFTEST PASS: worker and commit hashes, journal transitions and member recovery'
    } finally {Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue}
}
function Install-BackgroundTask {
    Assert ($AuthorizeLibraryReplacement.IsPresent) 'Task installation requires -AuthorizeLibraryReplacement'
    Assert ((Get-Content -LiteralPath $PSCommandPath -Raw).Length -gt 10000) 'Installer source is unexpectedly small'
    New-Item -Path $Root -ItemType Directory -Force | Out-Null
    if (Test-Path -LiteralPath $Installed) {
        $old=SHA $Installed
        $new=SHA $PSCommandPath
        if ($old -ne $new) {
            Copy-Item -LiteralPath $Installed -Destination ($Installed+'.bak-'+(Get-Date -Format 'yyyyMMdd-HHmmss')) -ErrorAction Stop
        }
    }
    if (-not [string]::Equals([IO.Path]::GetFullPath($Installed),[IO.Path]::GetFullPath($PSCommandPath),[StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $Installed -Force
    }
    Assert ((SHA $Installed) -eq (SHA $PSCommandPath)) 'Deployed controller hash mismatch'
    $arguments='-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$Installed+'" -Mode RunOnce -MaxCycles 0 -AuthorizeLibraryReplacement'
    $action=New-HEVCBackgroundAction $arguments
    $triggers=@(0,6,12,18 | ForEach-Object {New-ScheduledTaskTrigger -Daily -At ((Get-Date).Date.AddHours($_))})
    $principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -StartWhenAvailable
    Register-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $NewTask -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
    Disable-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $NewTask | Out-Null
    Log "TASK INSTALLED: $NewTask 00:00/06:00/12:00/18:00, no-console launcher, while signed in"
    Log "TASK action: $($action.Execute) $arguments"
    Log "Original task $OldTask remains Disabled; new coordinator task also remains Disabled pending separate approval"
}
try {
    if ($Mode -eq 'SelfTest') {Start-Log;Self-Test;return}
    if ($Mode -eq 'LifecycleAudit') {
        $ProgressPreference='Continue'
        # Separate log name avoids masquerading as a scheduled production run.
        New-Item -Path $Logs -ItemType Directory -Force | Out-Null
        $script:LogFile=Join-Path $Logs ('LifecycleAudit-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$PID+'.log')
        Assert-Preflight
        Lock-Controller
        $history=Read-History
        $stages=@(Get-StageCandidates)
        $committed=@($history.Values | Where-Object Status -eq 'COMMITTED')
        $failures=0
        $checked=0
        foreach($record in $committed) {
            $checked++
            Write-Progress -Activity 'V50 committed history verification' -Status "$checked/$($committed.Count) ID $($record.EpisodeFileId)" -PercentComplete (100*$checked/[math]::Max(1,$committed.Count))
            try {
                $matches=@($stages | Where-Object {[string]$_.Manifest.HistoryKey -ceq [string]$record.Key})
                Assert ($matches.Count -eq 1) 'Committed history has missing or ambiguous validated manifest'
                $result=Handle-Stage $matches[0] $false $false
                Assert ($result -in @('COMPLETE','HISTORICAL_VERIFIED','REMOVED_BY_OPERATOR')) "Unexpected audit outcome $result"
                Log "LIFECYCLE AUDIT PASS ID $($record.EpisodeFileId) outcome=$result"
            } catch {
                $failures++
                Log "LIFECYCLE AUDIT FAIL ID $($record.EpisodeFileId): $($_.Exception.Message)"
            }
        }
        Write-Progress -Activity 'V50 committed history verification' -Completed
        Log "LIFECYCLE AUDIT SUMMARY checked=$checked failures=$failures"
        Assert ($failures -eq 0) 'One or more committed lifecycle checks failed'
        return
    }
    Start-Log
    if ($Mode -in @('RunOnce','CommitReady')) { Assert-MaintenanceBoundary }
    Assert-Preflight
    if ($Mode -eq 'Expire') {
        Assert ($AuthorizeLibraryReplacement.IsPresent -and $ExpiryKey) 'Expiry requires authorization and a target'
        Lock-Controller
        Assert-MaintenanceBoundary
        if ($ExpiryKey.StartsWith('local-')) {
            $null=Invoke-Child $Commit @('-Mode','RetireMember','-StandaloneId',$ExpiryKey.Substring(6),'-AllowCommit')
        } elseif ($ExpiryKey.Contains('/')) {
            $file=Join-Path (Split-Path -Parent $RollbackRoot) "Members\$ExpiryKey\Commit.json"
            $receipt=RP-Json $file
            if ($receipt.PSObject.Properties['Retirement'] -and $receipt.Retirement.State -eq 'CONFIRMED'){return}
            $null=Invoke-Child $Commit @('-Mode','RetireMember','-MemberKey',$ExpiryKey,'-AllowCommit')
        } else {
            $items=@(Get-StageCandidates | Where-Object Id -eq ([int]$ExpiryKey))
            Assert ($items.Count -eq 1) 'Expected one validated episode'
            $entries=@(Read-Receipts $items[0].Id | Where-Object {$_.Data.Status -eq 'COMMITTED'})
            Assert ($entries.Count -eq 1) 'Expected one committed receipt'
            $entry=$entries[0]
            $historical=Verify-Completed $items[0].Manifest $entry.Data
            RP-ReviewExpiry $entry $historical $true
            Assert (!(Test-Path -LiteralPath $entry.Data.Backup)) 'Episode rollback still held'
        }
        Log "Expiry complete for $ExpiryKey"
        return
    }
    if ($Mode -eq 'DisableTask') {
        $task=Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $NewTask -ErrorAction SilentlyContinue
        if ($null -ne $task) {Disable-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $NewTask | Out-Null;Log 'Unattended task disabled'}
        return
    }
    if ($Mode -eq 'Preview') {
        Lock-Controller
        $stages=@(Get-StageCandidates | Sort-Object Id)
        foreach($item in $stages) {
            $status=[string](Get-LatestRecord ([string]$item.Manifest.HistoryKey)).Status
            Log "STAGE ID=$($item.Id) status=$status VMAF=$($item.Manifest.VMAF) savings=$($item.Manifest.SavingsPct)%"
        }
        Log "PREVIEW PASS: validated staging=$($stages.Count) history source versions=$((Read-History).Count)"
        Log 'No file replacement, no encoding and no scheduler changes'
        return
    }
    if ($Mode -eq 'Audit') {
        Lock-Controller
        $null=Sweep-Staging $false $false
        Log 'AUDIT COMPLETE: verified completed receipts and commit-preflighted pending staging; no encoding, journal append, or media replacement'
        return
    }
    if ($Mode -eq 'InstallTask') {
        Lock-Controller
        $pending=Sweep-Staging $false $false
        Assert ($pending -eq 0) "$pending validated stage(s) still need an explicit CommitReady run"
        Self-Test
        Install-BackgroundTask
        return
    }
    if ($Mode -eq 'ReconcileOnly') {
        Lock-Controller
        Assert-MaintenanceBoundary
        $guard=[Threading.Mutex]::new($false,'Local\MediaHEVCValidationWorker')
        $held=$false
        try {
            try {$held=$guard.WaitOne(0)} catch [Threading.AbandonedMutexException] {$held=$true}
            Assert $held 'Another unattended coordinator is already running'
            Recover-BStarted
            Reconcile-BLegacyOne
            $pending=Sweep-Staging $false $true
        } finally {if ($held) {$guard.ReleaseMutex()};$guard.Dispose()}
        Log "RECONCILE ONLY COMPLETE: pending=$pending; no encoding, library replacement or rescan POST"
        Assert ($pending -eq 0) "Reconciliation has $pending pending item(s); review before final acceptance"
        return
    }
    Assert ($Mode -in @('CommitReady','RunOnce')) 'Invalid mode' 
    Assert $AuthorizeLibraryReplacement.IsPresent 'Automatic library replacement requires -AuthorizeLibraryReplacement'
    Lock-Controller
    Assert-MaintenanceBoundary
    Recover-BStarted
    Reconcile-BLegacyOne
    if($Mode -eq 'RunOnce'){Invoke-MemberExpiry;Sync-StandaloneReceipts}
    $null=Sweep-Staging $true $true
    Invoke-PostCommitCleanup
    if ($Mode -eq 'CommitReady') {Log 'COMMIT READY COMPLETE: no new encoding';return}
    $standaloneDone=$false
    for($i=1;($MaxCycles -eq 0) -or ($i -le $MaxCycles);$i++) {
        if (Test-Path -LiteralPath (Join-Path 'D:\Services\HEVC' 'State\CoordinatorStop.request')) {
            Log 'GRACEFUL STOP: cycle boundary reached; no encoding or commit active'
            break
        }
        if ((Get-PSDrive F).Free -lt 10GB) {
            Log 'DEFERRED: less than 10 GiB free on F: before a new encoding cycle'
            return
        }
        if(!(Test-HEVCMemoryAvailable)){return}
        Log "CYCLE ${i}: run one eligible source, stage, validate, then guarded commit"
        Assert-MaintenanceBoundary
        if(!$standaloneDone -and !(Get-PendingMember)){
            $localResult=Invoke-StandaloneCycle
            if($localResult -eq 'Deferred'){return}
            if($localResult -in 'Kept','Held'){continue}
            if($localResult -eq 'Placed'){
                Sync-StandaloneReceipts
                continue
            }
            $standaloneDone=$true
        }
        $member=Invoke-MemberCycle
        if($member -eq 'Pending'){Log 'DEFERRED: resume member verification on the next scheduled run';return}
        if($member -eq 'Verified'){Invoke-PostCommitCleanup;continue}
        Assert-MaintenanceBoundary
        $madeNew=Run-WorkerOnce
        Assert-MaintenanceBoundary
        $null=Sweep-Staging $true $true
        if($madeNew){Invoke-PostCommitCleanup}
        if (-not $madeNew) {Log 'QUEUE EMPTY: no more eligible unprocessed sources';break}
    }
    Log 'RUN COMPLETE: post-commit cleanup boundaries completed'
 } catch {
    if ($Mode -eq 'Expire') {Log ('EXPIRY HELD: '+$_.Exception.Message);throw}
    if ($_.Exception.Message -ceq 'MEDIA_MAINTENANCE_DRAIN_REQUESTED' -or
        ($_.Exception.Message -ceq "Child failed with exit 75 : $Worker" -and (Test-MaintenanceDrain))) {
        Log 'DRAINED: maintenance request acknowledged at a transaction boundary'
        return
    }
    if ($_.Exception.Message -ceq 'HEVC_ADMISSION_DEFERRED') {
        Log 'DEFERRED: HEVC admission closed. Retry on the next scheduled run.'
        return
    }
    if ($_.Exception.Message -ceq 'Another unattended coordinator is already running') {
        Log 'SKIPPED: Another unattended coordinator is already running'
        return
    }
    Log ('FAILED: '+$_.Exception.Message)
    throw
} finally {
    if ($script:Held) {$script:Lock.ReleaseMutex()}
    if ($null -ne $script:Lock) {$script:Lock.Dispose()}
}
