<#
.SYNOPSIS
Encode and validate staged HEVC media.
.DESCRIPTION
Check source identity, audio and video quality before reporting validation.
.EXAMPLE
Get-Help .\Test-HEVCEncoding.ps1 -Full
.NOTES
Name: Test-HEVCEncoding.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\HEVC\ValidateEncoding
Parameters: [ValidateSet('Preview','Configure','Install','RunOnce','Status','History')]
    [string]$Mode = 'Preview'
    NextMember defaults to off and selects one eligible member within disk and rollback limits.
    StandaloneId selects an approved, single-link Sonarr file for Preview or RunOnce.
    MemberKey defaults to unset. Pass a torrent hash/index with Preview or RunOnce to stage a single member.
Dependencies: PowerShell 7, Sonarr, qBittorrent, FFmpeg. Member mode also uses Get-MediaQueue.ps1, MediaQueue.py, Radarr, Seerr, HEVCRollbackPolicy.ps1 and Export-HEVCRemux.ps1.
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Check source identity, audio and video quality before reporting validation.
Outputs: Encode and validate staged HEVC media.
Logging: Calling process output and errors
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing. 75 signals a deferred operation.
SideEffects: Creates staged encodes, hashes and reports.
Recovery: Keep the source intact and repeat validation after resolving errors.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Preview','Configure','Install','RunOnce','Status','History')]
    [string]$Mode = 'Preview',
    [ValidatePattern('\A[0-9a-fA-F]{40}/(0|[1-9][0-9]*)\z')][string]$MemberKey,
    [switch]$NextMember,
    [ValidateRange(1,2147483647)][int]$StandaloneId
)
if ($StandaloneId -and ($NextMember -or $MemberKey -or $Mode -notin 'Preview','RunOnce')) {throw 'Choose a single standalone episode'}
if ($NextMember -and $MemberKey) {throw 'Choose NextMember or MemberKey'}
if (($NextMember -or $MemberKey) -and $Mode -notin 'Preview','RunOnce') {throw 'Member staging requires Preview or RunOnce'}
# MEDIA-MAINTENANCE-DRAIN-V1: legacy and direct worker admission gate.
if ($Mode -eq 'RunOnce' -and (Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) {
    Write-Host 'DEFERRED: maintenance drain requested, no new encoding started.'
    exit 75
}
$ErrorActionPreference = 'Stop' 
# HEVC_WEBREQUESTSESSION_BOOTSTRAP_V1
# Load the cmdlet assembly before resolving its WebRequestSession CLR type.
# Scheduled -NoProfile child processes must not depend on interactive module autoload.
Import-Module Microsoft.PowerShell.Utility -ErrorAction Stop
$webRequestSessionType = 'Microsoft.PowerShell.Commands.WebRequestSession' -as [type]
if ($null -eq $webRequestSessionType) {
    throw 'Microsoft.PowerShell.Commands.WebRequestSession is unavailable after importing Microsoft.PowerShell.Utility.'
}
$script:QbitSession = [System.Activator]::CreateInstance($webRequestSessionType)

$Root = 'D:\Services\HEVC\Workers'
if($Mode -in @('Preview','RunOnce')) {
    $containmentModule=Join-Path $Root 'Set-HEVCProcessContainment.ps1'
    if(-not (Test-Path -LiteralPath $containmentModule -PathType Leaf)){throw 'HEVC process-containment module missing. Refusing to launch FFmpeg or child processes.'}
    . $containmentModule
    Initialize-HEVCProcessContainment -Role Worker -ScriptPath $PSCommandPath | Out-Null
}
$ReportRoot = 'D:\Services\HEVC\Reports'
$StageRoot = 'F:\Media\HEVC\Staging'
$InstalledScript = Join-Path $Root 'Test-HEVCEncoding.ps1'
$CredentialPath = Join-Path 'D:\Services\HEVC' 'Configuration\QBittorrentCredential.xml'
$Launcher = Join-Path $Root 'LaunchHEVCValidation.vbs'
$TaskName = 'ValidateEncoding'
$SonarrBase = 'http://127.0.0.1:8989/api/v3'
$SonarrConfig = 'D:\Docker\Volumes\sonarr\config.xml'
$QbitBase = 'http://127.0.0.1:9432'
$QbitUser = 'Shahm'
$script:SonarrHeaders = @{}
$script:QbitHeaders = @{ Referer = "$QbitBase/"; Origin = $QbitBase }

function Require([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Get-MediaLocalPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'An API returned an empty media path' }
    if ($Path -match '^/data/(?<relative>.+)$') { return 'F:\Media\' + ($Matches.relative -replace '/', '\') }
    if ($Path -match '^F:[\\/]Media[\\/]') { return ($Path -replace '/', '\') }
    throw "Refusing media path outside expected F: media mount: $Path"
}
function Get-MediaRelative([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    Require ($full.StartsWith('F:\Media\', [StringComparison]::OrdinalIgnoreCase)) "Unexpected media path: $full"
    return $full.Substring(2)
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

function Sonarr-Get([string]$Endpoint) {
    Invoke-HEVCSonarrRead -Uri "$SonarrBase/$Endpoint" -Headers $script:SonarrHeaders
}
function Qbit-Get([string]$Endpoint) {
    # HEVC_HTTP_RETRY_V1: only retry the local authenticated torrent-state recheck.
    $uri = "$QbitBase/api/v2/$Endpoint"
    $targeted = $Endpoint.StartsWith('torrents/info?hashes=',[StringComparison]::OrdinalIgnoreCase)
    $maxAttempts = if ($targeted) { 3 } else { 1 }
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            $r = Invoke-WebRequest -Uri $uri -WebSession $script:QbitSession -Headers $script:QbitHeaders -TimeoutSec 45 -ErrorAction Stop
            Require (-not [string]::IsNullOrWhiteSpace([string]$r.Content)) "Empty qBittorrent API response: $Endpoint"
            return ConvertFrom-Json -InputObject ([string]$r.Content) -ErrorAction Stop
        } catch {
            $status = 0
            try { if ($null -ne $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch { }
            $endpointName = ($Endpoint -split '\?')[0]
            Write-Warning "qBittorrent GET $endpointName attempt $attempt/$maxAttempts failed: HTTP $status; $($_.Exception.GetType().Name)"
            $retryable = $targeted -and ($status -in @(403,429,502,503,504)) -and ($attempt -lt $maxAttempts)
            if (-not $retryable) { throw }
            Start-Sleep -Seconds $(if ($attempt -eq 1) { 2 } else { 5 })
        }
    }
}
function Flatten-Records([object]$Value) {
    if ($null -eq $Value) { return }
    if ($Value -is [array]) {
        foreach ($v in $Value) { Flatten-Records $v }
        return
    }
    Write-Output $Value
}
function Connect-Services([switch]$SaveCredential) {
    Require (Test-Path -LiteralPath $SonarrConfig -PathType Leaf) 'Missing Sonarr config.xml'
    [xml]$config = Get-Content -LiteralPath $SonarrConfig -Raw
    $key = [string]$config.Config.ApiKey
    Require (-not [string]::IsNullOrWhiteSpace($key)) 'Sonarr API key missing from config.xml'
    $script:SonarrHeaders = @{ 'X-Api-Key' = $key }
    $sonarrStatus = Sonarr-Get 'system/status'
    Write-Host "PASS: Sonarr $($sonarrStatus.version)"

    if ($SaveCredential -or -not (Test-Path -LiteralPath $CredentialPath -PathType Leaf)) {
        $credential = Get-Credential -UserName $QbitUser -Message 'Authenticate qBittorrent. Configure securely stores credentials with Windows DPAPI for this user only.'
    } else {
        try { $credential = Import-Clixml -LiteralPath $CredentialPath -ErrorAction Stop }
        catch { throw 'Cannot decrypt saved qBittorrent credential under the current Windows user. Re-run -Mode Configure.' }
    }
    Require ($null -ne $credential) 'qBittorrent login cancelled'
    $plain = $credential.GetNetworkCredential().Password
    try {
        $r = Invoke-WebRequest -Method Post -Uri "$QbitBase/api/v2/auth/login" -Body @{username=$QbitUser;password=$plain} -ContentType 'application/x-www-form-urlencoded' -WebSession $script:QbitSession -Headers $script:QbitHeaders -TimeoutSec 30 -ErrorAction Stop
    } finally { $plain = $null }
    Require (([int]$r.StatusCode -in @(200,204)) -and ([string]::IsNullOrWhiteSpace([string]$r.Content) -or [string]$r.Content -match '^Ok\.?\s*$')) "qBittorrent login rejected: HTTP $($r.StatusCode)"
    $versionResponse = Invoke-WebRequest -Uri "$QbitBase/api/v2/app/version" -WebSession $script:QbitSession -Headers $script:QbitHeaders -TimeoutSec 30 -ErrorAction Stop
    $version = [string]$versionResponse.Content
    Require (-not [string]::IsNullOrWhiteSpace($version) -and $version -match '^v?[0-9]+\.') 'Authenticated qBittorrent session could not be verified'
    Write-Host "PASS: qBittorrent $version (HTTP $([int]$r.StatusCode))"
    if ($SaveCredential) {
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $credential | Export-Clixml -LiteralPath $CredentialPath -Force
        Write-Host "PASS: DPAPI credential saved locally: $CredentialPath"
    }
}
function Get-HardlinkPaths([string]$Path) {
    Get-HEVCHardlinks $Path
}
. (Join-Path $PSScriptRoot 'HEVCRollbackPolicy.ps1')
function Probe-Media([string]$Path) {
    $result = & ffprobe -v error -show_streams -show_chapters -show_format -of json -i "$Path" 2>&1
    Require ($LASTEXITCODE -eq 0) "ffprobe failed: $Path : $($result -join ' ')"
    return ConvertFrom-Json -InputObject ($result -join "`n")
}
function Get-ShareLimitReason($Torrent) {
    # HEVC_CALENDAR_POLICY_V1

    if ([string]$Torrent.state -ne 'stoppedUP') {
        return $null
    }

    if ([double]$Torrent.progress -lt 0.999999) {
        return $null
    }

    if ($null -eq $Torrent.ratio -or
        $null -eq $Torrent.added_on) {
        return $null
    }

    $ratio = [double]$Torrent.ratio
    $added = [int64]$Torrent.added_on
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    if (-not [double]::IsFinite($ratio) -or
        $ratio -lt 0 -or
        $added -le 0 -or
        $added -gt $now) {
        return $null
    }

    $age = $now - $added

    if ($ratio -ge 2.0) {
        return "Upload ratio $ratio reached 2.0"
    }

    if ($age -ge 1209600) {
        return "Calendar age reached 14 days"
    }

    return $null
}
function Get-Candidates {
    $torrents = @(Flatten-Records (Qbit-Get 'torrents/info?filter=all'))
    $records = @()
    $series = @(Flatten-Records (Sonarr-Get 'series'))
    foreach ($seriesItem in $series) {
        if ($null -ne $seriesItem.id) {
            $records += @(Flatten-Records (Sonarr-Get "episodefile?seriesId=$([int]$seriesItem.id)"))
        }
    }
    Write-Host "Sonarr library episode-file records: $($records.Count)"
    $candidates = [System.Collections.Generic.List[object]]::new()
    $considered = 0
    foreach ($t in $torrents) {
        if ($null -eq $t -or [string]$t.category -ne 'sonarr') { continue }
        $limitReason = Get-ShareLimitReason -Torrent $t
        if ($null -eq $limitReason) { continue }
        $considered++
        $hash = [string]$t.hash
        if ($hash -notmatch '^[0-9a-fA-F]{40}$') { continue }
        if ((Test-Path -LiteralPath (Join-Path $StageRoot "Members\$hash")) -or
            (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $StageRoot) "Rollback\Members\$hash"))) {continue}
        $files = @(Flatten-Records (Qbit-Get "torrents/files?hash=$hash"))
        if ($files.Count -ne 1 -or [double]$files[0].progress -lt 0.999999 -or [int]$files[0].priority -le 0) { continue }
        if ([IO.Path]::GetExtension([string]$files[0].name) -ne '.mkv') { continue }
        $download = Get-MediaLocalPath (([string]$t.save_path).TrimEnd('/','\') + '/' + [string]$files[0].name)
        if (-not $download.StartsWith('F:\Media\Torrenting\Seerr\Complete\sonarr\',[StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not (Test-Path -LiteralPath $download -PathType Leaf)) { continue }
        $downloadInfo = Get-Item -LiteralPath $download
        if ($downloadInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if ($downloadInfo.Length -ne [int64]$files[0].size) { continue }
        $libraryLinks = @(Get-HardlinkPaths $download)
        if ($libraryLinks.Count -ne 2) { continue }
        $sourceRelative = Get-MediaRelative $download
        if (@($libraryLinks | Where-Object { $_ -ieq $sourceRelative }).Count -ne 1) { continue }
        $libraryLinks = @($libraryLinks | Where-Object { $_ -ine $sourceRelative })
        if ($libraryLinks.Count -ne 1) { continue }
        $library = 'F:' + $libraryLinks[0]
        if (-not $library.StartsWith('F:\Media\Final\TV Shows\',[StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not (Test-Path -LiteralPath $library -PathType Leaf)) { continue }
        if ((Get-Item -LiteralPath $library).Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $matches = @($records | Where-Object {
            try { (Get-MediaLocalPath ([string]$_.path)) -ieq $library }
            catch { $false }
        })
        if ($matches.Count -ne 1 -or [int64]$matches[0].size -ne $downloadInfo.Length) { continue }
        if ((Get-Item -LiteralPath $library).Length -ne $downloadInfo.Length) { continue }
        $probe = Probe-Media $library
        $streams = @($probe.streams)
        if (@($streams | Where-Object { $_.codec_type -eq 'video' }).Count -ne 1) { continue }
        if (@($streams | Where-Object { $_.codec_type -notin @('video','audio','subtitle','attachment') }).Count -gt 0) { continue }
        if (@($streams | Where-Object { $_.codec_type -eq 'audio' }).Count -lt 1) { continue }
        $video = @($streams | Where-Object { $_.codec_type -eq 'video' })[0]
        if (!$video.codec_name -or $video.codec_name -eq 'hevc' -or (Test-HEVCAmbiguousTracks $probe)) { continue }
        if ([int]$video.width -le 0 -or [int]$video.height -le 0) { continue }
        $candidates.Add([pscustomobject]@{
            EpisodeFileId = [int]$matches[0].id
            TorrentHash = $hash
            TorrentName = [string]$t.name
            TorrentState = [string]$t.state
            ShareLimitEvidence = $limitReason
            Source = $library
            TorrentDownload = $download
            OriginalBytes = [int64]$downloadInfo.Length
            VideoCodec = [string]$video.codec_name
            StreamCount = $streams.Count
        })
    }
    Write-Host "Share-limit-stopped Sonarr torrents examined: $considered"
    return $candidates.ToArray()
}
function Run-FFmpeg([string[]]$Arguments,[string]$Log) {
    $writer=[IO.StreamWriter]::new($Log,$false,[Text.UTF8Encoding]::new($false))
    $writer.AutoFlush=$true
    try {
        $PSNativeCommandUseErrorActionPreference=$false
        & ffmpeg -progress pipe:1 -stats_period 10 @Arguments 2>&1 | ForEach-Object {
            $line=[string]$_
            $writer.WriteLine($line)
            Write-Host $line
        }
        $code=$LASTEXITCODE
    } finally { $writer.Dispose() }
    if ($code -ne 0) { throw "FFmpeg failed with exit code $code. Log: $Log" }
}
. (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')
function Check-Streams([object]$Before,[object]$After,[switch]$Standalone) {
    $orig = @(Get-HEVCStreams $Before -ForComparison:$Standalone)
    $new = @($After.streams)
    Require ($orig.Count -eq $new.Count) 'Stream count changed after encoding'
    for ($i=0; $i -lt $orig.Count; $i++) {
        Require ([string]$orig[$i].codec_type -eq [string]$new[$i].codec_type) "Stream type changed at index $i"
        if ([string]$orig[$i].codec_type -eq 'video') {
            Require ([string]$new[$i].codec_name -eq 'hevc') 'Video is not HEVC'
        } else {
            Require ([string]$orig[$i].codec_name -eq [string]$new[$i].codec_name) "Nonvideo codec changed at index $i"
        }
        $origLanguage = if ($null -ne $orig[$i].tags) { [string]$orig[$i].tags.language } else { '' }
        $newLanguage = if ($null -ne $new[$i].tags) { [string]$new[$i].tags.language } else { '' }
        Require ($origLanguage -eq $newLanguage) "Stream language changed at index $i"
        if ([string]$orig[$i].codec_type -eq 'attachment') {
            Require ([string]$orig[$i].tags.filename -eq [string]$new[$i].tags.filename) "Attachment filename changed at index $i"
            Require ([string]$orig[$i].tags.mimetype -eq [string]$new[$i].tags.mimetype) "Attachment MIME type changed at index $i"
            Require ([int64]$orig[$i].extradata_size -eq [int64]$new[$i].extradata_size) "Attachment payload size changed at index $i"
        }
    }
    Require (@($Before.chapters).Count -eq @($After.chapters).Count) 'Chapter count changed'
    Require ($orig.Count -eq [int]$After.format.nb_streams) 'Container stream count differs'
}
# PROCESS_HISTORY_STEP2_V1: write-through append-only processing history.
# Each source version is identified by Sonarr episode-file ID, canonical path and source SHA256.
$HistoryPath = Join-Path 'D:\Services\HEVC' 'State\ProcessingHistory.jsonl'
function Get-ProcessingKey([object]$Candidate,[string]$SourceHash) {
    Require ($SourceHash -match '^[a-fA-F0-9]{64}$') 'Invalid source SHA256'
    $path = [IO.Path]::GetFullPath([string]$Candidate.Source).ToLowerInvariant()
    return ('{0}|{1}|{2}' -f [int]$Candidate.EpisodeFileId,$SourceHash.ToUpperInvariant(),$path)
}
function Read-ProcessingHistory {
    $latest = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if (-not (Test-Path -LiteralPath $HistoryPath)) { return ,$latest }
    $stream = [IO.File]::Open($HistoryPath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try {
        $reader = [IO.StreamReader]::new($stream,[Text.UTF8Encoding]::new($false),$true)
        try {
            $lineNumber = 0
            while ($null -ne ($line = $reader.ReadLine())) {
                $lineNumber++
                Require (-not [string]::IsNullOrWhiteSpace($line)) "Blank journal line ${lineNumber}: manual review required"
                try { $record = ConvertFrom-Json -InputObject (Convert-HEVCRecordPath $line) -ErrorAction Stop }
                catch { throw "Corrupt processing journal at line $lineNumber. Refusing to encode: $($_.Exception.Message)" }
                Require (-not [string]::IsNullOrWhiteSpace([string]$record.Key)) "Journal missing key at line $lineNumber"
                Require ([string]$record.Status -in @('STARTED','VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED','COMMITTED')) "Unknown journal status at line $lineNumber"
                if($record.Status -eq 'FAILED_REVIEW_REQUIRED' -and $record.Detail -ceq 'INTERRUPTED_RETRY'){
                    $null=$latest.Remove([string]$record.Key)
                }else{$latest[[string]$record.Key] = $record}
            }
        } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
    return ,$latest
}
function Write-ProcessingEvent([string]$Key,[object]$Candidate,[string]$SourceHash,[string]$State,[string]$Detail='') {
    Require ($State -in @('STARTED','VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED')) 'Invalid journal state'
    Require ($Key -eq (Get-ProcessingKey -Candidate $Candidate -SourceHash $SourceHash)) 'History identity changed'
    $record = [ordered]@{
        TimeUtc = [DateTime]::UtcNow.ToString('o')
        Key = $Key
        EpisodeFileId = [int]$Candidate.EpisodeFileId
        Source = [string]$Candidate.Source
        SourceSHA256 = $SourceHash.ToUpperInvariant()
        TorrentHash = [string]$Candidate.TorrentHash
        Status = $State
        Detail = $Detail
    }
    $line = ($record | ConvertTo-Json -Compress -Depth 5) + "`n"
    $data = [Text.UTF8Encoding]::new($false).GetBytes($line)
    # WriteThrough + Flush(true): maintain history across process crashes and reboots.
    $file = [IO.FileStream]::new($HistoryPath,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::Read,4096,[IO.FileOptions]::WriteThrough)
    try { $file.Write($data,0,$data.Length); $file.Flush($true) }
    finally { $file.Dispose() }
}
# B2/B3: durable journal admission and same-directory atomic manifest publication.
function Write-HEVCAtomicManifest([string]$Path,[object]$Data) {
    $temp = "$Path.tmp-$([guid]::NewGuid().ToString('N'))"
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Data | ConvertTo-Json -Depth 8))
        $stream = [IO.FileStream]::new($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
        try { $stream.Write($bytes,0,$bytes.Length); $stream.Flush($true) }
        finally { $stream.Dispose() }
        # Same directory: publish complete JSON without truncating the existing manifest.
        [IO.File]::Move($temp,$Path,$true)
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}
function Initialize-HEVCStage([object]$Candidate,[string]$SourceHash,[string]$HistoryKey,[string]$Working,[object]$Manifest) {
    Require (-not (Test-Path -LiteralPath $Working)) 'Staging path already exists'
    Require ((Get-FileHash -LiteralPath $Candidate.Source -Algorithm SHA256).Hash -eq $SourceHash) 'Source changed before journaling'
    # If this fails, no stage is created. If staging fails afterwards, STARTED remains for B4 recovery.
    Write-ProcessingEvent -Key $HistoryKey -Candidate $Candidate -SourceHash $SourceHash -State 'STARTED'
    New-Item -ItemType Directory -Path $Working -ErrorAction Stop | Out-Null
    Write-HEVCAtomicManifest -Path (Join-Path $Working 'Result.json') -Data $Manifest
}
function Complete-HEVCStage([object]$Candidate,[string]$SourceHash,[string]$HistoryKey,[string]$Path,[object]$Manifest) {
    # Never publish terminal journal success before the complete terminal manifest is visible.
    Write-HEVCAtomicManifest -Path $Path -Data $Manifest
    if(Test-HEVCInterrupted $Manifest){return}
    Write-ProcessingEvent -Key $HistoryKey -Candidate $Candidate -SourceHash $SourceHash -State ([string]$Manifest.Status) -Detail ([string]$Manifest.Error)
}
function Invoke-ValidatedEncode($Candidate,$SourceHash,$working,$status,[switch]$Standalone) {
    $target = $status.EncodedFile
    $before = Probe-Media $Candidate.Source
    $videos = @($before.streams | Where-Object codec_type -eq 'video')
    Require ($videos.Count -eq 1 -and $videos[0].codec_name -and $videos[0].codec_name -ne 'hevc' -and !$videos[0].disposition.attached_pic) 'Expected one playable non-HEVC video'
    $streamMaps = foreach($stream in (Get-HEVCStreams $before -ForComparison:$Standalone)) { '-map'; "0:$($stream.index)" }
    $encodeArgs = @('-hide_banner','-nostdin','-nostats','-loglevel','warning','-n','-threads','12','-i',$Candidate.Source) + $streamMaps + @('-map_metadata','0','-map_chapters','0','-c','copy','-c:v:0','libx265','-preset','medium','-crf','18','-pix_fmt','yuv420p10le','-threads:v:0','12','-x265-params','pools=12','-max_muxing_queue_size','4096',$target)
    Write-Host "ENCODING: $($Candidate.Source)"
    Run-FFmpeg -Arguments $encodeArgs -Log (Join-Path $working 'Encode.log')
    Require (Test-Path -LiteralPath $target -PathType Leaf) 'Encoder produced no output file'
    $newBytes = (Get-Item -LiteralPath $target).Length
    $savings = ([decimal]$Candidate.OriginalBytes - $newBytes) / $Candidate.OriginalBytes
    Require ($newBytes -gt 0) 'Encoder produced an empty output'
    if ($savings -lt 0.10d) {
        $percent = ($savings * 100).ToString('0.##########################',[cultureinfo]::InvariantCulture)
        throw "Savings less than 10 percent: $percent%"
    }
    $after = Probe-Media $target
    Check-Streams -Before $before -After $after -Standalone:$Standalone
    $audioCheck = @('-hide_banner','-nostdin','-nostats','-v','error','-xerror','-i',$target,'-map','0:a','-f','null','NUL')
    Write-Host 'VALIDATION: Audio decoding'
    Run-FFmpeg -Arguments $audioCheck -Log (Join-Path $working 'Audio-Decode.log')
    $oldDuration = [double]::Parse([string]$before.format.duration,[Globalization.CultureInfo]::InvariantCulture)
    $newDuration = [double]::Parse([string]$after.format.duration,[Globalization.CultureInfo]::InvariantCulture)
    Require ([math]::Abs($oldDuration-$newDuration) -le 2) 'Encoded duration differs by more than two seconds'
    # FRAME_INDEX_VMAF_STEP1_V1: match decoded frame ordinal, not source/output timestamps.
    $inputVideo = @($before.streams | Where-Object { $_.codec_type -eq 'video' })
    $outputVideo = @($after.streams | Where-Object { $_.codec_type -eq 'video' })
    Require ($inputVideo.Count -eq 1 -and $outputVideo.Count -eq 1) 'Exactly one video stream required'
    $rate = [string]$inputVideo[0].avg_frame_rate
    Require ($rate -match '^([1-9][0-9]*)/([1-9][0-9]*)$') "Invalid source average frame rate: $rate"
    Require ([string]$inputVideo[0].r_frame_rate -eq $rate) 'Variable-frame-rate or inconsistent source timing. Manual review required'
    Require ([string]$outputVideo[0].avg_frame_rate -eq $rate) "Output average frame rate differs: $($outputVideo[0].avg_frame_rate)"
    Require ([string]$outputVideo[0].r_frame_rate -eq $rate) 'Output timing requires manual review'
    Require ([int]$inputVideo[0].width -eq [int]$outputVideo[0].width -and [int]$inputVideo[0].height -eq [int]$outputVideo[0].height) 'Video dimensions changed'
    $vmafLog = Join-Path $working 'VMAF.log'
    $vmafJsonPath = Join-Path $working 'vmaf.json'
    # The worker changes directory so FFmpeg writes its JSON within this staging folder.
    # Use the same frame-index timestamp normalization validated on S04E22.
    $filter = "[0:v:0]setpts=N/($rate*TB),format=yuv420p10le[dist];[1:v:0]setpts=N/($rate*TB),format=yuv420p10le[ref];[dist][ref]libvmaf=log_fmt=json:log_path=vmaf.json:n_threads=12"
    Push-Location -LiteralPath $working
    try {
        $vmafArgs = @('-hide_banner','-nostdin','-nostats','-loglevel','warning','-filter_complex_threads','12','-threads','6','-i',$target,'-threads','6','-i',$Candidate.Source,'-filter_complex',$filter,'-an','-sn','-dn','-f','null','NUL')
        Write-Host 'VALIDATION: Full-frame VMAF analysis (12 threads)'
        Run-FFmpeg -Arguments $vmafArgs -Log $vmafLog
    } finally { Pop-Location }
    Require (Test-Path -LiteralPath $vmafJsonPath -PathType Leaf) 'VMAF report missing in staging directory'
    $vmaf = Get-Content -LiteralPath $vmafJsonPath -Raw | ConvertFrom-Json
    $matchedFrames = @($vmaf.frames).Count
    Require ($matchedFrames -gt 0) 'VMAF report contains no matched frames'
    $score = $vmaf.pooled_metrics.vmaf.mean
    Require (($score -is [double] -or $score -is [long]) -and [double]::IsFinite($score) -and $score -ge 0 -and $score -le 100) 'Missing or invalid VMAF score'
    $score = [double]$score
    # A comparison can score well even after truncation. Count decoded frames on both sides.
    foreach ($entry in @(@{ Label='source'; File=$Candidate.Source },@{ Label='output'; File=$target })) {
        Write-Host "VALIDATION: Counting decoded frames - $($entry.Label) (12 threads)"
        $countText = @(& ffprobe -v error -threads 12 -count_frames -select_streams v:0 -show_entries stream=nb_read_frames -of 'default=noprint_wrappers=1:nokey=1' -i $entry.File 2>&1)
        Require ($LASTEXITCODE -eq 0) "Frame counting failed for $($entry.Label): $($countText -join ' ')"
        $countValue = 0L
        Require ([int64]::TryParse(($countText -join '').Trim(),[ref]$countValue)) "Frame count unavailable for $($entry.Label)"
        Require ($countValue -eq $matchedFrames) "Frame mismatch for $($entry.Label): decoded=$countValue VMAF=$matchedFrames"
    }
    Write-Host 'PASS: Source and output frame counts match VMAF'
    $status.MatchedFrames = $matchedFrames
    $status.FrameRate = $rate
    $status.ValidationMethod = 'frame-index-aligned-full-video'
    if ($score -lt 95) {
        $status.VMAF = $score
        throw "Frame-index-aligned VMAF below 95: $score"
    }
    $status.Status = 'VALIDATED_STAGED_ONLY'
    $status.FinishedAt = (Get-Date).ToString('o')
    $status.VMAF = [math]::Round($score,3)
    $status.SavingsPct = [math]::Round($savings*100,2)
    $status.EncodedBytes = $newBytes
    $status.OriginalSHA256 = (Get-FileHash -LiteralPath $Candidate.Source -Algorithm SHA256).Hash
    Require ($status.OriginalSHA256 -eq $SourceHash) 'Source bytes changed during encoding or validation'
    $status.EncodedSHA256 = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
}

function Invoke-StandaloneStage([int]$Id,[switch]$PreviewOnly) {
    $row=Get-StandaloneEpisode $Id
    $source=$row.Library
    $bytes=[long]$row.Bytes
    $dir=Join-Path $StandaloneRoot $Id
    Require ($row.JellyfinCodec -ne 'hevc' -and (RP-Hash $source) -ceq $row.SourceSHA256) 'Standalone source changed'
    Require (!(Test-Path -LiteralPath $dir)) 'Standalone attempt already exists'
    Require ((Get-PSDrive F).Free -gt (2*$bytes+2GB) -and (RP-Bytes)+2*$bytes+1MB -le 15GB) 'Insufficient staging or rollback space'
    if($PreviewOnly){$row;return}
    if(Test-Path -LiteralPath $StandaloneRoot){RP-Safe $StandaloneRoot 'F:\Media\HEVC'}
    $null=New-Item -ItemType Directory -Path $dir
    $manifest=Join-Path $dir 'Encoding.json'
    $output=Join-Path $dir 'validated.hevc.mkv'
    $status=[ordered]@{Status='RUNNING';EncodedFile=$output;Source=$source;SourceSHA256=$row.SourceSHA256}
    Write-HEVCAtomicManifest $manifest $status
    try {
        Invoke-ValidatedEncode @{Source=$source;OriginalBytes=$bytes} $row.SourceSHA256 $dir $status -Standalone
    } catch {
        $status.Status='FAILED_REVIEW_REQUIRED'
        $status.Error=$_.Exception.Message
        if(!(Test-HEVCRejection ($status | ConvertTo-Json | ConvertFrom-Json))){throw}
        Require ((RP-Hash $source) -ceq $row.SourceSHA256) 'Source changed during standalone attempt'
        RP-Safe $output $dir
        Require (@(Get-HEVCHardlinks $output).Count -eq 1) 'Unexpected shared output'
        [IO.File]::Delete($output)
        $status.Status='KEEP_ORIGINAL'
        Write-Host "Standalone ID $Id kept original: $($status.Error)"
    } finally {
        Write-HEVCAtomicManifest $manifest $status
    }
}

function Select-NextMember($Inventory,[long]$FreeBytes,[long]$RollbackBytes,$History) {
    $members = Join-Path $StageRoot 'Members'
    if ((Test-Path -LiteralPath $members) -and (Get-ChildItem -LiteralPath $members -Force | Select-Object -First 1)) {
        Write-Host 'DEFERRED: member staging is occupied. Reconcile the pending transaction before another selection.'
        return
    }
    $priority = @{'Encode candidate'=0;'Remux candidate'=1;'Keep original'=2}
    $choices = foreach ($group in $Inventory | Group-Object Hash) {
        $blocked = $false
        foreach ($item in $group.Group) {
            if ($item.MemberAction -eq 'Verified') {continue}
            if ($item.TorrentDecision -ne 'Inspect codecs' -or !$priority.ContainsKey($item.MemberAction) -or
                $item.QBitState -ne 'stoppedUP' -or $item.OwnershipHold -or $item.LinkCount -ne '2') {
                $blocked = $true
                break
            }
            if ($item.Category -eq 'sonarr' -and ((Test-Path -LiteralPath (Join-Path $StageRoot $item.ArrFileId)) -or
                $History.Values.Source -contains $item.Library)) {
                $blocked = $true
                break
            }
        }
        if ($blocked) {continue}
        foreach ($item in $group.Group) {
            if ($item.MemberAction -eq 'Verified') {continue}
            $bytes = [long]$item.Bytes
            if ($bytes -le 0 -or $FreeBytes -le (2 * $bytes + 2GB)) {continue}
            if ($item.MemberAction -ne 'Keep original' -and ($RollbackBytes + 2 * $bytes + 1MB) -gt 15GB) {continue}
            $item
        }
    }
    $choices | Sort-Object {$priority[$_.MemberAction]}, {[long]$_.Bytes}, MemberKey | Select-Object -First 1
}

function Get-MemberGroup([string]$Key,$Inventory) {
    if ($null -eq $Inventory) {
        $Inventory = @(& (Join-Path $PSScriptRoot 'Get-MediaQueue.ps1') -CheckLibrary -InspectStreams | ConvertFrom-Csv)
    }
    $rows = @($Inventory | Where-Object Hash -eq ($Key.Split('/')[0]))
    Require (@($rows | Where-Object MemberKey -eq $Key).Count -eq 1) 'Member missing or ambiguous'
    foreach ($row in $rows) {
        Require ($row.TorrentDecision -eq 'Inspect codecs' -and $row.QBitState -eq 'stoppedUP' -and
            $row.MemberAction -in 'Encode candidate','Remux candidate','Keep original','Verified' -and
            $row.Category -in 'sonarr','radarr' -and [long]$row.ArrFileId -gt 0 -and [long]$row.ArrOwnerId -gt 0 -and
            [long]$row.SeerrExternalId -gt 0 -and !$row.OwnershipHold -and
            ($row.LinkCount -eq '2' -or ($row.MemberAction -eq 'Verified' -and $row.LinkCount -eq '1'))) 'Torrent group is on hold'
    }
    $rows | Sort-Object { [int]$_.Index }
}

function Invoke-MemberStage([string]$Key,[switch]$PreviewOnly,[switch]$SelectNext) {
    . (Join-Path $PSScriptRoot 'HEVCRollbackPolicy.ps1')
    $inventory = $null
    if ($SelectNext) {
        $inventory = @(& (Join-Path $PSScriptRoot 'Get-MediaQueue.ps1') -CheckLibrary -InspectStreams | ConvertFrom-Csv)
        $choice = Select-NextMember $inventory (Get-PSDrive F).Free (RP-Bytes) (Read-ProcessingHistory)
        if (!$choice) {Write-Host 'No member selected within the current safety limits.';return}
        $Key = $choice.MemberKey
    }
    $group = @(Get-MemberGroup $Key $inventory)
    $row = $group | Where-Object MemberKey -eq $Key
    Require ($row.MemberAction -ne 'Verified') 'Member already verified'
    $work = Join-Path $StageRoot "Members\$($row.Hash)\$($row.Index)"
    if ($PreviewOnly) {
        $row | Select-Object MemberKey,Category,ArrFileId,MemberAction,Library,
            @{n='GroupSize';e={$group.Count}},@{n='Stage';e={$work}},@{n='Exists';e={Test-Path -LiteralPath $work}}
        return
    }
    Require (!(Test-Path -LiteralPath $work)) 'Member already staged or interrupted. Review before retrying.'
    Require ((Get-PSDrive F).Free -gt (2 * [long]$row.Bytes + 2GB)) 'Insufficient member staging space'
    for ($dir=[IO.DirectoryInfo]$work; $dir; $dir=$dir.Parent) {
        if ($dir.Exists) {Require (!($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) 'Linked stage path'}
    }
    $sourceHash = (Get-FileHash -LiteralPath $row.Library -Algorithm SHA256).Hash
    if ($row.Category -eq 'sonarr') {
        Require (!(Test-Path -LiteralPath (Join-Path $StageRoot $row.ArrFileId))) 'Episode already has a legacy stage'
        $legacy = [pscustomobject]@{Source=$row.Library;EpisodeFileId=[int]$row.ArrFileId}
        $legacyKey = Get-ProcessingKey $legacy $sourceHash
        Require (!(Read-ProcessingHistory).ContainsKey($legacyKey)) 'Source already recorded by the episode worker'
    }
    Require (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
    $null = New-Item -ItemType Directory -Path $work -ErrorAction Stop
    $manifest = Join-Path $work 'Member.json'
    $record = [ordered]@{Status='RUNNING';Member=$row;Group=$group;SourceSHA256=$sourceHash;Action='Keep original'}
    Write-HEVCAtomicManifest $manifest $record
    try {
        $remux = $row.MemberAction -eq 'Remux candidate'
        if ($row.MemberAction -eq 'Encode candidate') {
            $candidate = [pscustomobject]@{Source=$row.Library;OriginalBytes=[long]$row.Bytes}
            $result = [ordered]@{Status='RUNNING';EncodedFile=(Join-Path $work 'validated.hevc.mkv')}
            $record.Encoding = $result
            try {
                Invoke-ValidatedEncode $candidate $sourceHash $work $result
                $record.Action = 'Use encode'
                $record.Output = $result.EncodedFile
                $record.OutputSHA256 = $result.EncodedSHA256
            } catch {
                $result.Status = 'FAILED_REVIEW_REQUIRED'
                $result.Error = $_.Exception.Message
                $evidence = $result | ConvertTo-Json | ConvertFrom-Json
                if (!(Test-HEVCRejection $evidence)) {throw}
                $result.RejectedSHA256 = (Get-FileHash -LiteralPath $result.EncodedFile -Algorithm SHA256).Hash
                $remux = [int]$row.ExcludedTracks -gt 0
            }
        }
        if ($remux) {
            Require (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
            $dest = New-Item -ItemType Directory -Path (Join-Path $work 'Filtered')
            $copy = & (Join-Path $PSScriptRoot 'Export-HEVCRemux.ps1') -Source $row.Library -Directory $dest.FullName
            Require ($copy.Removed -eq [int]$row.ExcludedTracks) 'Unexpected remux track count'
            $record.Action = 'Use remux'
            $record.Output = $copy.Path
            $record.OutputSHA256 = (Get-FileHash -LiteralPath $copy.Path -Algorithm SHA256).Hash
        }
        if ($record.Action -eq 'Keep original') {
            Require ([int]$row.ExcludedTracks -eq 0) 'Original requires remux'
            $record.Output = $row.Library
            $record.OutputSHA256 = $sourceHash
        }
        Require ((Get-FileHash -LiteralPath $row.Library -Algorithm SHA256).Hash -eq $sourceHash) 'Source changed during staging'
        $latest = @(Get-MemberGroup $Key)
        Require ((ConvertTo-Json -InputObject $latest -Compress) -ceq (ConvertTo-Json -InputObject $group -Compress)) 'Torrent group changed during staging'
        $record.Status = 'STAGED_ONLY'
    } catch {
        $record.Status = 'FAILED_REVIEW_REQUIRED'
        $record.Error = $_.Exception.Message
        throw
    } finally {
        Write-HEVCAtomicManifest $manifest $record
    }
    Write-Host "Member staged for review: $manifest"
}

function Encode-One([object]$Candidate,[string]$SourceHash,[string]$HistoryKey) {
    $working = Join-Path $StageRoot ([string]$Candidate.EpisodeFileId)
    if (Test-Path -LiteralPath $working) {
        Write-Host "SKIP: EpisodeFile $($Candidate.EpisodeFileId) already has a staging folder. No overwrite."
        return
    }
    # Minimum 2x original free space before staging to prevent volume exhaustion.
    $drive = Get-PSDrive -Name F
    Require ($drive.Free -gt (2 * $Candidate.OriginalBytes + 2GB)) 'Insufficient free space for safe staging'
    $target = Join-Path $working 'validated.hevc.mkv'
    $status = [ordered]@{
        EpisodeFileId = $Candidate.EpisodeFileId
        StartedAt = (Get-Date).ToString('o')
        Status = 'RUNNING'
        Original = $Candidate.Source
        TorrentDownload = $Candidate.TorrentDownload
        TorrentHash = $Candidate.TorrentHash
        ShareLimitEvidence = $Candidate.ShareLimitEvidence
        EncodedFile = $target
    }
    $statusPath = Join-Path $working 'Result.json'
    $status.SourceSHA256 = $SourceHash.ToUpperInvariant()
    $status.HistoryKey = $HistoryKey
    Initialize-HEVCStage -Candidate $Candidate -SourceHash $SourceHash -HistoryKey $HistoryKey -Working $working -Manifest $status
    try {
        # Re-evaluate torrent status and hardlink just before the expensive encoding.
        $now = @(Flatten-Records (Qbit-Get "torrents/info?hashes=$($Candidate.TorrentHash)"))
        Require ($now.Count -eq 1 -and $null -ne (Get-ShareLimitReason $now[0])) 'Torrent no longer meets verified ratio-or-calendar-age policy'
        Require ((Get-Item -LiteralPath $Candidate.Source).Length -eq $Candidate.OriginalBytes) 'Original size changed'
        $links = @(Get-HardlinkPaths $Candidate.Source)
        Require ($links.Count -eq 2 -and (Get-MediaRelative $Candidate.TorrentDownload) -in $links) 'Original hardlink pair changed'
        try { [Diagnostics.Process]::GetCurrentProcess().PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { }
        Invoke-ValidatedEncode $Candidate $SourceHash $working $status
        Write-Host "PASS: Staged episode ID $($Candidate.EpisodeFileId). VMAF=$($status.VMAF), savings=$($status.SavingsPct)%"
        Write-Host 'Source library and torrent untouched. No disk space reclaimed until a separate guarded commit.'
    } catch {
        $status.Status = 'FAILED_REVIEW_REQUIRED'
        $status.Error = $_.Exception.Message
        $status.FinishedAt = (Get-Date).ToString('o')
        Write-Warning "Encoding/validation failed: $($status.Error). Source is untouched."
        throw
    } finally {
        Complete-HEVCStage -Candidate $Candidate -SourceHash $SourceHash -HistoryKey $HistoryKey -Path $statusPath -Manifest $status
    }
}
function Invoke-Run([switch]$PreviewOnly) {
    # HEVC_MULTITHREADING_V1
    $process = [Diagnostics.Process]::GetCurrentProcess()
    $process.ProcessorAffinity = [IntPtr]4095
    $process.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal
    Write-Host 'CPU BUDGET: 12 of 24 logical processors'

    $mutex = [Threading.Mutex]::new($false,'Local\MediaHEVCValidationWorker')
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne(0)
        Require $acquired 'Another media HEVC worker is already running'
        foreach ($exe in @('ffmpeg','ffprobe')) { Require ($null -ne (Get-Command $exe -ErrorAction SilentlyContinue)) "Missing $exe" }
        if (!$PreviewOnly -and !(Test-HEVCMemoryAvailable)) {return}
        if ($StandaloneId) {
            Invoke-StandaloneStage $StandaloneId -PreviewOnly:$PreviewOnly
            return
        }
        if ($MemberKey -or $NextMember) {
            Invoke-MemberStage -Key $MemberKey -PreviewOnly:$PreviewOnly -SelectNext:$NextMember
            return
        }
        Connect-Services
        $candidates = @(Get-Candidates)
        $report = [ordered]@{ Time=(Get-Date).ToString('o'); Mode= if ($PreviewOnly) {'PREVIEW'} else {'RUN_ONE_STAGED'}; CandidateCount=$candidates.Count; Candidates=@($candidates | Select-Object EpisodeFileId,TorrentName,ShareLimitEvidence,OriginalBytes,Source) }
        New-Item -ItemType Directory -Path $ReportRoot -Force | Out-Null
        $reportPath = Join-Path $ReportRoot ('Eligibility-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'.json')
        $report | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath $reportPath -Encoding utf8
        $report | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath (Join-Path $ReportRoot 'Latest.json') -Encoding utf8
        Write-Host "Eligible non-HEVC library files with stopped, limit-met torrent: $($candidates.Count)"
        foreach ($item in $candidates) { Write-Host "  EpisodeFile=$($item.EpisodeFileId), $($item.ShareLimitEvidence), $($item.TorrentName)" }
        Write-Host "Report: $reportPath"
        if (-not $PreviewOnly) {
            $history = Read-ProcessingHistory
            $selected = $null
            $selectedHash = $null
            $selectedKey = $null
            foreach ($candidate in $candidates) {
                if (Test-Path -LiteralPath (Join-Path $StageRoot ([string]$candidate.EpisodeFileId))) {
                    Write-Host "SKIP: EpisodeFile $($candidate.EpisodeFileId) has existing staging. Manual review required."
                    continue
                }
                $fingerprint = (Get-FileHash -LiteralPath $candidate.Source -Algorithm SHA256).Hash
                $key = Get-ProcessingKey -Candidate $candidate -SourceHash $fingerprint
                if ($history.ContainsKey($key)) {
                    Write-Host "SKIP: EpisodeFile $($candidate.EpisodeFileId) already recorded as $($history[$key].Status). No automatic repeat."
                    continue
                }
                $selected = $candidate
                $selectedHash = $fingerprint
                $selectedKey = $key
                break
            }
            if ($null -eq $selected) { Write-Host 'No unprocessed candidates. Nothing changed.' }
            else { Encode-One -Candidate $selected -SourceHash $selectedHash -HistoryKey $selectedKey }
        }
    } finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}
function Install-Worker {
    Require (Test-Path -LiteralPath $CredentialPath -PathType Leaf) 'Run -Mode Configure first to save qBittorrent credentials securely'
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    New-Item -ItemType Directory -Path $ReportRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $StageRoot -Force | Out-Null
    if (-not [string]::Equals([IO.Path]::GetFullPath($PSCommandPath),[IO.Path]::GetFullPath($InstalledScript),[StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $InstalledScript -Force
    }
    $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$InstalledScript+'" -Mode RunOnce'
    $action = New-HEVCBackgroundAction $arguments
    $triggers = @(0,6,12,18 | ForEach-Object { New-ScheduledTaskTrigger -Daily -At ((Get-Date).Date.AddHours($_)) })
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 5) -MultipleInstances IgnoreNew -StartWhenAvailable
    Register-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
    Disable-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName | Out-Null
    Write-Host "INSTALLED DISABLED: $TaskName"
    Write-Host 'Schedule: 00:00, 06:00, 12:00, 18:00 local time, while logged in.'
    Write-Host 'SAFE MODE: validated staging only. No library replacement or torrent deletion.'
    Write-Host "Reports: $ReportRoot"
    Write-Host "Staged encodes: $StageRoot"
}
try {
    switch ($Mode) {
        'Configure' { Connect-Services -SaveCredential; Write-Host 'CONFIGURATION COMPLETE. Run -Mode Preview next.' }
        'Preview' { Invoke-Run -PreviewOnly }
        'RunOnce' {
            $awacRoot='C:\Program Files\AWAC'
            $awacPython=Join-Path $awacRoot '.venv\Scripts\python.exe'
            $awacHook=Join-Path $awacRoot 'worker_hook.py'
            $awacDb=Join-Path $awacRoot 'hevc.db'
            $awacReply=& $awacPython $awacHook $awacDb enter hevc-validation
            if ($LASTEXITCODE -ne 0) { throw 'AWAC HEVC admission unavailable' }
            $awacAdmission=$awacReply | ConvertFrom-Json -ErrorAction Stop
            if ($awacAdmission.admitted -eq $false) { Write-Host 'DEFERRED: AWAC HEVC admission closed'; return }
            if ($awacAdmission.admitted -ne $true -or $awacAdmission.token -cnotmatch '^[0-9a-f]{32}$') { throw 'Invalid AWAC HEVC admission' }
            try {
                Invoke-Run
            } finally {
                $awacReply=& $awacPython $awacHook $awacDb leave hevc-validation $awacAdmission.token
                if ($LASTEXITCODE -ne 0) { throw 'AWAC HEVC ticket release failed' }
                if (($awacReply | ConvertFrom-Json -ErrorAction Stop).released -ne $true) { throw 'AWAC HEVC release not confirmed' }
            }
        }
        'Install' { Install-Worker }
        'History' {
            $events = Read-ProcessingHistory
            Write-Host "History: $HistoryPath"
            Write-Host "Tracked source versions: $($events.Count)"
            foreach ($item in $events.Values) {
                [pscustomobject]@{ EpisodeFileId=$item.EpisodeFileId; Status=$item.Status; Source=$item.Source; SHA256=$item.SourceSHA256; Updated=$item.TimeUtc }
            }
        }
        'Status' {
            Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -ErrorAction SilentlyContinue | Select-Object TaskName,State
            if (Test-Path (Join-Path $ReportRoot 'Latest.json')) { Get-Content (Join-Path $ReportRoot 'Latest.json') }
            Get-ChildItem -LiteralPath $StageRoot -Filter 'Result.json' -Recurse -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }
        }
    }
} catch { Write-Error "HEVC WORKER STOPPED: $($_.Exception.Message)"; exit 1 }
