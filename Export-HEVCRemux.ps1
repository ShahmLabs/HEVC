<#
.SYNOPSIS
Export a verified Matroska copy with the HEVC language policy applied.
.DESCRIPTION
Copy streams without encoding. Check retained packet payloads and timing, track metadata, attachments and chapters before publishing a staged file. Never replace the library or change a torrent.
.PARAMETER Source
Existing library MKV file. Required.
.PARAMETER Directory
Working directory on D or under HEVC staging. Must be empty when exporting.
.PARAMETER VerifyOnly
Check the existing Remux.mkv against the source without writing files. Off by default.
.EXAMPLE
.\Export-HEVCRemux.ps1 -Source $episode -Directory $work
.NOTES
Name: Export-HEVCRemux.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Manual offline export
Trigger: Operator review of a remux candidate
Parameters: Source and Directory are mandatory. VerifyOnly is off by default.
Dependencies: PowerShell 7, ffprobe, ffmpeg and HEVCStreamPolicy.ps1
Permissions: Read the library file and write a new file in the working directory
Inputs: One local Matroska file
Outputs: Remux.mkv and a summary of removed tracks and file sizes
Logging: Console diagnostics
ExitCodes: Returns on success and throws on any mismatch
SideEffects: Writes a staged file. A failed check can leave Remux.partial.mkv for review.
Recovery: Retain the original, inspect the failed export and retry in an empty directory.
#>
#requires -Version 7
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$Directory,
    [switch]$VerifyOnly
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')

function Read-RemuxMetadata([string]$Path) {
    $json=& ffprobe -v error -threads 1 -show_streams -show_chapters -show_data_hash sha256 -of json -i $Path
    if($LASTEXITCODE){throw 'Unable to inspect Matroska metadata'}
    $json | ConvertFrom-Json -Depth 30
}

function Get-RemuxPacketDigest([string]$Path,$Streams) {
    $media=@($Streams|Where-Object codec_type -in 'audio','video','subtitle')
    $maps=foreach($s in $media){'-map';"0:$($s.index)"}
    # Hash the framehash output as a stream so packet timestamps and durations are checked in bounded memory.
    $start=[Diagnostics.ProcessStartInfo]::new((Get-Command ffmpeg -CommandType Application | Select-Object -First 1).Source)
    $start.UseShellExecute=$false
    $start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true
    $options=@('-nostdin','-v','error','-xerror','-abort_on','empty_output','-copyts','-threads','1','-i',$Path)+$maps+
        @('-c','copy','-copytb','1','-f','framehash','-hash','sha256','-')
    foreach($arg in $options){$start.ArgumentList.Add($arg)}
    $proc=[Diagnostics.Process]::Start($start)
    try {
        $digest=Get-FileHash -InputStream $proc.StandardOutput.BaseStream -Algorithm SHA256
        $proc.WaitForExit()
        if($proc.ExitCode -ne 0 -or !$digest.Hash){throw 'Packet hashing failed'}
        $digest.Hash
    } finally {$proc.Dispose()}
}

$inputFile=Get-Item -LiteralPath $Source
$work=Get-Item -LiteralPath $Directory -Force
if($inputFile.PSIsContainer -or $inputFile.Extension -ne '.mkv' -or !$work.PSIsContainer -or
   $work.FullName -notmatch '^(D:\\|F:\\Media\\HEVC\\Staging\\)' -or (!$VerifyOnly -and (Get-ChildItem -LiteralPath $work.FullName -Force))){
    throw 'Expected an MKV and a valid working directory, empty for export'
}
for($parent=$work;$parent;$parent=$parent.Parent){
    if($parent.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Linked staging directory'}
}
$partial=Join-Path $work.FullName 'Remux.partial.mkv'
$final=Join-Path $work.FullName 'Remux.mkv'
$before=Read-RemuxMetadata $inputFile.FullName
$keep=@(Get-HEVCStreams $before)
$removed=$before.streams.Count-$keep.Count
if($removed -le 0){throw 'No tracks to remove'}
if(@($keep|Where-Object {$_.codec_type -eq 'video' -and !$_.disposition.attached_pic}).Count -ne 1){
    throw 'Expected one playable video track'
}
if($VerifyOnly){
    $partial=$final
    $outputFile=Get-Item -LiteralPath $final -Force -ErrorAction Stop
    if($outputFile.PSIsContainer -or ($outputFile.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Invalid remux output'}
}else{
    $maps=foreach($s in $keep){'-map';"0:$($s.index)"}
    & ffmpeg -nostdin -n -v error -xerror -copyts -threads 1 -i $inputFile.FullName @maps -map_chapters 0 -c copy -default_mode passthrough -avoid_negative_ts disabled $partial
    if($LASTEXITCODE){throw 'Remux failed'}
}
$after=Read-RemuxMetadata $partial
if($after.streams.Count -ne $keep.Count){throw 'Stream count changed'}
for($i=0;$i -lt $keep.Count;$i++){
    $old=$keep[$i]
    $new=$after.streams[$i]
    foreach($key in 'codec_type','codec_name','extradata_hash','channels','width','height','time_base','start_pts'){
        if($old.$key -cne $new.$key){throw "Stream $i changed $key"}
    }
    foreach($key in 'language','title','filename','mimetype'){
        if($old.tags.$key -cne $new.tags.$key){throw "Stream $i changed tag $key"}
    }
    if($old.codec_type -eq 'attachment' -and !$old.extradata_hash){throw 'Unable to verify attachment'}
    if(($old.disposition|ConvertTo-Json -Compress) -cne ($new.disposition|ConvertTo-Json -Compress)){
        throw "Stream $i disposition changed"
    }
}
if(($before.chapters|ConvertTo-Json -Depth 5 -Compress) -cne ($after.chapters|ConvertTo-Json -Depth 5 -Compress)){
    throw 'Chapters changed'
}
if((Get-RemuxPacketDigest $inputFile.FullName $keep) -cne (Get-RemuxPacketDigest $partial $after.streams)){
    throw 'Retained packet payloads or timing differ'
}
$current=Get-Item -LiteralPath $inputFile.FullName
if($inputFile.Length -ne $current.Length -or $inputFile.LastWriteTimeUtc -ne $current.LastWriteTimeUtc){
    throw 'Source changed during export'
}
if(!$VerifyOnly){[IO.File]::Move($partial,$final)}
[pscustomobject]@{Source=$inputFile.FullName;Path=$final;Kept=$keep.Count;Removed=$removed;BeforeBytes=$inputFile.Length;AfterBytes=(Get-Item -LiteralPath $final).Length}
