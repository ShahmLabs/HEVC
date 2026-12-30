<#
.SYNOPSIS
Commit a validated episode or a staged torrent member.
.DESCRIPTION
Verify the original and encoded files before changing the library.
.EXAMPLE
Get-Help .\Invoke-HEVCCommit.ps1 -Full
.NOTES
Name: Invoke-HEVCCommit.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Operator invocation
Trigger: Operator invocation
Parameters: [ValidateSet('Preview','Commit','VerifyMember','RetireMember','SelfTest','Install')][string]$Mode='Preview', [int]$EpisodeFileId=0, [switch]$AllowCommit
    StandaloneId selects an approved, single-link Sonarr file for preview, commit, verification or retirement.
    MemberKey defaults to unset. Use a hash/index instead of EpisodeFileId for a staged member. VerifyMember and RetireMember are read-only unless AllowCommit is set.
Dependencies: PowerShell 7, Sonarr, ffprobe. Member commits also use Radarr, Get-MediaQueue.ps1 and Export-HEVCRemux.ps1.
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Verify the original and encoded files before changing the library.
Outputs: Commit a validated episode replacement.
Logging: Calling process output and errors
ExitCodes: 0 on success, nonzero on failure. 75 means member metadata is still refreshing. A maintenance deferral may return without processing.
SideEffects: Commit may replace media and record rollback data. Authorized member commits and verification can request an ARR rescan. Authorized verification clears proven staging copies and retains evidence under rollback. Authorized retirement removes the verified rollback link after 72 hours.
Recovery: Use the matching rollback record and original media.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Preview','Commit','VerifyMember','RetireMember','SelfTest','Install')][string]$Mode='Preview',
    [int]$EpisodeFileId=0,
    [ValidatePattern('\A[0-9a-fA-F]{40}/(0|[1-9][0-9]*)\z')][string]$MemberKey,
    [switch]$AllowCommit,
    [ValidateRange(1,2147483647)][int]$StandaloneId
)
if($StandaloneId -and ($EpisodeFileId -or $MemberKey -or $Mode -notin 'Preview','Commit','VerifyMember','RetireMember')){throw 'Invalid standalone mode'}
$ErrorActionPreference='Stop'
if($MemberKey -and ($EpisodeFileId -ne 0 -or $Mode -notin 'Preview','Commit','VerifyMember','RetireMember')){throw 'MemberKey requires a member mode without EpisodeFileId'}
$ProgressPreference='SilentlyContinue'
$StageRoot='F:\Media\HEVC\Staging'
$RollbackRoot='F:\Media\HEVC\Rollback\Automated-HEVC'
$SonarrBase='http://127.0.0.1:8989/api/v3'
$SonarrConfig='D:\Docker\Volumes\sonarr\config.xml'
$Root='D:\Services\HEVC\Workers'
. (Join-Path $PSScriptRoot 'HEVCRollbackPolicy.ps1')

