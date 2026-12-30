<#
.SYNOPSIS
Inspect movie and season-pack ownership before HEVC processing.
.DESCRIPTION
Read torrent membership, sharing state and Seerr availability. Match each hash/index to its ARR owner and file. Inspect held upgrades for missing tracks without releasing ownership holds.
.PARAMETER ReviewRemovals
Compare verified prior links with explicit Seerr removal events and current availability.
.PARAMETER RecordLinks
Persist verified ownership for subsequent cleanup passes. Requires ReviewRemovals.
.PARAMETER InspectStreams
Probe media sequentially and hold upgrades missing protected tracks. Off by default.
.PARAMETER Standalone
List explicitly approved, unlinked Sonarr episodes with current library checks.
.PARAMETER CheckLibrary
Check current ARR and Jellyfin identities, Seerr availability, season and request state. Off by default.
.PARAMETER VerifyDuplicates
Hash complete, single-link videos against same-sized ARR files. Report library links and other torrent claims. Add CheckLibrary to verify ARR, Jellyfin and Seerr. A match does not authorize cleanup.
.EXAMPLE
.\Get-MediaQueue.ps1 | ConvertFrom-Csv
.EXAMPLE
.\Get-MediaQueue.ps1 -VerifyDuplicates -CheckLibrary | ConvertFrom-Csv | Where-Object IdenticalLibrary
.NOTES
Name: Get-MediaQueue.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Manual
Trigger: Operator review before a media maintenance window
Parameters: InspectStreams, CheckLibrary and VerifyDuplicates are off by default.
Dependencies: PowerShell 7, local qBittorrent, Docker, Seerr, Python 3.13, MediaQueue.py, ffprobe and HEVCStreamPolicy.ps1
Permissions: Owner of the saved qBittorrent credential with Docker and ARR database read access
Inputs: Local WebUI APIs, saved DPAPI credential and Seerr media status
Outputs: CSV on standard output. SingleLinkBytes counts complete, unshared files by logical size, not filesystem allocation.
Logging: Errors on the console
ExitCodes: Nonzero on incomplete API inventory or failed analysis
SideEffects: RecordLinks saves verified file identities for Seerr deletion checks. Opens and closes a local WebUI session. No mutations to media or queue state.
Recovery: Resolve the failed service or inventory check before repeating the review
#>
#requires -Version 7
[CmdletBinding()]
param([switch]$InspectStreams,[switch]$VerifyDuplicates,[switch]$CheckLibrary,[switch]$ReviewRemovals,[switch]$RecordLinks,[switch]$Standalone)
$ErrorActionPreference='Stop'
$base='http://127.0.0.1:9432'
$headers=@{Referer="$base/";Origin=$base}
$credential=Import-Clixml -LiteralPath 'D:\Services\HEVC\Configuration\QBittorrentCredential.xml'
$login=Invoke-WebRequest -Method Post -Uri "$base/api/v2/auth/login" -SessionVariable session -Headers $headers -Body @{username=$credential.UserName;password=$credential.GetNetworkCredential().Password} -TimeoutSec 15 -MaximumRedirection 0
if($login.StatusCode -ne 204 -and $login.Content -notmatch '^Ok\.$'){throw 'Local WebUI authentication failed'}
function Read-TorrentData($path){
    Invoke-RestMethod "$base/api/v2/$path" -WebSession $session -Headers $headers -TimeoutSec 15 -MaximumRedirection 0
}
try {
    $query=@'
const db = new (require('node:sqlite').DatabaseSync)('/app/config/db/db.sqlite3',{readOnly:true});
const items = db.prepare('SELECT mediaType,tvdbId,tmdbId,status,externalServiceId,jellyfinMediaId, ' +
    '(SELECT count(*) FROM media_request r WHERE r.mediaId=m.id AND r.is4k=0 AND r.status IS NOT 5) openRequests, ' +
    'EXISTS(SELECT 1 FROM season s WHERE s.mediaId=m.id AND s.seasonNumber=0) hasSpecials, ' +
    '(SELECT json_group_array(seasonNumber) FROM season s WHERE s.mediaId=m.id AND s.status=5) seasons FROM media m').all();
for (const item of items) item.seasons=JSON.parse(item.seasons);
console.log(JSON.stringify(items));
'@
    $media=& docker.exe exec seerr node --no-warnings -e $query
    if($LASTEXITCODE){throw 'Seerr lookup failed'}
    $all=Read-TorrentData 'torrents/info'
    $inventory=foreach($torrent in $all){
        $hash=$torrent.hash
        if($hash -notmatch '^[0-9a-fA-F]{40}$'){throw 'Unknown torrent identifier'}
        $files=Read-TorrentData "torrents/files?hash=$hash"
        if(!$files.Count){throw "Missing membership for $hash"}
        $row=$torrent | Select-Object hash,category,save_path,added_on,ratio,state,progress,amount_left,auto_tmm,force_start,tags
        $members=@($files | Select-Object index,name,size,priority,progress)
        $row | Add-Member -MemberType NoteProperty -Name files -Value $members -PassThru
    }
    $current=Read-TorrentData 'torrents/info'
    if(!$inventory -or (Compare-Object $all $current -Property hash,category,save_path,state,tags)){
        throw 'Torrent roster or paths changed during inspection'
    }
    $inputData=@{media=($media|ConvertFrom-Json -NoEnumerate);torrents=@($inventory);verifyDuplicates=$VerifyDuplicates.IsPresent;checkLibrary=$CheckLibrary.IsPresent}
    if($Standalone){
        if($InspectStreams -or $VerifyDuplicates -or $ReviewRemovals){throw 'Standalone inspection must be separate from torrent decisions'}
        $inputData.standalone=Get-Content -LiteralPath 'D:\Services\HEVC\Configuration\Standalone.json' -Raw | ConvertFrom-Json -NoEnumerate
        $inputData.checkLibrary=$true
    }
    if($RecordLinks -and !$ReviewRemovals){throw 'RecordLinks requires removal review'}
    if($ReviewRemovals){
        if(!$CheckLibrary){throw 'Removal review requires library checks'}
        $events=@'
const fs = require('node:fs');
const events = [];
// Machine logs rotate at midnight. Check yesterday's exact deletion messages as well.
const yesterday = new Date(Date.now()-86400000).toISOString().slice(0,10);
const previous = '/app/config/logs/seerr-'+yesterday+'.log.gz';
if (fs.existsSync(previous)) {
    const lines = require('node:zlib').gunzipSync(fs.readFileSync(previous)).toString().split('\n');
    for (const line of lines) {
        const match = /^(\S+) \[info\]: (\[(?:Sonarr|Radarr)\] Removed (?:series|movie) .+) $/.exec(line);
        if (match) events.push({message:match[2], timestamp:match[1]});
    }
}
for (const line of fs.readFileSync('/app/config/logs/.machinelogs.json','utf8').split('\n')) {
    if (!line.includes('Removed series ') && !line.includes('Removed movie ')) continue;
    const e = JSON.parse(line);
    if (e.level === 'info' && /^\[(Sonarr|Radarr)\] Removed (series|movie) /.test(e.message))
        events.push({message:e.message, timestamp:e.timestamp});
}
console.log(JSON.stringify(events));
'@
        $log=& docker.exe exec seerr node -e $events
        if($LASTEXITCODE){throw 'Seerr removal lookup failed'}
        $inputData.removals=$log|ConvertFrom-Json -NoEnumerate -DateKind String
        $inputData.recordLinks=$RecordLinks.IsPresent
    }
    $rows=$inputData|ConvertTo-Json -Depth 6 -Compress | & 'C:\Program Files\Python313\python.exe' -I -B (Join-Path $PSScriptRoot 'MediaQueue.py')
    if($LASTEXITCODE){throw 'Media queue inspection failed'}
}finally{
    $null=Invoke-WebRequest -Method Post -Uri "$base/api/v2/auth/logout" -WebSession $session -Headers $headers -TimeoutSec 10 -MaximumRedirection 0
}

