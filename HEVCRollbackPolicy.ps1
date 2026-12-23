<#
.SYNOPSIS
Validate rollback evidence.
.DESCRIPTION
Provide path, digest and transaction helpers to HEVC callers.
.EXAMPLE
Get-Help .\HEVCRollbackPolicy.ps1 -Full
.NOTES
Name: HEVCRollbackPolicy.ps1
Component: HEVC
Maintainer: HomeLab
Execution: HEVC worker import
Trigger: HEVC worker import
Parameters: None
Dependencies: PowerShell 7, Sonarr, qBittorrent, Docker, Seerr, HEVCStreamPolicy.ps1 and ffprobe
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Provide path, digest and transaction helpers to HEVC callers.
Outputs: Validate rollback evidence.
Logging: Calling process output and errors
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: RunOnce can retire verified originals 72 hours after Sonarr verification.
Recovery: Retain the original media and reconcile its journal.
#>
#requires -Version 7.0
# Shared policy functions. No actions on dot-source.
function Test-HEVCRejection($Manifest) {
    if ($Manifest.Status -cne 'FAILED_REVIEW_REQUIRED') {return $false}
    if ($Manifest.Error -cmatch '^Savings less than 10 percent: (-?[0-9]+(?:\.[0-9]+)?)%$') {
        return [decimal]$Matches[1] -lt 10
    }
    # Earlier quality errors were raised before both frame counts had been checked.
    if ($Manifest.Error -cnotlike 'Frame-index-aligned VMAF below 95: *') {return $false}
    foreach ($name in 'VMAF','MatchedFrames','ValidationMethod') {
        if (!$Manifest.PSObject.Properties[$name]) {return $false}
    }
    $score=$Manifest.VMAF
    return (($score -is [double] -or $score -is [long]) -and [double]::IsFinite($score) -and
        $score -ge 0 -and $score -lt 95 -and $Manifest.Error -ceq "Frame-index-aligned VMAF below 95: $score" -and
        $Manifest.ValidationMethod -ceq 'frame-index-aligned-full-video' -and
        $Manifest.MatchedFrames -is [long] -and $Manifest.MatchedFrames -gt 0)
}

# Resolve stored paths in memory. The original receipt bytes remain hash-verifiable.
function Convert-HEVCRecordPath {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)][string]$Json)
    process {
        $Json.Replace('"F:\\Media\\HEVC-Rollback\\','"F:\\Media\\HEVC\\Rollback\\',[StringComparison]::OrdinalIgnoreCase).
            Replace('"F:\\Media\\HEVC-Staging\\','"F:\\Media\\HEVC\\Staging\\',[StringComparison]::OrdinalIgnoreCase).
            Replace('"F:\\Media\\HEVC-Recovery-Archive\\','"F:\\Media\\HEVC\\RecoveryArchive\\',[StringComparison]::OrdinalIgnoreCase).
            Replace('"D:\\Docker\\Reports\\Media-HEVC-Worker\\','"D:\\Services\\HEVC\\Reports\\',[StringComparison]::OrdinalIgnoreCase)
    }
}