if($Mode -in 'VerifyMember','RetireMember' -and !$MemberKey -and !$StandaloneId){throw 'Member verification or retirement requires MemberKey'}
if($Mode -in @('Preview','Commit','VerifyMember','RetireMember')) {
    $containmentModule=Join-Path $Root 'Set-HEVCProcessContainment.ps1'
    if(-not (Test-Path -LiteralPath $containmentModule -PathType Leaf)){throw 'HEVC process-containment module missing. Refusing to launch ffprobe.'}
    . $containmentModule
    Initialize-HEVCProcessContainment -Role GuardedCommit -ScriptPath $PSCommandPath | Out-Null
}
$mutex=[Threading.Mutex]::new($false,'Local\MediaHEVCValidationWorker')
$held=$false
function Assert([bool]$Test,[string]$Message) { if (-not $Test) { throw $Message } }
function Hash([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant() }
function LocalPath([string]$Path) {
    if ($Path -match '^/data/(?<rel>.+)$') { return 'F:\Media\' + ($Matches.rel -replace '/','\') }
    if ($Path -match '^F:[\\/]Media[\\/]') { return ($Path -replace '/','\') }
    throw "Unexpected Sonarr path: $Path"
}
function Hardlinks([string]$Path) {
    Get-HEVCHardlinks $Path | ForEach-Object { 'F:' + $_ }
}
function Probe([string]$Path) {
    $json=@(& ffprobe -v error -show_streams -show_chapters -show_format -of json -i $Path 2>&1)
    Assert ($LASTEXITCODE -eq 0) "ffprobe failed for $Path"
    return ($json -join "`n" | ConvertFrom-Json -Depth 40)
}
. (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')
function Get-CopiedStreamHashes([string]$Path) {
    # Include codec extradata (subtitle headers and fonts) as well as packet payloads.
    $lines=@(& ffmpeg -nostdin -v error -i $Path -map 0 -map '-0:V' -c copy -f streamhash -hash sha256 -)
    Assert ($LASTEXITCODE -eq 0 -and @($lines -match '^\d+,').Count -gt 0) 'Could not verify retained streams'
    return ($lines -join "`n")
}
function Assert-CopiedStreams([string]$Original,[string]$Encoded) {
    Assert ((Get-CopiedStreamHashes $Original) -ceq (Get-CopiedStreamHashes $Encoded)) 'Retained stream content changed'
}

function StreamsMatch($Old,$New,[switch]$Standalone) {
    $a=@(Get-HEVCStreams $Old -ForComparison:$Standalone); $b=@($New.streams)
    Assert ($a.Count -eq $b.Count) "Stream counts differ: $($a.Count) vs $($b.Count)"
    for($i=0;$i -lt $a.Count;$i++) {
        Assert ([string]$a[$i].codec_type -ceq [string]$b[$i].codec_type) "Stream type differs: $i"
        if ($a[$i].codec_type -eq 'video') {
            Assert ([string]$b[$i].codec_name -eq 'hevc') "Encoded video isn't HEVC"
            Assert ([int]$a[$i].width -eq [int]$b[$i].width -and [int]$a[$i].height -eq [int]$b[$i].height) 'Resolution changed'
        } else {
            Assert ([string]$a[$i].codec_name -ceq [string]$b[$i].codec_name) "Codec differs: $i"
        }
        foreach($t in @('language','title','filename','mimetype')) {
            Assert ([string]$a[$i].tags.$t -ceq [string]$b[$i].tags.$t) "Tag $t differs: $i"
        }
        if ($a[$i].codec_type -eq 'attachment') {
            Assert ([int64]$a[$i].extradata_size -eq [int64]$b[$i].extradata_size) "Attachment length differs: $i"
        }
    }
    Assert (@($Old.chapters).Count -eq @($New.chapters).Count) 'Chapter count differs'
    $durationA=[double]::Parse([string]$Old.format.duration,[Globalization.CultureInfo]::InvariantCulture)
    $durationB=[double]::Parse([string]$New.format.duration,[Globalization.CultureInfo]::InvariantCulture)
    Assert ([math]::Abs($durationA-$durationB) -le 2) 'Duration differs by >2s'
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

function GetSonarr([int]$Id) {
    Assert (Test-Path -LiteralPath $SonarrConfig -PathType Leaf) 'Sonarr config missing'
    [xml]$cfg=Get-Content -LiteralPath $SonarrConfig -Raw
    Assert (-not [string]::IsNullOrWhiteSpace([string]$cfg.Config.ApiKey)) 'Sonarr API key missing'
    $headers=@{'X-Api-Key'=[string]$cfg.Config.ApiKey}
    $record=Invoke-HEVCSonarrRead -Uri "$SonarrBase/episodefile/$Id" -Headers $headers
    Assert ([int]$record.id -eq $Id) 'Sonarr episode file ID changed'
    return @{File=$record;Headers=$headers}
}
function Preflight([int]$Id) {
    Assert ($Id -gt 0) 'EpisodeFileId required'
    $stage=Join-Path (Join-Path $StageRoot ([string]$Id)) 'Result.json'
    Assert (Test-Path -LiteralPath $stage -PathType Leaf) "Missing validation manifest: $stage"
    $s=Get-Content -LiteralPath $stage -Raw | Convert-HEVCRecordPath | ConvertFrom-Json -Depth 30
    Assert ([int]$s.EpisodeFileId -eq $Id) 'Manifest episode ID mismatch'
    Assert ([string]$s.Status -eq 'VALIDATED_STAGED_ONLY') 'Staged file not fully validated'
    Assert ([double]$s.VMAF -ge 95) 'Insufficient full-length VMAF'
    Assert ([double]$s.SavingsPct -ge 10) 'Insufficient savings'
    Assert ([string]$s.SourceSHA256 -match '^[a-fA-F0-9]{64}$') 'Missing Step 2 source fingerprint'
    Assert ([string]$s.OriginalSHA256 -match '^[a-fA-F0-9]{64}$') 'Missing original SHA256'
    Assert ([string]$s.EncodedSHA256 -match '^[a-fA-F0-9]{64}$') 'Missing encoded SHA256'
    Assert ([string]$s.SourceSHA256 -eq [string]$s.OriginalSHA256) 'Original SHA256 mismatch'
    Assert ([string]$s.HistoryKey -and [string]$s.HistoryKey -match '^[0-9]+\|') 'Missing processing history identity'
    Assert ([string]$s.EncodedFile -and [string]$s.Original) 'Manifest missing file paths'
    $library=[IO.Path]::GetFullPath([string]$s.Original)
    $encoded=[IO.Path]::GetFullPath([string]$s.EncodedFile)
    $download=[IO.Path]::GetFullPath([string]$s.TorrentDownload)
    Assert ($library.StartsWith('F:\Media\Final\TV Shows\',[StringComparison]::OrdinalIgnoreCase)) 'Library path outside TV Shows'
    Assert ($encoded.StartsWith((Join-Path $StageRoot ([string]$Id))+'\',[StringComparison]::OrdinalIgnoreCase)) 'Staged path outside this episode folder'
    Assert ($download.StartsWith('F:\Media\Torrenting\Seerr\Complete\sonarr\',[StringComparison]::OrdinalIgnoreCase)) 'Download outside Sonarr download root'
    foreach($p in @($library,$encoded,$download)) {
        Assert (Test-Path -LiteralPath $p -PathType Leaf) "File missing: $p"
        Assert (-not ((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint)) "Reparse point refused: $p"
    }
    Assert ((Hash $library) -eq ([string]$s.OriginalSHA256).ToUpperInvariant()) 'Original library changed since encoding'
    Assert ((Hash $download) -eq ([string]$s.OriginalSHA256).ToUpperInvariant()) 'Torrent download changed'
    Assert ((Hash $encoded) -eq ([string]$s.EncodedSHA256).ToUpperInvariant()) 'Staged output changed'
    $links=@(Hardlinks $library)
    Assert ($links.Count -eq 2) "Unexpected original hardlink count $($links.Count)"
    Assert (@($links | Where-Object { $_ -ieq $library }).Count -eq 1) 'Library hardlink missing'
    Assert (@($links | Where-Object { $_ -ieq $download }).Count -eq 1) 'Torrent hardlink missing'
    Assert ((Get-Item -LiteralPath $library).Length -gt (Get-Item -LiteralPath $encoded).Length) 'Encoded file not smaller'
    $originalBytes=[decimal](Get-Item -LiteralPath $library).Length
    $calc=100 * (($originalBytes - (Get-Item -LiteralPath $encoded).Length) / $originalBytes)
    Assert ($calc -ge 10) 'Actual savings less than 10%'
    StreamsMatch (Probe $library) (Probe $encoded)
    Assert-CopiedStreams $library $encoded
    $sonarr=GetSonarr $Id
    Assert ((LocalPath ([string]$sonarr.File.path)) -ieq $library) 'Sonarr episode file path mismatch'
    Assert ([int64]$sonarr.File.size -eq (Get-Item -LiteralPath $library).Length) 'Sonarr episode size mismatch'
    $journal=Join-Path 'D:\Services\HEVC' 'State\ProcessingHistory.jsonl'
    Assert (Test-Path -LiteralPath $journal -PathType Leaf) 'Processing history missing'
    $events=@(Get-Content -LiteralPath $journal -ErrorAction Stop | Where-Object { $_.Trim() })
    $latest=$null
    foreach($line in $events) {
        try {$r=$line | Convert-HEVCRecordPath | ConvertFrom-Json -ErrorAction Stop} catch {throw 'Corrupt processing history, commit refused'}
        if ([string]$r.Key -eq [string]$s.HistoryKey) {$latest=$r}
    }
    Assert ($null -ne $latest -and [string]$latest.Status -eq 'VALIDATED_STAGED_ONLY') 'Latest history state is not validated'
    Assert (([string]$latest.SourceSHA256) -eq ([string]$s.OriginalSHA256)) 'History hash disagrees with manifest'
    return [pscustomobject]@{ Id=$Id; Stage=$stage; Manifest=$s; Library=$library; Encoded=$encoded; Download=$download; OriginalHash=([string]$s.OriginalSHA256).ToUpperInvariant(); EncodedHash=([string]$s.EncodedSHA256).ToUpperInvariant(); Savings=[math]::Round($calc,2); Sonarr=$sonarr; Journal=$journal }
}
function WriteReceipt([string]$Path,[object]$Data) {
    $json=$Data | ConvertTo-Json -Depth 15
    $temp="$Path.tmp-$([guid]::NewGuid().ToString('N'))"
    try {
        $bytes=[Text.UTF8Encoding]::new($false).GetBytes($json)
        $stream=[IO.FileStream]::new($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
        try {$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)} finally {$stream.Dispose()}
        [IO.File]::Move($temp,$Path,$true)
    } finally {if ([IO.File]::Exists($temp)) {[IO.File]::Delete($temp)}}
}
function ReplaceTransaction([string]$Library,[string]$Encoded,[string]$Backup,[string]$OriginalHash,[string]$EncodedHash,[string]$Torrent,[string]$Rejected,[string]$Incoming,[switch]$Standalone) {
    foreach($destination in $Incoming,$Backup,$Rejected) {
        Assert (!(Test-Path -LiteralPath $destination)) 'Replacement destination is already occupied'
    }
    $replaced=$false
    $copied=$false
    try {
        [IO.File]::Copy($Encoded,$Incoming,$false)
        $copied=$true
        Assert ((Hash $Incoming) -eq $EncodedHash) 'Incoming hash mismatch'
        Assert ((Hash $Library) -eq $OriginalHash) 'Source changed before commit'
        if($Standalone){
            Assert (!$Torrent -and @(Hardlinks $Library).Count -eq 1) 'Standalone file is shared'
        }else{Assert ((Hash $Torrent) -eq $OriginalHash) 'Torrent changed before commit'}
        [IO.File]::Replace($Incoming,$Library,$Backup,$true)
        $placedUtc=[datetime]::UtcNow.ToString('o')
        $replaced=$true
        Assert ((Hash $Library) -eq $EncodedHash) 'Library SHA256 mismatch after commit'
        Assert ((Hash $Backup) -eq $OriginalHash) 'Rollback backup SHA256 mismatch'
        if(!$Standalone){Assert ((Hash $Torrent) -eq $OriginalHash) 'Torrent SHA256 changed after commit'}
        return [pscustomobject]@{Status='COMMITTED';Backup=$Backup;PlacedUtc=$placedUtc}
    } catch {
        $problem=$_.Exception.Message
        # A replace can have succeeded even if a subsequent check failed.
        if (Test-Path -LiteralPath $Backup) {
            if ((Hash $Backup) -eq $OriginalHash -and (Test-Path -LiteralPath $Library)) {
                try {
                    $actual=Hash $Library
                    Assert ($actual -in $OriginalHash,$EncodedHash) 'Library changed externally during replacement'
                    if ($actual -ne $OriginalHash) {
                        [IO.File]::Replace($Backup,$Library,$Rejected,$true)
                    }
                    Assert ((Hash $Library) -eq $OriginalHash) 'Rollback could not restore original hash'
                    if(!$Standalone){Assert ((Hash $Torrent) -eq $OriginalHash) 'Torrent changed during rollback'}
                    throw "COMMIT FAILED, ROLLBACK VERIFIED: $problem"
                } catch {
                    if ($_.Exception.Message -like 'COMMIT FAILED, ROLLBACK VERIFIED:*') {throw}
                    throw "CRITICAL: Commit failed and rollback unverified. $problem. $($_.Exception.Message)"
                }
            }
        }
        if ($replaced) {throw "CRITICAL: Commit may have changed library and rollback backup is unavailable. $problem"}
        throw "Commit aborted before replacement: $problem"
    } finally {
        if($copied -and (Test-Path -LiteralPath $Incoming)) {Remove-Item -LiteralPath $Incoming -Force -ErrorAction SilentlyContinue}
    }
}
function Read-MemberGroup([string]$TorrentHash) {
    & (Join-Path $PSScriptRoot 'Get-MediaQueue.ps1') -CheckLibrary -InspectStreams | ConvertFrom-Csv |
        Where-Object Hash -eq $TorrentHash | Sort-Object { [int]$_.Index }
}

function Assert-MemberGroup($Manifest,$Current,[string]$Key) {
    $fields='MemberKey','Hash','Index','Category','ArrOwnerId','ArrFileId','SeerrExternalId','Library','Download',
        'Bytes','MemberAction','VideoCodec','ExcludedTracks','QBitState','TorrentDecision','OwnershipHold'
    Assert ($Manifest.Status -ceq 'STAGED_ONLY' -and $Manifest.Member.MemberKey -eq $Key) 'Wrong member stage or state'
    Assert ($Current.Count -gt 0 -and $Current.Count -eq $Manifest.Group.Count) 'Torrent membership changed'
    Assert (!(Compare-Object $Manifest.Group $Current -Property $fields -CaseSensitive)) 'Media group changed after staging'
    foreach ($item in $Current) {
        Assert ($item.TorrentDecision -eq 'Inspect codecs' -and $item.QBitState -eq 'stoppedUP' -and
            ($item.LinkCount -eq '2' -or ($item.MemberAction -eq 'Verified' -and $item.LinkCount -eq '1')) -and
            !$item.OwnershipHold -and $item.Category -in 'radarr','sonarr' -and
            [long]$item.ArrFileId -gt 0 -and [long]$item.ArrOwnerId -gt 0 -and [long]$item.SeerrExternalId -gt 0) 'Group requires review'
    }
    $selected=@($Current | Where-Object MemberKey -eq $Key)
    Assert ($selected.Count -eq 1 -and !(Compare-Object @($Manifest.Member) $selected -Property $fields -CaseSensitive)) 'Member identity changed'
    return $selected[0]
}

function Test-MemberOutput($Manifest,$Row,[string]$Work) {
    $source=$Row.Library
    $before=Probe $source
    $removed=$before.streams.Count-@(Get-HEVCStreams $before).Count
    Assert ($removed -eq [int]$Row.ExcludedTracks) 'Source stream policy changed'
    $action=if($removed){'Use remux'}else{'Keep original'}
    if($Row.MemberAction -eq 'Encode candidate'){
        $encoding=$Manifest.Encoding
        if($encoding.Status -ceq 'VALIDATED_STAGED_ONLY'){
            $action='Use encode'
        }else{
            Assert (Test-HEVCRejection $encoding) 'Original has no verified rejection'
        }
    }else{
        Assert ($Row.MemberAction -in 'Remux candidate','Keep original') 'Unexpected member action'
    }
    Assert ($action -ceq $Manifest.Action) 'Stage action disagrees with stream or quality evidence'
    $expected=switch($action){
        'Use encode' {Join-Path $Work 'validated.hevc.mkv'}
        'Use remux' {Join-Path $Work 'Filtered\Remux.mkv'}
        'Keep original' {$source}
    }
    Assert ($expected -ieq $Manifest.Output) 'Unexpected member output path'
    if($action -eq 'Keep original'){
        Assert ($Manifest.SourceSHA256 -eq $Manifest.OutputSHA256) 'Original identity changed'
        return
    }
    RP-Safe $expected $Work
    Assert (@(Hardlinks $expected).Count -eq 1) 'Staged output is shared'
    $bytes=(Get-Item -LiteralPath $expected).Length
    Assert ($bytes -gt 0 -and (Hash $expected) -eq $Manifest.OutputSHA256) 'Staged output changed'
    if($action -eq 'Use encode'){
        Assert ($encoding.OriginalSHA256 -eq $Manifest.SourceSHA256 -and $encoding.EncodedSHA256 -eq $Manifest.OutputSHA256 -and
            $encoding.EncodedBytes -eq $bytes -and $encoding.EncodedFile -ieq $expected) 'Encoding proof mismatch'
        Assert ($encoding.MatchedFrames -gt 0 -and $encoding.ValidationMethod -ceq 'frame-index-aligned-full-video' -and
            [double]::IsFinite([double]$encoding.VMAF) -and [double]$encoding.VMAF -ge 95 -and [double]$encoding.VMAF -le 100 -and
            [decimal]$bytes -le 0.90d * [decimal]$Row.Bytes) 'Member quality gate failed'
        StreamsMatch $before (Probe $expected)
        Assert-CopiedStreams $source $expected
    }else{
        $check=& (Join-Path $PSScriptRoot 'Export-HEVCRemux.ps1') -Source $source -Directory (Split-Path -Parent $expected) -VerifyOnly
        Assert ($check.Removed -eq $removed -and $check.Path -ieq $expected) 'Remux evidence mismatch'
    }
    Assert (@(Get-HEVCMissingTracks $before (Probe $expected)).Count -eq 0) 'Protected tracks missing'
}

function Invoke-StandaloneCommit([int]$Id) {
    Assert ($Mode -eq 'Preview' -or $AllowCommit.IsPresent) 'Standalone operation requires authorization'
    $dir=Join-Path $StandaloneRoot $Id
    $stage=Join-Path $dir 'Encoding.json'
    $path=Join-Path $dir 'Commit.json'
    $backup=Join-Path $dir 'Original.mkv'
    $output=Join-Path $dir 'validated.hevc.mkv'
    RP-Safe $stage 'F:\Media\HEVC'
    $stageHash=Hash $stage
    $m=RP-Json $stage
    $row=Get-StandaloneEpisode $Id
    $library=$row.Library
    Assert ($m.Status -ceq 'VALIDATED_STAGED_ONLY' -and $m.Source -ieq $library -and
        $m.OriginalSHA256 -ceq $row.SourceSHA256 -and $m.EncodedFile -ieq $output -and
        $m.ValidationMethod -ceq 'frame-index-aligned-full-video' -and $m.MatchedFrames -gt 0 -and
        [double]$m.VMAF -ge 95 -and [double]$m.VMAF -le 100) 'Standalone validation missing or changed'
    if($Mode -in 'VerifyMember','RetireMember'){
        RP-Safe $path $dir
        $receiptHash=Hash $path
        $r=RP-Json $path
        Assert ($r.Status -in 'LIBRARY_VERIFIED','AWAITING_LIBRARY_VERIFICATION' -and
            $r.StageSHA256 -ceq $stageHash -and $r.OutputHash -ceq $m.EncodedSHA256 -and
            $r.OriginalHash -ceq $row.SourceSHA256 -and $r.Backup -ieq $backup -and
            $r.Member.ArrOwnerId -eq $row.ArrOwnerId -and $r.Member.Library -ieq $library -and
            $r.Member.JellyfinId -eq $row.JellyfinId -and $row.JellyfinCodec -eq 'hevc' -and
            (Hash $library) -ceq $r.OutputHash -and $r.PlacedUtc) 'Standalone replacement not verified in library'
        if($r.Retirement -and $r.Retirement.State -eq 'CONFIRMED' -and !(Test-Path -LiteralPath $backup)){return}
        RP-Safe $backup $dir
        Assert (@(Hardlinks $backup).Count -eq 1 -and (Hash $backup) -ceq $r.OriginalHash -and
            (Hash $path) -ceq $receiptHash -and !$r.Retirement) 'Standalone backup or receipt changed'
        if($r.Status -eq 'AWAITING_LIBRARY_VERIFICATION'){
            $r.Status='LIBRARY_VERIFIED'
            $r | Add-Member -NotePropertyName LibraryVerifiedUtc -NotePropertyValue ([datetime]::UtcNow.ToString('o'))
            WriteReceipt $path $r
        }
        if($Mode -eq 'VerifyMember'){return}
        Assert (Test-MemberExpiry $r ([datetimeoffset]::UtcNow)) 'Standalone backup is not due'
        Assert-CopiedStreams $backup $library
        Assert ((Hash $library) -ceq $r.OutputHash -and (Hash $backup) -ceq $r.OriginalHash) 'Files changed before expiry'
        Assert (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
        $r | Add-Member -NotePropertyName Retirement -NotePropertyValue ([ordered]@{State='PREPARED'})
        WriteReceipt $path $r
        [IO.File]::Delete($backup)
        $r.Retirement.State='CONFIRMED'
        $r.Retirement.ConfirmedUtc=[datetime]::UtcNow.ToString('o')
        WriteReceipt $path $r
        return
    }
    RP-Safe $output $dir
    Assert (!(Test-Path -LiteralPath $path) -and $row.JellyfinCodec -ne 'hevc' -and
        @(Hardlinks $output).Count -eq 1 -and (Hash $library) -ceq $row.SourceSHA256 -and
        (Hash $output) -ceq $m.EncodedSHA256 -and (Get-Item -LiteralPath $output).Length -eq $m.EncodedBytes -and
        $m.EncodedBytes -gt 0 -and [decimal]$m.EncodedBytes -le 0.90d*[decimal]$row.Bytes) 'Standalone preflight failed'
    StreamsMatch (Probe $library) (Probe $output) -Standalone
    Assert-CopiedStreams $library $output
    Assert ((RP-Bytes)+[long]$row.Bytes+1MB -le 15GB -and (Get-PSDrive F).Free -gt ($m.EncodedBytes+1GB)) 'Insufficient rollback reserve'
    if($Mode -eq 'Preview'){return}
    Assert ((Hash $stage) -ceq $stageHash -and !(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Stage changed or maintenance requested'
    $r=[ordered]@{Status='PREPARED';Member=$row;StageSHA256=$stageHash;Action='Use encode';Backup=$backup;
        OriginalHash=$row.SourceSHA256;OutputHash=$m.EncodedSHA256;TimeUtc=[datetime]::UtcNow.ToString('o')}
    WriteReceipt $path $r
    $result=ReplaceTransaction $library $output $backup $r.OriginalHash $r.OutputHash '' (Join-Path $dir 'Rejected.mkv') (Join-Path $dir 'Incoming.mkv') -Standalone
    $r.PlacedUtc=$result.PlacedUtc
    $r.Status='AWAITING_LIBRARY_VERIFICATION'
    WriteReceipt $path $r
    Register-HEVCExpiry "local-$Id" $r.PlacedUtc
    Assert ((Hash $output) -ceq $r.OutputHash -and (Hash $library) -ceq $r.OutputHash) 'Standalone output changed'
    [IO.File]::Delete($output)
    Request-MemberScan (RP-Json $path) $path (Hash $path)
}

function Invoke-MemberCommit([string]$Key) {
    $torrentHash,$index=$Key.ToLowerInvariant().Split('/')
    $relative="Members\$torrentHash\$index"
    $work=Join-Path $StageRoot $relative
    $manifestPath=Join-Path $work 'Member.json'
    RP-Safe $manifestPath $StageRoot
    $stageHash=Hash $manifestPath
    $m=RP-Json $manifestPath
    $row=Assert-MemberGroup $m @(Read-MemberGroup $torrentHash) $Key
    $library=$row.Library
    $torrent=$row.Download
    $base=Split-Path -Parent $StageRoot
    $rollback=Join-Path $base 'Rollback'
    $dir=Join-Path $rollback $relative
    Assert (!(Test-Path -LiteralPath $dir)) 'Existing member transaction requires reconciliation'
    RP-Safe $library 'F:\Media'
    RP-Safe $torrent 'F:\Media'
    $links=@(Hardlinks $library)
    Assert ($library -ine $torrent -and $links.Count -eq 2 -and $links -contains $library -and $links -contains $torrent) 'Original link pair changed'
    Assert ((Hash $library) -eq $m.SourceSHA256 -and (Get-Item -LiteralPath $library).Length -eq [long]$row.Bytes) 'Original changed'
    Test-MemberOutput $m $row $work
    $replace=$m.Action -ne 'Keep original'
    if($replace){
        $size=(Get-Item -LiteralPath $m.Output).Length
        Assert (((RP-Bytes)+[long]$row.Bytes+$size+1MB) -le 15GB) 'Insufficient rollback reserve'
        Assert ((Get-PSDrive F).Free -gt ($size+1GB)) 'Insufficient replacement space'
    }
    if($Mode -eq 'Preview'){Write-Host "Member preflight passed: $Key ($($m.Action))";return}
    Assert ($Mode -eq 'Commit' -and $AllowCommit.IsPresent) 'Member replacement requires Commit and AllowCommit'
    $null=Assert-MemberGroup $m @(Read-MemberGroup $torrentHash) $Key
    Assert ((Hash $manifestPath) -eq $stageHash) 'Member receipt changed'
    Assert (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
    foreach($part in 'Rollback','Rollback\Members',"Rollback\Members\$torrentHash"){
        $folder=Join-Path $base $part
        if(Test-Path -LiteralPath $folder){RP-Safe $folder $base}
    }
    $null=New-Item -ItemType Directory -Path $dir -ErrorAction Stop
    $path=Join-Path $dir 'Commit.json'
    $backup=if($replace){Join-Path $dir 'Original.mkv'}
    $rejected=Join-Path $dir 'Rejected.mkv'
    $incoming=Join-Path (Split-Path -Parent $library) ('.hevc-incoming-'+[guid]::NewGuid().ToString('N')+'.mkv')
    $receipt=[ordered]@{Status='PREPARED';Member=$row;StageSHA256=$stageHash;Action=$m.Action;Backup=$backup;
        OriginalHash=$m.SourceSHA256;OutputHash=$m.OutputSHA256;TimeUtc=[datetime]::UtcNow.ToString('o')}
    WriteReceipt $path $receipt
    try {
        if($replace){
            $result=ReplaceTransaction $library $m.Output $backup $m.SourceSHA256 $m.OutputSHA256 $torrent $rejected $incoming
            $receipt.PlacedUtc=$result.PlacedUtc
        }else{
            Assert ((Hash $library) -eq $m.SourceSHA256 -and (Hash $torrent) -eq $m.SourceSHA256) 'Original changed before retention'
        }
        $receipt.Status='AWAITING_LIBRARY_VERIFICATION'
        WriteReceipt $path $receipt
    }catch{
        $receipt.Status='REVIEW_REQUIRED'
        $receipt.Error=$_.Exception.Message
        WriteReceipt $path $receipt
        throw
    }
    Write-Host "Member pending library verification. Torrent retained: $path"
    if($replace){
        Register-HEVCExpiry $Key $receipt.PlacedUtc
        $receiptHash=Hash $path
        $pending=RP-Json $path
        Assert ($pending.StageSHA256 -eq $stageHash -and $pending.Member.MemberKey -eq $Key -and
            $pending.OutputHash -eq $m.OutputSHA256) 'Pending transaction changed before rescan'
        Request-MemberScan $pending $path $receiptHash
    }
}

function Get-MemberScanTarget($Row,$File,$Owner) {
    Assert ([int]$Row.ArrFileId -gt 0 -and [int]$Row.ArrOwnerId -gt 0 -and
        [int]$File.id -eq [int]$Row.ArrFileId -and [int]$Owner.id -eq [int]$Row.ArrOwnerId -and
        $Owner.hasFile -eq $true -and (LocalPath $File.path) -ieq $Row.Library) 'ARR file or owner changed before rescan'
    if($Row.Category -eq 'sonarr'){
        Assert ([int]$Owner.episodeFileId -eq [int]$File.id -and [int]$File.seriesId -gt 0 -and
            [int]$File.seriesId -eq [int]$Owner.seriesId) 'Sonarr episode or series changed'
        return @{name='RescanSeries';seriesId=[int]$File.seriesId}
    }
    Assert ($Row.Category -eq 'radarr' -and [int]$Owner.movieFileId -eq [int]$File.id -and
        [int]$File.movieId -eq [int]$Owner.id -and [int]$Owner.tmdbId -eq [int]$Row.SeerrExternalId) 'Radarr movie changed'
    return @{name='RescanMovie';movieId=[int]$Owner.id}
}

function Request-MemberScan($Receipt,[string]$Path,[string]$ReceiptHash) {
    if($Receipt.Status -ne 'AWAITING_LIBRARY_VERIFICATION' -or $Receipt.Action -eq 'Keep original' -or
        $Receipt.PSObject.Properties['Rescan']){return}
    Assert ($AllowCommit.IsPresent -and $Mode -in 'Commit','VerifyMember') 'Rescan requires commit authorization'
    $row=$Receipt.Member
    if($row.Category -eq 'sonarr'){
        $base=$SonarrBase
        $config=$SonarrConfig
        $fileType='episodefile'
        $ownerType='episode'
    }else{
        Assert ($row.Category -eq 'radarr') 'Unsupported rescan category'
        $base='http://127.0.0.1:7878/api/v3'
        $config='D:\Docker\Volumes\radarr\config.xml'
        $fileType='moviefile'
        $ownerType='movie'
    }
    [xml]$cfg=Get-Content -LiteralPath $config -Raw
    Assert (![string]::IsNullOrWhiteSpace($cfg.Config.ApiKey)) 'ARR credential unavailable'
    $options=@{Headers=@{'X-Api-Key'=[string]$cfg.Config.ApiKey};TimeoutSec=15;MaximumRedirection=0;ErrorAction='Stop'}
    $file=Invoke-RestMethod @options -Method Get -Uri "$base/$fileType/$([int]$row.ArrFileId)"
    $owner=Invoke-RestMethod @options -Method Get -Uri "$base/$ownerType/$([int]$row.ArrOwnerId)"
    $target=Get-MemberScanTarget $row $file $owner
    $commands=Invoke-RestMethod @options -Method Get -Uri "$base/command"
    foreach($command in $commands){
        if($command.status -in 'queued','started','running' -and
            $command.name -in 'RescanSeries','RefreshSeries','RescanMovie','RefreshMovie'){
            Write-Host 'ARR scan already in progress. Leave verification pending.'
            return
        }
    }
    Assert (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
    Assert ((Hash $Path) -eq $ReceiptHash) 'Receipt changed before rescan'
    # Record intent first. A timeout after submission must never duplicate the POST.
    $scan=[ordered]@{Target=$target;RequestedUtc=[datetime]::UtcNow.ToString('o');CommandId=$null}
    $Receipt | Add-Member -NotePropertyName Rescan -NotePropertyValue $scan
    WriteReceipt $Path $Receipt
    $response=Invoke-RestMethod @options -Method Post -Uri "$base/command" -ContentType 'application/json' -Body ($target|ConvertTo-Json -Compress)
    Assert ([long]$response.id -gt 0 -and $response.name -eq $target.name) 'Unconfirmed ARR rescan. Check command history.'
    $scan.CommandId=[long]$response.id
    WriteReceipt $Path $Receipt
    Write-Host "Requested $($target.name), command $($response.id). Library verification remains pending."
}

function Complete-MemberStage($Receipt,$Stage,[string]$StagePath,[string]$ReceiptPath) {
    $work=Split-Path -Parent $StagePath
    $destination=Join-Path (Split-Path -Parent $ReceiptPath) 'Stage'
    if($work -ieq $destination){return}
    Assert ($Receipt.Status -eq 'LIBRARY_VERIFIED' -and $Receipt.LibraryVerifiedUtc -and
        $Receipt.StageSHA256 -eq (Hash $StagePath)) 'Unverified member stage'
    Assert (!(Test-Path -LiteralPath $destination)) 'Member archive already exists'
    Assert (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
    $outputs=@{}
    if($Receipt.Action -eq 'Use remux'){$outputs['Filtered\Remux.mkv']=$Receipt.OutputHash}
    if($Receipt.Action -eq 'Use encode'){$outputs['validated.hevc.mkv']=$Receipt.OutputHash}
    if($Stage.PSObject.Properties['Encoding'] -and $Stage.Encoding.Status -eq 'FAILED_REVIEW_REQUIRED'){
        Assert (Test-HEVCRejection $Stage.Encoding) 'Unexpected failed encode'
        $outputs['validated.hevc.mkv']=$Stage.Encoding.RejectedSHA256
    }
    $remove=@()
    foreach($file in Get-ChildItem -LiteralPath $work -Force -Recurse -ErrorAction Stop){
        RP-Safe $file.FullName $work
        $name=[IO.Path]::GetRelativePath($work,$file.FullName)
        if($file.PSIsContainer){Assert ($name -eq 'Filtered') 'Unknown stage directory';continue}
        if($name -in 'Member.json','Encode.log','Audio-Decode.log','VMAF.log','vmaf.json'){continue}
        Assert ($outputs.ContainsKey($name) -and $outputs[$name] -match '^[a-f0-9]{64}$' -and
            @(Hardlinks $file.FullName).Count -eq 1 -and (Hash $file.FullName) -eq $outputs[$name]) 'Unknown or changed stage output'
        $remove+=$file.FullName
    }
    $saved=RP-Json $ReceiptPath
    Assert ($saved.Status -eq 'LIBRARY_VERIFIED' -and $saved.StageSHA256 -eq $Receipt.StageSHA256 -and
        $saved.OutputHash -eq $Receipt.OutputHash -and (Hash $StagePath) -eq $Receipt.StageSHA256) 'Stage verification changed'
    Assert (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
    foreach($file in $remove){[IO.File]::Delete($file)}
    [IO.Directory]::Move($work,$destination)
    $parent=Split-Path -Parent $work
    if(!(Get-ChildItem -LiteralPath $parent -Force)){[IO.Directory]::Delete($parent,$false)}
}

function Confirm-MemberLibrary([string]$Key) {
    $torrentHash,$index=$Key.ToLowerInvariant().Split('/')
    $relative="Members\$torrentHash\$index"
    $stagePath=Join-Path $StageRoot "$relative\Member.json"
    $rollback=Join-Path (Split-Path -Parent $StageRoot) 'Rollback'
    $path=Join-Path $rollback "$relative\Commit.json"
    RP-Safe $path $rollback
    if(Test-Path -LiteralPath $stagePath){
        RP-Safe $stagePath $StageRoot
    }else{
        $stagePath=Join-Path $rollback "$relative\Stage\Member.json"
        RP-Safe $stagePath $rollback
    }
    $receiptHash=Hash $path
    $receipt=RP-Json $path
    if($Mode -eq 'RetireMember'){
        Assert (Test-MemberExpiry $receipt ([datetimeoffset]::UtcNow)) 'Member rollback is not due'
        Assert ($stagePath -ieq (Join-Path $rollback "$relative\Stage\Member.json")) 'Staging not yet released'
    }
    $stage=RP-Json $stagePath
    Assert ($receipt.Status -in 'AWAITING_LIBRARY_VERIFICATION','LIBRARY_VERIFIED') 'Member transaction requires review'
    Assert ($receipt.StageSHA256 -eq (Hash $stagePath) -and $stage.Status -ceq 'STAGED_ONLY' -and
        $stage.Member.MemberKey -eq $Key -and $receipt.Action -ceq $stage.Action -and
        $receipt.OriginalHash -eq $stage.SourceSHA256 -and $receipt.OutputHash -eq $stage.OutputSHA256) 'Stage and receipt disagree'
    $fields='MemberKey','Hash','Index','Category','ArrOwnerId','ArrFileId','SeerrExternalId','Download','Library','Bytes'
    Assert (!(Compare-Object @($stage.Member) @($receipt.Member) -Property $fields -CaseSensitive)) 'Receipt identity mismatch'
    $current=@(& (Join-Path $PSScriptRoot 'Get-MediaQueue.ps1') -CheckLibrary | ConvertFrom-Csv | Where-Object Hash -eq $torrentHash)
    Assert ($current.Count -eq $stage.Group.Count -and !(Compare-Object $current $stage.Group -Property $fields -CaseSensitive)) 'Torrent membership or ARR ownership changed'
    $matched=@($current | Where-Object MemberKey -eq $Key)
    Assert ($matched.Count -eq 1) 'Member absent or ambiguous'
    $row=$matched[0]
    if($Mode -eq 'VerifyMember' -and $AllowCommit.IsPresent -and $receipt.Status -eq 'AWAITING_LIBRARY_VERIFICATION' -and
        $row.LibraryCheck -eq 'ARR file size mismatch' -and !$receipt.PSObject.Properties['Rescan']){
        RP-Safe $row.Library 'F:\Media'
        Assert ((Hash $row.Library) -eq $receipt.OutputHash) 'Changed output before deferred rescan'
        Request-MemberScan $receipt $path $receiptHash
    }
    if($Mode -eq 'VerifyMember' -and $AllowCommit.IsPresent -and $receipt.Status -eq 'AWAITING_LIBRARY_VERIFICATION' -and
        $row.LibraryCheck -in 'ARR file size mismatch','Jellyfin file metadata stale' -and
        $receipt.Action -ne 'Keep original' -and $row.QBitState -eq 'stoppedUP' -and $row.SharingComplete -eq '1'){
        $age=[datetimeoffset]::UtcNow - [datetimeoffset]$receipt.TimeUtc
        if($age.TotalMinutes -ge 0 -and $age.TotalMinutes -lt 30){
            Write-Host "Member metadata pending for $Key ($($row.LibraryCheck))"
            exit 75
        }
    }
    $archived=$row.TorrentDecision -eq 'Archive Confirmed'
    foreach($entry in $current){
        if($archived){
            Assert ($entry.TorrentDecision -eq 'Archive Confirmed' -and $entry.Evidence -eq 'Archived' -and
                $entry.MemberProgress -eq 'Verified' -and !$entry.OwnershipHold -and
                $entry.QBitState -in 'stoppedUP','stoppedDL','missingFiles' -and !(Test-Path -LiteralPath $entry.Download)) 'Archive changed'
            continue
        }
        Assert ($entry.SharingComplete -eq '1' -and $entry.QBitState -eq 'stoppedUP' -and !$entry.OwnershipHold -and
            $entry.LibraryCheck -in 'Matched','Matched by series, numbering and title' -and $entry.JellyfinId -and
            $entry.Evidence -in 'Current hard link','Distinct copy') 'Sharing, import, Seerr or Jellyfin check pending'
    }
    $library=$row.Library
    $torrent=$row.Download
    RP-Safe $library 'F:\Media'
    $original=$torrent
    if($archived){
        Assert ($receipt.Status -eq 'LIBRARY_VERIFIED' -and @(Hardlinks $library).Count -eq 1) 'Archived replacement is not independent'
        if($receipt.Action -eq 'Keep original'){
            $original=$library
        }elseif($receipt.PSObject.Properties['Retirement']){
            Assert ($receipt.Retirement.State -eq 'CONFIRMED' -and !(Test-Path -LiteralPath $receipt.Backup)) 'Rollback retirement incomplete'
            $original=$null
        }else{
            $backup=Join-Path $rollback "$relative\Original.mkv"
            RP-Safe $backup $rollback
            Assert ($receipt.Backup -ieq $backup -and @(Hardlinks $backup).Count -eq 1) 'Archived backup mismatch'
            $original=$backup
        }
    }else{
        RP-Safe $torrent 'F:\Media'
        $links=@(Hardlinks $torrent)
        if($receipt.PSObject.Properties['Retirement']){
            Assert ($receipt.Retirement.State -eq 'CONFIRMED' -and $receipt.Retirement.ConfirmedUtc -and
                $receipt.Action -in 'Use encode','Use remux' -and $row.MemberProgress -eq 'Verified' -and
                $row.Evidence -eq 'Distinct copy' -and $links.Count -eq 1 -and $links -contains $torrent -and
                @(Hardlinks $library).Count -eq 1 -and !(Test-Path -LiteralPath $receipt.Backup)) 'Invalid rollback retirement'
        }elseif($receipt.Action -eq 'Keep original'){
            Assert ($links.Count -eq 2 -and $links -contains $torrent -and $row.Evidence -eq 'Current hard link' -and $links -contains $library -and !$receipt.Backup) 'Original link missing'
        }else{
            $backup=Join-Path $rollback "$relative\Original.mkv"
            RP-Safe $backup $rollback
            Assert ($links.Count -eq 2 -and $links -contains $torrent -and $row.Evidence -eq 'Distinct copy' -and $backup -ieq $receipt.Backup -and $links -contains $backup -and
                @(Hardlinks $library).Count -eq 1) 'Replacement or rollback link mismatch'
        }
    }
    Assert ((!$original -or (Hash $original) -eq $receipt.OriginalHash) -and (Hash $library) -eq $receipt.OutputHash) 'Pending member content changed'
    $probe=Get-HEVCMediaProbe $library
    $videos=@($probe.streams | Where-Object {$_.codec_type -eq 'video' -and !$_.disposition.attached_pic})
    Assert ($videos.Count -eq 1 -and $videos[0].codec_name -eq $row.JellyfinCodec) 'Jellyfin codec mismatch'
    Assert (@(Get-HEVCStreams $probe).Count -eq $probe.streams.Count -and
        (!$original -or @(Get-HEVCMissingTracks (Get-HEVCMediaProbe $original) $probe).Count -eq 0)) 'Member language verification failed'
    if($receipt.Status -eq 'LIBRARY_VERIFIED'){
        Assert ($receipt.JellyfinId -eq $row.JellyfinId) 'Verified Jellyfin identity changed'
    }elseif($AllowCommit.IsPresent){
        Assert (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
        Assert ((Hash $path) -eq $receiptHash -and (Hash $stagePath) -eq $receipt.StageSHA256) 'Transaction changed during verification'
        $receipt.Status='LIBRARY_VERIFIED'
        $source=Get-Item -LiteralPath $torrent
        $output=Get-Item -LiteralPath $library
        $receipt | Add-Member -NotePropertyMembers @{
            LibraryVerifiedUtc=[datetime]::UtcNow.ToString('o');JellyfinId=$row.JellyfinId;LibraryCheck=$row.LibraryCheck
            SourceBytes=$source.Length;SourceTicks=$source.LastWriteTimeUtc.Ticks
            OutputBytes=$output.Length;OutputTicks=$output.LastWriteTimeUtc.Ticks
        }
        WriteReceipt $path $receipt
    }
    if($Mode -eq 'RetireMember'){
        Assert ($row.MemberProgress -eq 'Verified' -and $row.TorrentDecision -in 'Inspect codecs','Verified group','Archive Confirmed') 'Member group not ready for retirement'
        if(!$AllowCommit.IsPresent){Write-Host "Rollback eligible: $Key";return}
        Assert (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
        Assert ((Hash $path) -eq $receiptHash -and (Hash $stagePath) -eq $receipt.StageSHA256) 'Member receipt changed before retirement'
        if($archived){
            Assert (!(Test-Path -LiteralPath $torrent) -and @(Hardlinks $backup).Count -eq 1 -and
                (Hash $library) -eq $receipt.OutputHash -and (Hash $backup) -eq $receipt.OriginalHash) 'Archived media changed'
        }else{
            $links=@(Hardlinks $torrent)
            Assert ($links.Count -eq 2 -and $links -contains $torrent -and $links -contains $backup) 'Original link pair changed'
        }
        $retirement=[ordered]@{State='PREPARED';TimeUtc=[datetime]::UtcNow.ToString('o')}
        $receipt | Add-Member -NotePropertyName Retirement -NotePropertyValue $retirement
        WriteReceipt $path $receipt
        [IO.File]::Delete($backup)
        Assert (!(Test-Path -LiteralPath $backup) -and ($archived -or (Hash $torrent) -eq $receipt.OriginalHash) -and (Hash $library) -eq $receipt.OutputHash) 'Rollback retirement requires review'
        $retirement.State='CONFIRMED'
        $retirement.ConfirmedUtc=[datetime]::UtcNow.ToString('o')
        WriteReceipt $path $receipt
        Write-Host "Rollback retired for $Key. Library verified."
        return
    }
    if($AllowCommit.IsPresent){Complete-MemberStage $receipt $stage $stagePath $path}
    Write-Host "Library checks passed for $Key. Receipt state: $($receipt.Status)."
}

function SelfTest {
    $dir=Join-Path $env:TEMP ("hevc-step3-selftest-"+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -ErrorAction Stop | Out-Null
    try {
        $lib=Join-Path $dir 'library.mkv';$torrent=Join-Path $dir 'torrent.mkv';$encoded=Join-Path $dir 'encoded.mkv';$backup=Join-Path $dir 'backup.mkv';$reject=Join-Path $dir 'rejected.mkv';$incoming=Join-Path $dir 'incoming.mkv'
        [IO.File]::WriteAllText($lib,'ORIGINAL-DATA')
        New-Item -ItemType HardLink -Path $torrent -Target $lib -ErrorAction Stop | Out-Null
        [IO.File]::WriteAllText($encoded,'ENCODED-DATA')
        $origHash=Hash $lib;$encHash=Hash $encoded
        # Existing receipt must be updated atomically without Move-Item destination collision.
        $receiptTest=Join-Path $dir 'receipt.json'
        WriteReceipt $receiptTest ([ordered]@{Status='PREPARED'})
        WriteReceipt $receiptTest ([ordered]@{Status='REPLACED_POSTCHECK_PENDING'})
        Assert ((Get-Content -LiteralPath $receiptTest -Raw | Convert-HEVCRecordPath | ConvertFrom-Json).Status -eq 'REPLACED_POSTCHECK_PENDING') 'SelfTest: receipt overwrite failed'
        $long=Join-Path $dir ('a'*140)
        $null=New-Item -ItemType Directory -Path $long
        $aliasPath=Join-Path $long (('b'*120)+'.mkv')
        $link=New-Item -ItemType HardLink -Path (Join-Path $dir 'short.mkv') -Target $lib
        [IO.File]::Move($link.FullName,$aliasPath)
        $names=@(Get-HEVCHardlinks $aliasPath)
        Assert ($names.Count -eq 3 -and $names -contains $aliasPath.Substring(2)) 'SelfTest: long hardlink not found'
        [IO.File]::Delete($aliasPath)
        $transaction=ReplaceTransaction $lib $encoded $backup $origHash $encHash $torrent $reject $incoming
        Assert ([bool]$transaction.PlacedUtc) 'SelfTest: placement time missing'
        Assert ((Hash $lib) -eq $encHash -and (Hash $torrent) -eq $origHash -and (Hash $backup) -eq $origHash) 'SelfTest: commit/hardlink/backup failed'
        [IO.File]::Replace($backup,$lib,$reject,$true)
        Assert ((Hash $lib) -eq $origHash -and (Hash $torrent) -eq $origHash) 'SelfTest: manual rollback failed'
        $blocked=$false
        try {[void](ReplaceTransaction $lib $encoded $backup $origHash $encHash $torrent $reject $incoming)}
        catch {if($_.Exception.Message -ne 'Replacement destination is already occupied'){throw};$blocked=$true}
        Assert ($blocked -and (Hash $reject) -eq $encHash -and (Hash $lib) -eq $origHash) 'SelfTest: rollback evidence was overwritten'
        $now=[datetimeoffset]::UtcNow
        $due=[pscustomobject]@{Status='LIBRARY_VERIFIED';Action='Use remux';Backup=$backup;TimeUtc=$now.AddDays(-4);PlacedUtc=$now.AddHours(-72);LibraryVerifiedUtc=$now.AddHours(-70)}
        Assert (!(Test-MemberExpiry $due ($now.AddSeconds(-1))) -and (Test-MemberExpiry $due $now)) 'SelfTest: incorrect rollback boundary'
        $episode=[pscustomobject]@{Status='COMMITTED';TimeUtc=$due.TimeUtc;PlacedUtc=$due.PlacedUtc;SonarrVerifiedUtc=$due.LibraryVerifiedUtc}
        Assert (!(RP-Expired $episode ($now.AddSeconds(-1))) -and (RP-Expired $episode $now)) 'SelfTest: incorrect episode rollback boundary'
        $due | Add-Member -NotePropertyName Retirement -NotePropertyValue @{State='PREPARED'}
        Assert (!(Test-MemberExpiry $due $now)) 'SelfTest: interrupted retirement must be held'
        $member=[pscustomobject]@{MemberKey=('a'*40+'/0');Category='radarr';ArrOwnerId='1';ArrFileId='2';SeerrExternalId='3'
            TorrentDecision='Inspect codecs';QBitState='stoppedUP';LinkCount='2';OwnershipHold=''}
        $stage=[pscustomobject]@{Status='STAGED_ONLY';Group=@($member);Member=$member}
        $live=$member.psobject.Copy()
        $null=Assert-MemberGroup $stage @($live) $member.MemberKey
        $live.Category='sonarr'
        $blocked=$false
        try {$null=Assert-MemberGroup $stage @($live) $member.MemberKey}
        catch {if($_.Exception.Message -ne 'Media group changed after staging'){throw};$blocked=$true}
        Assert $blocked 'SelfTest: accepted file ID from another ARR service'
        $member | Add-Member -NotePropertyName Library -NotePropertyValue 'F:\Media\sample.mkv'
        $file=@{id=2;movieId=1;seriesId=9;path='/data/sample.mkv'}
        $owner=@{id=1;movieFileId=2;tmdbId=3;seriesId=9;episodeFileId=2;hasFile=$true}
        $target=Get-MemberScanTarget $member $file $owner
        Assert ($target.name -eq 'RescanMovie' -and $target.movieId -eq 1) 'SelfTest: wrong movie target'
        $member.Category='sonarr'
        $target=Get-MemberScanTarget $member $file $owner
        Assert ($target.name -eq 'RescanSeries' -and $target.seriesId -eq 9) 'SelfTest: wrong series target'
        Write-Host 'SELFTEST PASS: atomic receipt update, commit, hardlink preservation, verified rollback, protected evidence and member identity.'
    } finally {Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue}
}
try {
    if ($Mode -eq 'SelfTest') {SelfTest;return}
    if ($Mode -eq 'Install') {
        Assert ((Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName 'ValidateEncoding' -ErrorAction Stop).State -eq 'Disabled') 'HEVC scheduled task must remain Disabled'
        $worker=Join-Path $Root 'Test-HEVCEncoding.ps1'
        Assert ((Get-FileHash -LiteralPath $worker -Algorithm SHA256).Hash -eq '3C78B48C65C600F1B24ADD1930EC9BDC23A8D6270BBFB05F32DA66AFBC42D47E') 'Step 2 installed worker hash does not match; refusing install'
        $dest=Join-Path $Root 'Invoke-HEVCCommit.ps1'
        Assert (-not (Test-Path -LiteralPath $dest)) 'A commit engine is already installed; refusing overwrite'
        SelfTest
        Copy-Item -LiteralPath $PSCommandPath -Destination $dest -ErrorAction Stop
        Assert ((Hash $dest) -eq (Hash $PSCommandPath)) 'Installed commit engine hash mismatch'
        Write-Host "INSTALLED: $dest"
        Write-Host 'Existing worker and scheduled task unchanged. Commit integration not yet enabled.'
        return
    }
    Assert ((Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName 'ValidateEncoding' -ErrorAction Stop).State -eq 'Disabled') 'HEVC scheduled task must remain Disabled'
    foreach($cmd in @('ffprobe','ffmpeg')) {Assert ($null -ne (Get-Command $cmd -ErrorAction SilentlyContinue)) "Missing $cmd"}
    Assert ($mutex.WaitOne(0)) 'HEVC worker or commit already active'
    $held=$true
    if($StandaloneId){Invoke-StandaloneCommit $StandaloneId;return}
    if($Mode -in 'VerifyMember','RetireMember'){Confirm-MemberLibrary $MemberKey;return}
    if($MemberKey){Invoke-MemberCommit $MemberKey;return}
    $ctx=Preflight $EpisodeFileId
    RP-CheckExpiry $ctx.Manifest
    Write-Host "PASS: Sonarr episode-file $EpisodeFileId, VMAF $($ctx.Manifest.VMAF), savings $($ctx.Savings)%, original SHA256, staged SHA256, torrent hardlinks, full stream checks, journal."
    if ($Mode -eq 'Preview') {Write-Host 'PREVIEW PASSED. No media modified.';return}
    Assert ($AllowCommit.IsPresent) 'Commit requires -AllowCommit switch'
    $reserve=[int64](Get-Item -LiteralPath $ctx.Library).Length+[int64](Get-Item -LiteralPath $ctx.Encoded).Length+1MB
    RP-Require ((RP-Bytes)+$reserve -le 15GB) 'Rollback reserve exhausted. Wait for verified expiry before committing.'
    RP-CheckExpiry $ctx.Manifest
    $backupDir=Join-Path $RollbackRoot ([string]$EpisodeFileId)
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    $stamp=Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup=Join-Path $backupDir ("original-$stamp.mkv")
    $rejected=Join-Path $backupDir ("rejected-$stamp.mkv")
    $incoming=Join-Path (Split-Path -Parent $ctx.Library) ('.hevc-incoming-'+[guid]::NewGuid().ToString('N')+'.mkv')
    Assert ((Get-PSDrive F).Free -gt ((Get-Item -LiteralPath $ctx.Encoded).Length+1GB)) 'Insufficient free space'
    $receiptPath=Join-Path $backupDir ("commit-$stamp.json")
    $receipt=[ordered]@{EpisodeFileId=$EpisodeFileId;TimeUtc=[DateTime]::UtcNow.ToString('o');Status='PREPARED';Library=$ctx.Library;Torrent=$ctx.Download;Encoded=$ctx.Encoded;Backup=$backup;OriginalHash=$ctx.OriginalHash;EncodedHash=$ctx.EncodedHash;VMAF=$ctx.Manifest.VMAF;SavingsPct=$ctx.Savings;HistoryKey=$ctx.Manifest.HistoryKey}
    WriteReceipt $receiptPath $receipt
    try {
        $result=ReplaceTransaction $ctx.Library $ctx.Encoded $backup $ctx.OriginalHash $ctx.EncodedHash $ctx.Download $rejected $incoming
        $receipt.PlacedUtc=$result.PlacedUtc
        $receipt.Status='REPLACED_POSTCHECK_PENDING'
        $receipt.UpdatedUtc=[DateTime]::UtcNow.ToString('o')
        WriteReceipt $receiptPath $receipt
        $post=GetSonarr $EpisodeFileId
        Assert ((LocalPath ([string]$post.File.path)) -ieq $ctx.Library) 'Sonarr record path changed after commit'
        $receipt.Status='COMMITTED_AWAITING_SONARR_RESCAN'
        $receipt.UpdatedUtc=[DateTime]::UtcNow.ToString('o')
        WriteReceipt $receiptPath $receipt
        Write-Host 'COMMITTED: HEVC library bytes verified, original torrent unchanged, original backup preserved.'
        Write-Host "Receipt: $receiptPath"
        Write-Host 'Sonarr and Jellyfin recognition/playback still require verification. No torrent deletion.'
    } catch {
        $reason=$_.Exception.Message
        $receipt.Status='REVIEW_REQUIRED'
        $receipt.Error=$reason
        # Post-commit Sonarr checks must also trigger a guarded rollback.
        if ((Test-Path -LiteralPath $backup) -and (Test-Path -LiteralPath $ctx.Library)) {
            try {
                if ((Hash $ctx.Library) -eq $ctx.EncodedHash -and (Hash $backup) -eq $ctx.OriginalHash) {
                    [IO.File]::Replace($backup,$ctx.Library,$rejected,$true)
                    Assert ((Hash $ctx.Library) -eq $ctx.OriginalHash) 'Post-check rollback original hash mismatch'
                    Assert ((Hash $ctx.Download) -eq $ctx.OriginalHash) 'Torrent changed during rollback'
                    $receipt.Status='ROLLED_BACK_REVIEW_REQUIRED'
                }
            } catch {
                $receipt.Status='CRITICAL_ROLLBACK_FAILED'
                $receipt.RollbackError=$_.Exception.Message
            }
        }
        WriteReceipt $receiptPath $receipt
        throw "Commit failed: $reason. Final state: $($receipt.Status). Receipt: $receiptPath"
    }
    Register-HEVCExpiry ([string]$EpisodeFileId) $receipt.PlacedUtc
} finally {
    if($held){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}