if(!$InspectStreams){$rows;return}
. (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')
$inventory=@($rows|ConvertFrom-Csv)
foreach($item in $inventory){
    $codec='';$remove='';$action='Hold';$missing=@()
    $heldUpgrade=$item.TorrentDecision -eq 'Hold for ownership review' -and $item.Evidence -eq 'Upgrade recorded'
    if($item.MemberProgress -eq 'Verified'){
        $action='Verified'
        $codec=$item.JellyfinCodec
    }
    elseif($heldUpgrade -or $item.TorrentDecision -in 'Inspect codecs','Verify replacement media'){
        $probe=Get-HEVCMediaProbe $item.Library
        $video=@($probe.streams | Where-Object { $_.codec_type -eq 'video' -and $_.disposition.attached_pic -eq 0 })
        $codec=$video.codec_name -join ','
        $kept=@()
        try{$kept=@(Get-HEVCStreams $probe -ForComparison)}
        catch{if($_.Exception.Message -notlike 'No permitted audio*'){throw}}
        if($video.Count -eq 1 -and $kept.Count -gt 0 -and [IO.Path]::GetExtension($item.Library) -eq '.mkv'){
            $remove=$probe.streams.Count-$kept.Count
            if($item.Evidence -eq 'Upgrade recorded'){
                $missing=@(Get-HEVCMissingTracks (Get-HEVCMediaProbe $item.Download) $probe)
                if(!$heldUpgrade -and !$missing.Count){$action='Verify upgrade'}
            }
            elseif(Test-HEVCAmbiguousTracks $probe){$missing=@('ambiguous-language')}
            elseif($codec -and $codec -ne 'hevc'){$action='Encode candidate'}
            elseif($codec -eq 'hevc'){$action=if($remove -gt 0){'Remux candidate'}else{'Keep original'}}
        }
    }
    $item|Add-Member -NotePropertyMembers @{VideoCodec=$codec;ExcludedTracks=$remove;MemberAction=$action;MissingTracks=($missing -join ',')}
}
foreach($group in $inventory|Group-Object Hash){
    if($group.Group[0].TorrentDecision -in 'Inspect codecs','Verify replacement media' -and $group.Group.MemberAction -contains 'Hold'){
        foreach($item in $group.Group){$item.TorrentDecision='Hold for stream review'}
    }
}
$inventory | ConvertTo-Csv