function RP-Require($Condition,[string]$Message){if(-not $Condition){throw $Message}}
function RP-Hash([string]$Path){(Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash}
function RP-Json([string]$Path){Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | Convert-HEVCRecordPath | ConvertFrom-Json -ErrorAction Stop}
function RP-Safe([string]$Path,[string]$Base){
    $p=[IO.Path]::GetFullPath($Path); $b=[IO.Path]::GetFullPath($Base).TrimEnd('\')
    RP-Require ($p.StartsWith($b+'\',[StringComparison]::OrdinalIgnoreCase)) "Outside approved root: $p"
    $item=Get-Item -LiteralPath $p -Force -ErrorAction Stop
    while($null -ne $item){
        RP-Require (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) "Reparse point: $($item.FullName)"
        if($item.FullName -ieq $b){return}
        $item=Get-Item -LiteralPath (Split-Path -Parent $item.FullName) -Force -ErrorAction Stop
    }
    throw 'Root not reached'
}
function RP-Bytes {
    [int64]$sum=0
    foreach($f in Get-ChildItem -LiteralPath 'F:\Media\HEVC\Rollback' -File -Recurse -Force -ErrorAction Stop){$sum += [int64]$f.Length}
    return $sum
}
function RP-ProofPath($Receipt){
    $key=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(([string]$Receipt.Backup).ToLowerInvariant())))
    Join-Path 'D:\Services\HEVC\State\RollbackRetirement' ($key+'.json')
}
function RP-VerifiedHash($Receipt){
    if(Test-Path -LiteralPath ([string]$Receipt.Backup) -PathType Leaf){
        RP-Safe ([string]$Receipt.Backup) 'F:\Media\HEVC\Rollback\Automated-HEVC'
        return RP-Hash ([string]$Receipt.Backup)
    }
    $proof=RP-Json (RP-ProofPath $Receipt)
    RP-Require ($proof.State -eq 'CONFIRMED') 'Rollback retirement not confirmed'
    foreach($key in @('EpisodeFileId','HistoryKey','Backup','Library','Torrent','OriginalHash','EncodedHash')){
        RP-Require ([string]$proof.$key -ceq [string]$Receipt.$key) "Retirement identity mismatch: $key"
    }
    RP-Require ((RP-Hash ([string]$proof.ReceiptPath)) -eq $proof.ReceiptSHA256) 'Retired receipt changed'
    RP-Require ((RP-Hash ([string]$Receipt.Library)) -eq [string]$Receipt.EncodedHash) 'Retired backup library hash mismatch'
    return [string]$proof.OriginalHash
}
function RP-Flatten($Value){foreach($v in $Value){if($v -is [array]){RP-Flatten $v}elseif($null -ne $v){$v}}}
function RP-CheckExpiry($Manifest){
    Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
    $cred=Import-Clixml -LiteralPath 'D:\Services\HEVC\Configuration\QBittorrentCredential.xml'
    $session=[Microsoft.PowerShell.Commands.WebRequestSession]::new()
    $base='http://127.0.0.1:9432'; $headers=@{Referer="$base/";Origin=$base}
    $login=Invoke-WebRequest -Uri "$base/api/v2/auth/login" -Method Post -WebSession $session -Headers $headers -Body @{username=$cred.UserName;password=$cred.GetNetworkCredential().Password} -TimeoutSec 30
    RP-Require ($login.StatusCode -in @(200,204) -and ($login.Content -match '^Ok\.?\s*$' -or $login.StatusCode -eq 204)) 'qBittorrent login failed'
    $hash=[string]$Manifest.TorrentHash
    RP-Require ($hash -match '^[a-fA-F0-9]{40}$') 'Invalid torrent identity'
    $items=@(RP-Flatten (Invoke-RestMethod -Uri "$base/api/v2/torrents/info?hashes=$hash" -WebSession $session -Headers $headers -TimeoutSec 30))
    RP-Require ($items.Count -eq 1) 'Torrent not unique'
    $t=$items[0]; $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); $added=[int64]$t.added_on; $ratio=[double]$t.ratio
    $path=([string]$t.content_path).Replace('/','\') -replace '^\\data\\','F:\Media\'
    RP-Require ($path -ieq [string]$Manifest.TorrentDownload -and [string]$t.hash -ieq $hash -and $t.category -eq 'sonarr') 'Torrent identity changed'
    RP-Require ($t.state -eq 'stoppedUP' -and [double]$t.progress -ge 0.999999 -and [int64]$t.amount_left -eq 0 -and $added -gt 0 -and $added -le $now -and [double]::IsFinite($ratio) -and $ratio -ge 0 -and ($ratio -ge 2 -or $now-$added -ge 1209600)) 'Torrent has not expired under ratio-or-calendar policy'
}
function RP-AssertAvailable([int]$tvdb) {
    RP-Require ($tvdb -gt 0) 'Missing TVDB identity'
    # Read only the matching availability count. The database and API keys stay in Seerr.
    $query="const db=new(require('node:sqlite').DatabaseSync)('/app/config/db/db.sqlite3',{readOnly:true});const rows=db.prepare('SELECT status FROM media WHERE tvdbId=? AND mediaType=?').all(Number(process.argv[1]),'tv');if(rows.length!==1||rows[0].status!==5)process.exit(1);console.log('available')"
    $result=& docker.exe exec seerr node --no-warnings -e $query $tvdb
    RP-Require ($LASTEXITCODE -eq 0 -and $result -ceq 'available') 'Seerr has not confirmed series availability'
}

function Test-MemberExpiry($Receipt,[datetimeoffset]$Now) {
    if($Receipt.Status -ne 'LIBRARY_VERIFIED' -or $Receipt.Action -notin 'Use encode','Use remux' -or
        $Receipt.PSObject.Properties['Retirement'] -or !$Receipt.Backup -or !$Receipt.LibraryVerifiedUtc -or !$Receipt.TimeUtc){return $false}
    $verified=[datetimeoffset]$Receipt.LibraryVerifiedUtc
    return ($verified -ge [datetimeoffset]$Receipt.TimeUtc -and $verified -le $Now.AddHours(-72))
}

function RP-Expired($Receipt,[datetimeoffset]$Now) {
    if($Receipt.Status -ne 'COMMITTED' -or !$Receipt.SonarrVerifiedUtc -or !$Receipt.TimeUtc){return $false}
    $verified=[datetimeoffset]$Receipt.SonarrVerifiedUtc
    $committed=[datetimeoffset]$Receipt.TimeUtc
    return ($verified -ge $committed -and $verified -le $Now.AddHours(-72))
}

# Called only after Verify-Completed has matched the journal, manifest and replacement.
function RP-ReviewExpiry($Entry,$Historical,[bool]$Apply) {
    $r=$Entry.Data
    if(!(Test-Path -LiteralPath $r.Backup -PathType Leaf) -or !(RP-Expired $r ([datetimeoffset]::UtcNow))){return}
    $id=[int]$r.EpisodeFileId
    if(Test-Path -LiteralPath $r.Torrent){Log "HOLD rollback ID=$id pending download cleanup";return}
    $base='F:\Media\HEVC\Rollback\Automated-HEVC'
    $folder=Join-Path $base ([string]$id)
    RP-Safe $Entry.File $base
    RP-Safe $r.Backup $base
    RP-Require ((Split-Path -LiteralPath $Entry.File) -ieq $folder -and (Split-Path -LiteralPath $r.Backup) -ieq $folder) 'Rollback folder identity mismatch'
    RP-Require ((Split-Path -Leaf $r.Backup) -match '^original-\d{8}-\d{6}\.mkv$') 'Unexpected backup name'
    RP-Require ([double]$r.VMAF -ge 95 -and [double]$r.SavingsPct -ge 10) 'Quality gate failed'
    $receiptHash=RP-Hash $Entry.File
    $disk=RP-Json $Entry.File
    foreach($field in 'EpisodeFileId','Status','HistoryKey','Backup','Library','Torrent','OriginalHash','EncodedHash','SonarrVerifiedUtc','TimeUtc'){
        RP-Require ([string]$r.$field -ceq [string]$disk.$field) "Receipt changed: $field"
    }
    $currentId=$id;$currentPath=$r.Library;$expected=$r.EncodedHash
    if($null -ne $Historical){
        RP-Require ($Historical.OldId -eq $id -and $Historical.HistoryKey -ceq $r.HistoryKey) 'Replacement identity changed'
        $currentId=$Historical.NewId;$currentPath=$Historical.CurrentPath;$expected=$Historical.CurrentSHA256
    }
    RP-Safe $currentPath 'F:\Media\TV Shows'
    $current=Get-SonarrRecord $currentId
    RP-Require ((Local-Path $current.path) -ieq $currentPath -and $current.size -eq (Get-Item -LiteralPath $currentPath).Length) 'Sonarr metadata mismatch'
    [xml]$cfg=Get-Content -LiteralPath $SonarrConfig -Raw
    $headers=@{'X-Api-Key'=[string]$cfg.Config.ApiKey}
    $series=Invoke-HEVCSonarrRead -Uri "$SonarrBase/series/$($current.seriesId)" -Headers $headers
    RP-AssertAvailable ([int]$series.tvdbId)
    $path=RP-ProofPath $r
    RP-Require (-not (Test-Path -LiteralPath $path)) 'Retirement already started'
    . (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')
    $missing=@(Get-HEVCMissingTracks (Get-HEVCMediaProbe $r.Backup) (Get-HEVCMediaProbe $currentPath))
    if($missing.Count){
        Log "HOLD rollback ID=$id replacement=$currentId missing tracks=$($missing -join ',')"
        return
    }
    $bytes=(Get-Item -LiteralPath $r.Backup).Length
    Log "ROLLBACK expired ID=$id replacement=$currentId bytes=$bytes apply=$Apply"
    if(!$Apply){return}
    RP-Require ($script:Held -and $Mode -eq 'RunOnce' -and $AuthorizeLibraryReplacement.IsPresent) 'Controller approval required'
    RP-Require ((RP-Hash $r.Backup) -ieq $r.OriginalHash -and (RP-Hash $currentPath) -ieq $expected -and (RP-Hash $Entry.File) -eq $receiptHash) 'Retirement evidence changed'
    Assert-MaintenanceBoundary
    $proof=[ordered]@{State='INTENT';WhenUtc=[datetime]::UtcNow.ToString('o');ReceiptPath=$Entry.File;ReceiptSHA256=$receiptHash;Bytes=$bytes;CurrentId=$currentId;CurrentPath=$currentPath;CurrentSHA256=$expected}
    foreach($key in @('EpisodeFileId','HistoryKey','Backup','Library','Torrent','OriginalHash','EncodedHash')){$proof[$key]=$r.$key}
    $null=New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
    $temp=$path+'.tmp-'+[guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText($temp,($proof|ConvertTo-Json -Depth 8))
    [IO.File]::Move($temp,$path)
    Remove-Item -LiteralPath $r.Backup -ErrorAction Stop
    RP-Require (-not (Test-Path -LiteralPath $r.Backup)) 'Backup removal not confirmed'
    $proof.State='CONFIRMED';$proof['ConfirmedUtc']=[datetime]::UtcNow.ToString('o')
    [IO.File]::WriteAllText($temp,($proof|ConvertTo-Json -Depth 8))
    [IO.File]::Replace($temp,$path,($path+'.intent'),$true)
    Log "RETIRED ID=$id bytes=$bytes"
}
