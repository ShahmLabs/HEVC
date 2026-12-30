<#
.SYNOPSIS
Select the streams to retain when processing a library video.
.DESCRIPTION
Retain every stream, including all audio and subtitle languages. Distinguish signs and honorific subtitles when comparing replacements. Hold missing audio and ambiguous track languages for review.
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
function Read-HEVCVmaf([string]$Path) {
    # Read the full report without materializing a PowerShell object for every frame.
    $stream=[IO.File]::OpenRead($Path)
    try {
        $report=[System.Text.Json.JsonDocument]::Parse($stream)
        try {
            $rootElement=$report.RootElement
            $frames=$rootElement.GetProperty('frames').GetArrayLength()
            $score=$rootElement.GetProperty('pooled_metrics').GetProperty('vmaf').GetProperty('mean').GetDouble()
            if ($frames -eq 0) { throw 'VMAF report contains no matched frames' }
            if (![double]::IsFinite($score) -or $score -lt 0 -or $score -gt 100) { throw 'Missing or invalid VMAF score' }
            [pscustomobject]@{MatchedFrames=$frames;Score=$score}
        } finally { $report.Dispose() }
    } finally { $stream.Dispose() }
}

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

function Test-HEVCAmbiguousTracks($Probe) {
    foreach($stream in $Probe.streams){
        if($stream.codec_type -notin 'audio','subtitle'){continue}
        $language=Get-HEVCTrackLanguage $stream
        if($language -notmatch '^[a-z]{2,3}$' -or $language -in 'und','mul','zxx','mis'){return $true}
    }
    return $false
}

function Get-HEVCStreams($Probe,[switch]$ForComparison) {
    $kept=$Probe.streams
    if(!@($kept | Where-Object codec_type -eq 'audio').Count){throw 'No permitted audio would remain. Original held for review.'}
    if(!$ForComparison -and (Test-HEVCAmbiguousTracks $Probe)){throw 'Ambiguous track language. Original held for review.'}
    $kept
}

function Get-HEVCTrackLabels($Probe) {
    foreach($stream in Get-HEVCStreams $Probe -ForComparison){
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
    if((Test-HEVCAmbiguousTracks $Original) -or (Test-HEVCAmbiguousTracks $Replacement)){'ambiguous-language'}
    $available=[Collections.Generic.List[string]]::new()
    foreach($label in Get-HEVCTrackLabels $Replacement){$available.Add($label)}
    foreach($label in Get-HEVCTrackLabels $Original){
        if(!$available.Remove($label)){$label}
    }
}
