<#
.SYNOPSIS
Select the streams to retain when processing a library video.
.DESCRIPTION
Keep video, attachments, Japanese, Arabic, English and unidentified tracks. Distinguish signs and honorific subtitles when comparing replacements. Stop if no permitted audio remains.
.EXAMPLE
Get-HEVCStreams $probe
.NOTES
Name: HEVCStreamPolicy.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Imported by the encoder and commit validator
Trigger: Source inspection
Parameters: Probe is required, with no default
Dependencies: PowerShell 7 and ffprobe
Permissions: Read access to probe data
Inputs: Parsed ffprobe JSON with streams
Outputs: Probe metadata, ordered stream records or missing track labels
Logging: Caller log
ExitCodes: Throws on a missing audio fallback
SideEffects: None
Recovery: Review track metadata before retrying
#>
function Get-HEVCMediaProbe([string]$Path) {
    $before=Get-Item -LiteralPath $Path -ErrorAction Stop
    $probe=& ffprobe -v error -threads 1 -show_entries stream=index,codec_type,codec_name,channels:stream_disposition=attached_pic,forced,comment,hearing_impaired,visual_impaired:stream_tags=language,title -of json -i $before.FullName | ConvertFrom-Json -ErrorAction Stop
    $after=Get-Item -LiteralPath $Path -ErrorAction Stop
    if($LASTEXITCODE -ne 0 -or !$probe.streams -or $before.Length -ne $after.Length -or $before.LastWriteTimeUtc -ne $after.LastWriteTimeUtc){
        throw 'A protected file changed or could not be read during inspection'
    }
    $probe
}

function Get-HEVCTrackLanguage($Stream) {
    $language=''
    if($Stream.PSObject.Properties['tags'] -and $Stream.tags -and $Stream.tags.PSObject.Properties['language']){
        $language=([string]$Stream.tags.language).Trim().ToLowerInvariant()
    }
    switch (($language -split '[-_]')[0]) {
        'ja' {'jpn'}
        {$_ -in 'en','enm'} {'eng'}
        {$_ -in 'ar','arb'} {'ara'}
        '' {'und'}
        default {$_}
    }
}

function Get-HEVCStreams($Probe) {
    $kept=foreach($stream in $Probe.streams) {
        if($stream.codec_type -in 'audio','subtitle') {
            if((Get-HEVCTrackLanguage $stream) -notin 'jpn','eng','ara','und','mul','zxx','unk'){continue}
        }
        $stream
    }
    if(!@($kept | Where-Object codec_type -eq 'audio').Count){throw 'No permitted audio would remain. Original held for review.'}
    $kept
}

function Get-HEVCTrackLabels($Probe) {
    foreach($stream in Get-HEVCStreams $Probe){
        if($stream.codec_type -notin 'audio','subtitle'){continue}
        $label=$stream.codec_type+'-'+(Get-HEVCTrackLanguage $stream)
        if($stream.codec_type -eq 'subtitle' -and $stream.PSObject.Properties['tags'] -and
                $stream.tags -and $stream.tags.PSObject.Properties['title']){
            if($stream.tags.title -match '\bsigns\b'){$label+='-signs'}
            if($stream.tags.title -match '\bhonorifics?\b'){$label+='-honorifics'}
        }
        foreach($flag in 'forced','comment','hearing_impaired','visual_impaired'){
            if($stream.disposition.$flag){$label+='-'+$flag}
        }
        if($stream.codec_type -eq 'audio'){$label+='-'+$stream.channels}
        $label
    }
}

function Get-HEVCMissingTracks($Original,$Replacement) {
    $available=[Collections.Generic.List[string]]::new()
    foreach($label in Get-HEVCTrackLabels $Replacement){$available.Add($label)}
    foreach($label in Get-HEVCTrackLabels $Original){
        if(!$available.Remove($label)){$label}
    }
}
