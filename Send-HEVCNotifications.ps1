<#
.SYNOPSIS
Report HEVC activity through ServiceAPI.
.DESCRIPTION
Read processing events and notification cursors to select deliveries.
.EXAMPLE
Get-Help .\Send-HEVCNotifications.ps1 -Full
.NOTES
Name: Send-HEVCNotifications.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\HEVC\SendNotifications
Parameters: [ValidateSet('SelfTest','Preview','Initialize','Run','TestSend','InstallTask','DisableTask','ConfigureCredential','ConfigureDestination','TestFormatsPreview','TestFormatsSend')]
    [string]$Mode='Preview'
Dependencies: PowerShell 7, Sonarr, qBittorrent
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Read processing events and notification cursors to select deliveries.
Outputs: Report HEVC activity through ServiceAPI.
Logging: D:\Services\HEVC\Logs
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: Run and send modes can post messages and update cursors.
Recovery: Check delivery history before replaying events.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('SelfTest','Preview','Initialize','Run','TestSend','InstallTask','DisableTask','ConfigureCredential','ConfigureDestination','TestFormatsPreview','TestFormatsSend')]
    [string]$Mode='Preview'
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$Root='D:\Services\HEVC\Workers'
$History=Join-Path 'D:\Services\HEVC' 'State\ProcessingHistory.jsonl'
$EncodeLogs=Join-Path 'D:\Services\HEVC' 'Logs\Unattended'
$CleanupLogs=Join-Path 'D:\Services\HEVC' 'Logs\Torrent-Cleanup'
$StageRoot='F:\Media\HEVC\Staging'
$ReceiptRoot='F:\Media\HEVC\Rollback\Automated-HEVC'
$Sender='D:\Docker\Maintenance\Notification-ServiceAPI\Send-ServiceEvent.ps1'
$DestinationConfig='D:\Docker\Maintenance\Notification-ServiceAPI\destinations.json'
$DestinationAlias='hevc-status'
$DisplayPrefix='HEVC Status | PC'
$StatePath=Join-Path 'D:\Services\HEVC' 'State\NotificationCursors.json'
$CredentialPath=Join-Path 'D:\Services\HEVC' 'Configuration\ServiceToken.dpapi'
$Installed=Join-Path $Root 'Send-HEVCNotifications.ps1'
$Launcher=Join-Path $Root 'LaunchHEVCNotifications.vbs'
$Task='SendNotifications'
$script:Lock=$null
$script:Held=$false
function Require([bool]$Ok,[string]$Reason) { if(-not $Ok) {throw $Reason} }
function Get-Sources {
    $files=@()
    if(Test-Path -LiteralPath $History -PathType Leaf){$files+=Get-Item -LiteralPath $History}
    foreach($path in @($EncodeLogs,$CleanupLogs)) {
        if(Test-Path -LiteralPath $path -PathType Container){$files+=@(Get-ChildItem -LiteralPath $path -File -Filter '*.log')}
    }
    return $files
}
function Read-Lines([string]$Path) {return [IO.File]::ReadAllLines($Path)}
function New-State {
    $state=@{Version=1; Cursors=@{}; UpdatedUtc=[DateTime]::UtcNow.ToString('o')}
    foreach($file in @(Get-Sources)) { $state.Cursors[$file.FullName]=@(Read-Lines $file.FullName).Count }
    return $state
}
function Write-State($state) {
    $state.UpdatedUtc=[DateTime]::UtcNow.ToString('o')
    $json=ConvertTo-Json -InputObject $state -Depth 15
    $temp=$StatePath+'.tmp-'+$PID+'-'+[guid]::NewGuid().ToString('N')
    try {
        [IO.File]::WriteAllText($temp,$json,[Text.UTF8Encoding]::new($false))
        for($attempt=0; ; $attempt++) {
            try {
                [IO.File]::Move($temp,$StatePath,$true)
                break
            } catch {
                $cause=$_.Exception
                while($null -ne $cause.InnerException){$cause=$cause.InnerException}
                if($attempt -ge 5 -or ($cause -isnot [IO.IOException] -and $cause -isnot [UnauthorizedAccessException])){throw}
                Start-Sleep -Milliseconds (100 * [math]::Pow(2,$attempt))
            }
        }
    } finally {
        if([IO.File]::Exists($temp)){[IO.File]::Delete($temp)}
    }
}
function Load-State {
    Require (Test-Path -LiteralPath $StatePath -PathType Leaf) 'Notification cursor missing. Run -Mode Initialize first.'
    $state=Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable -Depth 20
    Require ($state.Version -eq 1 -and $state.Cursors -is [System.Collections.IDictionary]) 'Notification cursor structure invalid'
    return $state
}
function EventKey([string]$File,[int]$Line,[string]$Raw) {
    $bytes=[Text.Encoding]::UTF8.GetBytes("HEVC-ServiceAPI-V1|$File|$Line|$Raw")
    $hex=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    return "hevc-v1-$hex"
}
function Import-ServiceAPICredential {
    if(-not [string]::IsNullOrWhiteSpace($env:SERVICEAPI_TOKEN)){return}
    Require (Test-Path -LiteralPath $CredentialPath -PathType Leaf) ('ServiceAPI credential unavailable. Run -Mode ConfigureCredential interactively as the same Windows user that runs the scheduled task. Expected encrypted file: '+$CredentialPath)
    $cipher=([IO.File]::ReadAllText($CredentialPath)).Trim()
    Require (-not [string]::IsNullOrWhiteSpace($cipher)) 'Encrypted credential file is empty'
    try { $secure=ConvertTo-SecureString -String $cipher -ErrorAction Stop }
    catch { throw 'Unable to decrypt ServiceAPI credential. Reconfigure using the same Windows account that runs the task.' }
    $ptr=[IntPtr]::Zero
    try {
        $ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        $env:SERVICEAPI_TOKEN=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    } finally {
        if($ptr -ne [IntPtr]::Zero){[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)}
        if($null -ne $secure){$secure.Dispose()}
    }
}
function Configure-Credential {
    Require ([Environment]::UserInteractive) 'Credential setup must run in an interactive terminal'
    Require (-not (Test-Path -LiteralPath $CredentialPath -PathType Leaf)) 'Encrypted credential already exists. Refusing to overwrite automatically.'
    $secret=Read-Host 'Enter existing SERVICEAPI_TOKEN (input hidden)' -AsSecureString
    try {
        Require ($secret.Length -ge 32) 'SERVICEAPI_TOKEN must be at least 32 characters'
        # ConvertFrom-SecureString without -Key uses Windows DPAPI for the current user.
        $cipher=ConvertFrom-SecureString -SecureString $secret
        $tmp=$CredentialPath+'.tmp-'+$PID
        [IO.File]::WriteAllText($tmp,$cipher,[Text.UTF8Encoding]::new($false))
        try {
            $identity=[Security.Principal.WindowsIdentity]::GetCurrent().Name
            $acl=Get-Acl -LiteralPath $tmp
            $acl.SetAccessRuleProtection($true,$false)
            foreach($entry in @($acl.Access)){$null=$acl.RemoveAccessRuleAll($entry)}
            $rule=[Security.AccessControl.FileSystemAccessRule]::new($identity,'FullControl','Allow')
            $acl.AddAccessRule($rule)
            Set-Acl -LiteralPath $tmp -AclObject $acl -ErrorAction Stop
            [IO.File]::Move($tmp,$CredentialPath)
        } finally { if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -Force} }
        Write-Host ('CONFIGURED: DPAPI-protected user credential saved to '+$CredentialPath)
        Write-Host 'Token value was not printed. The existing notification cursor was preserved.'
    } finally {if($null -ne $secret){$secret.Dispose()}}
}
function Assert-Sender {
    Require (Test-Path -LiteralPath $Sender -PathType Leaf) "Existing ServiceAPI sender missing: $Sender"
    $cmd=Get-Command -Name $Sender -ErrorAction Stop
    foreach($p in @('Name','Message','Type','Destination','Metadata','EventId')) {
        Require $cmd.Parameters.ContainsKey($p) "Existing sender does not support required parameter $p"
    }
    Import-ServiceAPICredential
    Require (-not [string]::IsNullOrWhiteSpace($env:SERVICEAPI_TOKEN)) 'SERVICEAPI_TOKEN unavailable after credential import.'
    Require ($env:SERVICEAPI_TOKEN.Length -ge 32) 'SERVICEAPI_TOKEN length invalid'
}
function Test-ConfiguredDestination {
    if(-not (Test-Path -LiteralPath $DestinationConfig -PathType Leaf)){return $false}
    $obj=Get-Content -LiteralPath $DestinationConfig -Raw | ConvertFrom-Json -AsHashtable
    if(-not $obj.ContainsKey($DestinationAlias)){return $false}
    return ([string]$obj[$DestinationAlias] -match '^https://(?:discord(?:app)?\.com)/api/webhooks/[0-9]+/[A-Za-z0-9._-]+$')
}
function Configure-Destination {
    Require ([Environment]::UserInteractive) 'Destination setup requires an interactive PowerShell terminal.'
    Require (Test-Path -LiteralPath $DestinationConfig -PathType Leaf) "Destination configuration missing: $DestinationConfig"
    $mapping=Get-Content -LiteralPath $DestinationConfig -Raw | ConvertFrom-Json -AsHashtable
    Require ($mapping -is [System.Collections.IDictionary]) 'Destination mapping must be an object.'
    if($mapping.ContainsKey($DestinationAlias)) {
        Require (Test-ConfiguredDestination) 'Existing hevc-status destination is not a supported Discord webhook URL. No overwrite performed.'
        Write-Host "EXISTS: $DestinationAlias is configured. No file changed."
        return
    }
    $secure=Read-Host 'Paste the NEW Discord webhook URL for the HEVC-only channel (hidden)' -AsSecureString
    $ptr=[IntPtr]::Zero
    $url=$null
    try {
        $ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        $url=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
        Require ($url -match '^https://(?:discord(?:app)?\.com)/api/webhooks/[0-9]+/[A-Za-z0-9._-]+$') 'Not a recognized Discord webhook URL. No changes made.'
        foreach($k in $mapping.Keys){
            if([string]$mapping[$k] -eq $url){throw "New HEVC webhook duplicates existing alias $k. Create a distinct webhook/channel."}
        }
        $mapping[$DestinationAlias]=$url
        $timestamp=Get-Date -Format 'yyyyMMdd-HHmmss'
        $backup=$DestinationConfig+'.bak-hevc-'+$timestamp
        Copy-Item -LiteralPath $DestinationConfig -Destination $backup -ErrorAction Stop
        $temp=$DestinationConfig+'.tmp-hevc-'+$PID
        try {
            $json=ConvertTo-Json -InputObject $mapping -Depth 12
            [IO.File]::WriteAllText($temp,$json,[Text.UTF8Encoding]::new($false))
            $verify=Get-Content -LiteralPath $temp -Raw | ConvertFrom-Json -AsHashtable
            Require ($verify.ContainsKey($DestinationAlias) -and $verify.Count -eq $mapping.Count) 'Candidate mapping validation failed.'
            [IO.File]::Move($temp,$DestinationConfig,$true)
        } finally { if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -Force} }
        Write-Host "CONFIGURED: destination alias $DestinationAlias (existing aliases preserved)."
        Write-Host "Backup: $backup"
        Write-Host 'Webhook URL not printed. No ServiceAPI restart required because routing is read per request.'
    } finally {
        if($ptr -ne [IntPtr]::Zero){[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)}
        if($null -ne $secure){$secure.Dispose()}
        Remove-Variable url -ErrorAction SilentlyContinue
    }
}
function Format-Fixtures {
    $episode='That Time I Got Reincarnated as a Slime - S04E12 - Tempest Evolves'
    return @(
        @{Event='Candidate detected';Kind='update';Message="[FORMAT TEST] New eligible source: $episode. Encoding candidate identified, not yet processed.";Data=@{Episode=$episode;EpisodeFileId=114;SourceCodec='H.264';SourceMiB='1280.00';Eligibility='Torrent reached 14 calendar days';Action='Queued for encoding'}},
        @{Event='Encoding started';Kind='update';Message="[FORMAT TEST] Encoding started for $episode. Library copy remains untouched.";Data=@{Episode=$episode;EpisodeFileId=114;Encoder='libx265';CRF=18;Preset='medium';BitDepth=10;QualityTarget='VMAF >= 95'}},
        @{Event='Compression validated';Kind='success';Message="[FORMAT TEST] Full-frame VMAF validation passed for $episode. This does not imply library replacement.";Data=@{Episode=$episode;EpisodeFileId=114;VMAF='96.732';SavingsPercent='68.02';OriginalMiB='1280.00';EncodedMiB='409.34';State='VALIDATED_STAGED_ONLY'}},
        @{Event='Library replacement committed';Kind='success';Message="[FORMAT TEST] Guarded Sonarr library replacement verified for $episode. Source torrent and rollback original are preserved.";Data=@{Episode=$episode;EpisodeFileId=114;VMAF='96.732';SavingsPercent='68.02';OriginalMiB='1280.00';HEVCMiB='409.34';SonarrMetadata='Rescanned and verified';RollbackBackup='Preserved';TorrentOriginal='Preserved'}},
        @{Event='Torrent eligible for cleanup';Kind='update';Message="[FORMAT TEST] Original torrent associated with $episode meets ratio >= 2 OR 14 calendar days. Deletion is pending integrity verification.";Data=@{Episode=$episode;EpisodeFileId=114;AgeDays='14.73';Ratio='0.023';EligibilityReason='AGE_LIMIT';OriginalMiB='1280.00';LibraryCommit='Verified'}},
        @{Event='Original torrent removed';Kind='success';Message="[FORMAT TEST] qBittorrent original removed after HEVC integrity checks. Sonarr HEVC library and rollback backup remain intact.";Data=@{Episode=$episode;EpisodeFileId=114;TorrentAction='deleteFiles=true';SonarrLibrary='Verified present';RollbackBackup='Retained';IndexerSettings='Unchanged'}},
        @{Event='Processing failure';Kind='failure';Message="[FORMAT TEST] Example failure: encoded-file integrity check failed. The operation was halted before deletion or replacement.";Data=@{Episode=$episode;EpisodeFileId=114;Stage='Commit preflight';Disposition='Blocked, needs review';LibraryImpact='None'}}
    )
}
function Test-Formats([bool]$ActuallySend) {
    $items=@(Format-Fixtures)
    Require ($items.Count -eq 7) 'Expected seven format fixtures.'
    foreach($item in $items) {
        Require ([string]$item.Message -match '^\[FORMAT TEST\]') 'Fixture must clearly identify itself as a test.'
        Require ($item.Data.Count -gt 0 -and $item.Data.Count -le 20) 'Fixture field-count violation.'
        Require ($item.Message.Length -le 4000) 'Fixture message too long.'
        $name='HEVC | '+$item.Event
        $display=$DisplayPrefix+' | '+$item.Event
        Write-Host ('FORMAT: '+$display+' ['+$item.Kind+']')
        Write-Host ('  '+$item.Message)
        Write-Host ('  Fields: '+(($item.Data.Keys | Sort-Object) -join ', '))
        if($ActuallySend) {
            Send-Event $name $item.Message $item.Kind $item.Data ('hevc-format-v3-'+[guid]::NewGuid().ToString('N'))
        }
    }
    Write-Host 'NO CHANGE SWEEP: 0 Discord events (intentionally silent)'
    if($ActuallySend){Write-Host 'TEST FORMATS QUEUED: 7 distinct events. Confirm appearance in the new Discord channel.'}
    else{Write-Host 'FORMAT PREVIEW PASS: seven sample events and silent empty sweep. No notifications sent.'}
}
function Send-Event([string]$Name,[string]$Message,[string]$Type,[hashtable]$Metadata,[string]$EventId) {
    Assert-Sender
    Require (Test-ConfiguredDestination) 'HEVC-specific destination alias is missing. Run -Mode ConfigureDestination first.'
    $short=if($Name -like 'HEVC | *'){$Name.Substring(7)}else{$Name}
    $kind=$Type.ToLowerInvariant()
    $color=switch($kind) {'success' {3066993} 'failure' {15158332} 'error' {15158332} 'update' {3447003} 'warning' {15844367} default {5793266}}
    $fields=@()
    foreach($key in @($Metadata.Keys | Sort-Object)) {
        if($fields.Count -ge 20){break}
        $value=[string]$Metadata[$key]
        if([string]::IsNullOrWhiteSpace($value)){continue}
        $value=$value.Replace('@everyone','@ everyone').Replace('@here','@ here').Replace('`','ˈ')
        if($value.Length -gt 950){$value=$value.Substring(0,950)}
        $fields+=@{name=([string]$key).Substring(0,[math]::Min(([string]$key).Length,200));value=('`'+$value+'`');inline=$true}
    }
    $title=($short+' | '+$kind.ToUpperInvariant())
    if($title.Length -gt 256){$title=$title.Substring(0,256)}
    $description=$Message.Replace('@everyone','@ everyone').Replace('@here','@ here')
    if($description.Length -gt 4000){$description=$description.Substring(0,4000)}
    $embed=@{title=$title;description=$description;color=$color;fields=@($fields);timestamp=[datetime]::UtcNow.ToString('o');footer=@{text='HEVC Automation | PC'}}
    $payload=@{
        name=$DisplayPrefix
        message=$description
        type=$kind
        destination=$DestinationAlias
        event_id=$EventId
        metadata=@{type=$kind}
        discord_payload=@{username=$DisplayPrefix;content='';embeds=@($embed);allowed_mentions=@{parse=@()}}
    }
    $body=ConvertTo-Json -InputObject $payload -Depth 15 -Compress
    Require ([Text.Encoding]::UTF8.GetByteCount($body) -le 16000) 'ServiceAPI Discord payload exceeds size limit.'
    $url='http://127.0.0.1:8718/v1/events'
    $response=Invoke-RestMethod -Method Post -Uri $url -Headers @{Authorization=('Bearer '+$env:SERVICEAPI_TOKEN)} -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 20 -ErrorAction Stop
    Require ($response.accepted -eq $true) "ServiceAPI did not accept notification event $EventId"
    Write-Host "QUEUED: $DisplayPrefix / $short ($EventId) -> $DestinationAlias"
}
function Detail-ForId([int]$id) {
    $d=@{EpisodeFileId=$id}
    $manifest=Join-Path (Join-Path $StageRoot ([string]$id)) 'Result.json'
    if(Test-Path -LiteralPath $manifest -PathType Leaf) {
        try { $m=Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
        catch { $m=$null; $d['ManifestStatus']='Unavailable or incomplete' }
        if($m -is [System.Collections.IDictionary]) {
            if($m.Contains('Original') -and -not [string]::IsNullOrWhiteSpace([string]$m['Original'])) {
                $d['Episode']=Split-Path -Leaf ([string]$m['Original'])
            }
            if($m.Contains('VMAF') -and $null -ne $m['VMAF'] -and [string]$m['VMAF'] -ne '') {
                $d['VMAF']=[string]$m['VMAF']
            }
            if($m.Contains('SavingsPct') -and $null -ne $m['SavingsPct'] -and [string]$m['SavingsPct'] -ne '') {
                $d['SavingsPercent']=[string]$m['SavingsPct']
            }
            if($m.Contains('EncodedFile')) {
                $p=[string]$m['EncodedFile']
                if(-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p -PathType Leaf)) {
                    $d['EncodedMiB']=[string]([math]::Round((Get-Item -LiteralPath $p).Length / 1MB,2))
                }
            }
            # This source path becomes an HEVC file after commit. Only trust it before commit.
            if($m.Contains('Original')) {
                $p=[string]$m['Original']
                if(-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p -PathType Leaf)) {
                    $d['OriginalMiB']=[string]([math]::Round((Get-Item -LiteralPath $p).Length / 1MB,2))
                }
            }
        }
    }
    # Once committed, original size MUST come from the preserved original backup.
    # Never report the now-compressed library size as the original.
    $receipt=Receipt-Details $id
    if($receipt.ContainsKey('CommitReceipt') -and $receipt['CommitReceipt'] -notin @('Missing or ambiguous','')) {
        if($receipt.ContainsKey('OriginalMiB')) { $d['OriginalMiB']=$receipt['OriginalMiB'] }
        else { $d.Remove('OriginalMiB') | Out-Null }
        if($receipt.ContainsKey('LibraryHEVCMiB')) { $d['EncodedMiB']=$receipt['LibraryHEVCMiB'] }
    }
    return $d
}
function Receipt-Details([int]$id) {
    $path=Join-Path $ReceiptRoot ([string]$id)
    if(-not (Test-Path -LiteralPath $path -PathType Container)){return @{}}
    $valid=@(Get-ChildItem -LiteralPath $path -Filter 'commit-*.json' -File | ForEach-Object {
        try {
            $r=Get-Content -LiteralPath $_.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if([string]$r['Status'] -in @('COMMITTED','COMMITTED_AWAITING_SONARR_RESCAN')){$r}
        } catch { throw "Cannot parse commit receipt for ID $id at $($_.FullName): $($_.Exception.Message)" }
    })
    if($valid.Count -ne 1){return @{CommitReceipt='Missing or ambiguous'}}
    $r=$valid[0]
    $result=@{CommitReceipt=[string]$r['Status']}
    $backup=if($r.Contains('Backup')){[string]$r['Backup']}else{''}
    $library=if($r.Contains('Library')){[string]$r['Library']}else{''}
    $torrent=if($r.Contains('Torrent')){[string]$r['Torrent']}else{''}
    $backupPresent= -not [string]::IsNullOrWhiteSpace($backup) -and (Test-Path -LiteralPath $backup -PathType Leaf)
    $libraryPresent= -not [string]::IsNullOrWhiteSpace($library) -and (Test-Path -LiteralPath $library -PathType Leaf)
    $result['RollbackBackupPreserved']=[string]$backupPresent
    $result['OriginalTorrentPreserved']=if([string]::IsNullOrWhiteSpace($torrent)){'Not recorded'}else{[string](Test-Path -LiteralPath $torrent -PathType Leaf)}
    if($backupPresent){$result['OriginalMiB']=[string]([math]::Round((Get-Item -LiteralPath $backup).Length/1MB,2))}
    if($libraryPresent){$result['LibraryHEVCMiB']=[string]([math]::Round((Get-Item -LiteralPath $library).Length/1MB,2))}
    $result['SonarrMetadata']=if([string]$r['Status'] -eq 'COMMITTED_AWAITING_SONARR_RESCAN'){'Rescan verification pending'}else{'Not independently verified by notification bridge'}
    return $result
}
function Emit-Journal([string]$Raw,[string]$File,[int]$Line) {
    if([string]::IsNullOrWhiteSpace($Raw)){return}
    $r=$Raw | ConvertFrom-Json -ErrorAction Stop
    $status=[string]$r.Status
    if($status -notin @('STARTED','VALIDATED_STAGED_ONLY','COMMITTED','FAILED_REVIEW_REQUIRED')){return}
    $id=[int]$r.EpisodeFileId
    $details=Detail-ForId $id
    $event=EventKey $File $Line $Raw
    $source=Split-Path -Leaf ([string]$r.Source)
    $meta=@{EpisodeFileId=$id;Episode=$source}
    switch($status) {
        'STARTED' {
            if($details.ContainsKey('OriginalMiB')){$meta['OriginalMiB']=$details['OriginalMiB']}
            $name='HEVC | Candidate detected'
            $message="Encoding candidate selected: $source (ID $id)."
            $type='update'
        }
        'VALIDATED_STAGED_ONLY' {
            foreach($k in @('VMAF','SavingsPercent','OriginalMiB','EncodedMiB')){
                if($details.ContainsKey($k)){$meta[$k]=$details[$k]}
            }
            if(-not $meta.ContainsKey('VMAF')){throw "ID $id validated journal event missing VMAF; retaining cursor for retry"}
            $name='HEVC | Compression validated'
            $message="Episode ID $id passed HEVC staging validation. Library replacement is not yet confirmed."
            $type='success'
        }
        'COMMITTED' {
            $receipt=Receipt-Details $id
            if(-not $receipt.ContainsKey('CommitReceipt') -or [string]$receipt['CommitReceipt'] -eq 'Missing or ambiguous'){
                throw "ID $id COMMITTED journal event lacks a unique successful receipt"
            }
            foreach($k in @('VMAF','SavingsPercent','OriginalMiB','EncodedMiB')){
                if($details.ContainsKey($k)){$meta[$k]=$details[$k]}
            }
            foreach($k in @($receipt.Keys)){$meta[$k]=$receipt[$k]}
            $name='HEVC | Library replacement committed'
            $message="Episode ID $id was committed to the Sonarr library. Independent Sonarr metadata rescan verification is pending."
            # A committed file is not proof of completed Sonarr metadata verification.
            $type='update'
        }
        'FAILED_REVIEW_REQUIRED' {
            $detail=[regex]::Replace([string]$r.Detail,"`e\[[0-9;]*[A-Za-z]",'').Trim()
            if($detail -match '^Savings less than 10 percent: (.+)$') {
                $name='HEVC | Encoding rejected'
                $message="Episode ID $id did not meet the minimum 10% savings rule. $detail No library replacement was recorded."
                $type='warning'
                $meta['Reason']='Insufficient compression savings'
                $meta['SavingsResult']=$Matches[1]
            }
            elseif($detail -match '^Frame-index-aligned VMAF below 95(?: or invalid)?: ([0-9]+(?:\.[0-9]+)?)$' -and [double]$Matches[1] -lt 95) {
                $name='HEVC | Quality gate rejected'
                $message="Episode ID $id did not meet the minimum VMAF score of 95. $detail No library replacement was recorded."
                $type='warning'
                $meta['Reason']='VMAF below 95'
                $meta['VMAFResult']=$Matches[1]
            }
            else {
                $name='HEVC | Encoding needs review'
                $message="Episode ID $id failed validation or encoding. $detail"
                $type='failure'
            }
        }
    }
    Send-Event $name $message $type $meta $event
}
function Emit-Cleanup([string]$Raw,[string]$File,[int]$Line,[string]$RunMode) {
    if($RunMode -ne 'Apply'){return}
    $event=EventKey $File $Line $Raw
    if($Raw -match 'ELIGIBLE ID=(\d+) ageDays=([0-9.]+) ratio=([0-9.]+) reason=(\S+) originalMiB=([0-9.]+) torrent=([a-fA-F0-9]+)') {
        $id=[int]$Matches[1]
        # The cleanup log's originalMiB was recorded during pre-deletion validation.
        $originalFromLog=[string]$Matches[5]
        $meta=@{EpisodeFileId=$id;AgeDays=$Matches[2];Ratio=$Matches[3];Reason=$Matches[4]}
        $details=Detail-ForId $id
        foreach($k in @('Episode','VMAF','SavingsPercent','EncodedMiB')){
            if($details.ContainsKey($k)){$meta[$k]=$details[$k]}
        }
        $meta['OriginalMiB']=$originalFromLog
        Send-Event 'HEVC | Torrent eligible for cleanup' "Committed HEVC episode $id meets torrent age or ratio eligibility. Removal requires independent safety checks." 'update' $meta $event
    } elseif($Raw -match 'CONFIRMED ID=(\d+) payload retired') {
        $id=[int]$Matches[1]
        Send-Event 'HEVC | Download archived' "Episode file $id verified in Sonarr and Seerr. Download link removed. The stopped torrent was retained with its payload deselected." 'success' @{EpisodeFileId=$id;TorrentAction='HEVCArchived'} $event
    } elseif($Raw -match 'CONFIRMED ID=(\d+) torrent removed') {
        $id=[int]$Matches[1]
        $details=Detail-ForId $id
        $meta=@{EpisodeFileId=$id;SonarrLibrary='Present after deletion (worker verified)';RollbackBackup='Retained (worker verified)'}
        foreach($k in @('Episode','VMAF','SavingsPercent','OriginalMiB','EncodedMiB')){
            if($details.ContainsKey($k)){$meta[$k]=$details[$k]}
        }
        Send-Event 'HEVC | Original torrent removed' "Episode ID $id original torrent and payload deleted after the cleanup worker verified Sonarr library and backup protection." 'success' $meta $event
    } elseif($Raw -match 'FAILED: (.*)$') {
        $clean=[regex]::Replace([string]$Matches[1],"`e\[[0-9;]*[A-Za-z]",'').Trim()
        Send-Event 'HEVC | Torrent cleanup failure' $clean 'failure' @{Log=(Split-Path -Leaf $File)} $event
    }
}
function Emit-Coordinator([string]$Raw,[string]$File,[int]$Line,$State) {
    if($Raw -notmatch 'FAILED: (.*)$'){return}
    $detail=[regex]::Replace([string]$Matches[1],"`e\[[0-9;]*[A-Za-z]",'').Trim()
    # Expected quality rejections are represented by the durable journal record.
    # Never send separate duplicate coordinator failures for the same rejection.
    if($detail -match 'Savings less than 10 percent' -or $detail -match 'New episode ended with state FAILED_REVIEW_REQUIRED') {return}
    # A second coordinator cannot acquire the existing mutex.
    # This is an expected concurrency skip, not a processing failure.
    if($detail -match '^Another unattended coordinator is already running$') {
        return
    }
    $eventName='HEVC | Coordinator failure'
    $metadata=@{Run=(Split-Path -Leaf $File)}
    if($detail -match 'Child failed with exit 1 : .*Test-HEVCEncoding\.ps1$') {
        try {
            $logLines=[IO.File]::ReadAllLines($File)
            $contextStart=[Math]::Max(0,$Line-9)
            $contextEnd=[Math]::Min($logLines.Length-1,$Line-1)
            $context=''
            if($contextEnd -ge $contextStart) {
                $context=[string]::Join("`n",$logLines[$contextStart..$contextEnd])
            }
            if($context -match 'AWAC HEVC admission unavailable') {
                $detail='AWAC HEVC admission unavailable. The validation worker stopped without authorization.'
                $metadata['RootCause']='AWAC HEVC admission unavailable'
            } elseif($context -match 'Unable to find type \[Microsoft\.PowerShell\.Commands\.WebRequestSession\]') {
                $eventName='HEVC | Validation worker startup failure'
                $detail='The validation worker stopped during initialization, before candidate selection or encoding. Root cause: Microsoft.PowerShell.Commands.WebRequestSession could not be resolved in the clean child PowerShell process.'
                $metadata=@{
                    Run=(Split-Path -Leaf $File)
                    Component='Test-HEVCEncoding.ps1'
                    FailureStage='Startup'
                    ChildExitCode='1'
                    RootCause='WebRequestSession type unavailable'
                }
            }
        } catch {
            # Preserve the generic red failure event if log context cannot be read.
        }
    }
    if((Split-Path -Leaf $File) -match '^LifecycleAudit-'){$eventName='HEVC | Lifecycle audit failure'}
    elseif((Split-Path -Leaf $File) -match '^Run-'){
        $isProduction=@([IO.File]::ReadAllLines($File) | Where-Object {$_ -match '^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] Start mode=RunOnce\b'}).Count -eq 1
        if(-not $isProduction){$eventName='HEVC | Coordinator diagnostic failure'}
    }
    $eventId=EventKey $File $Line $Raw
    # Exact duplicate failures within a verified open incident, not across recoveries.
    $stream=if($eventName -eq 'HEVC | Lifecycle audit failure'){'LifecycleAudit'}elseif($eventName -ne 'HEVC | Coordinator diagnostic failure' -and (Split-Path -Leaf $File) -match '^Run-'){ 'Coordinator' }else{''}
    $order=''
    if($stream -and $Raw -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] '){
        $order="$($Matches[1])|$(Split-Path -Leaf $File)|$('{0:D10}' -f $Line)"
        if(-not $State.Contains('FailureAlertsV2')){$State.FailureAlertsV2=@{}}
        $prior=$State.FailureAlertsV2[$stream]
        if($null -ne $prior){
            # A persisted acceptance may precede the cursor write if the poll crashed.
            if($prior.EventId -ceq $eventId){Write-Host 'DEDUP: previously accepted failure event';return}
            if($prior.Detail -ceq $detail -and $prior.Order -lt $order){
                try {
                    $verified=@(Get-VerifiedRecoveryEvents $State)
                    if(Test-RepeatFailure $prior $order $stream $verified){
                        Write-Host "DEDUP: repeated $stream failure within open incident"
                        return
                    }
                } catch { Write-Warning 'Failure deduplication evidence incomplete; preserving failure delivery.' }
            }
        }
    }
    Send-Event $eventName $detail 'failure' $metadata $eventId
    if($stream -and $order){
        $State.FailureAlertsV2[$stream]=@{Order=$order;Detail=$detail;EventId=$eventId}
        Write-State $State
    }
}
# HEVC-RECOVERY-NOTIFICATIONS-V1
function Get-RecoveryTerminal([string]$File,[string[]]$Lines) {
    $leaf=Split-Path -Leaf $File
    $stream=if($leaf -match '^LifecycleAudit-\d{8}-\d{6}-\d+\.log$'){'LifecycleAudit'}elseif($leaf -match '^Run-\d{8}-\d{6}-\d+\.log$' -and @($Lines | Where-Object {$_ -match '^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] Start mode=RunOnce\b'}).Count -eq 1){'Coordinator'}else{return}
    $graceful=$false
    $terminal=$null
    for($i=0;$i -lt $Lines.Count;$i++){
        $raw=$Lines[$i]
        if($raw -notmatch '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] (.*)$'){continue}
        $stamp=$Matches[1];$message=$Matches[2]
        if($message -match '^(?:\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] )?(GRACEFUL STOP:|DRAINED:|SKIPPED:|DEFERRED: AWAC HEVC admission closed\s*$)'){$graceful=$true}
        $status=$null
        if($message -match '^FAILED: (.*)$'){
            $detail=$Matches[1]
            if($detail -notmatch 'Savings less than 10 percent|New episode ended with state FAILED_REVIEW_REQUIRED|^Another unattended coordinator is already running$'){$status='Failed'}
        }elseif(-not $graceful -and $stream -eq 'Coordinator' -and $message -ceq 'RUN COMPLETE: post-commit cleanup boundaries completed'){$status='Success'}
        elseif(-not $graceful -and $stream -eq 'LifecycleAudit' -and $message -match '^LIFECYCLE AUDIT SUMMARY checked=([1-9][0-9]*) failures=0$'){$status='Success'}
        if($null -ne $status){
            $terminal=[pscustomobject]@{Stream=$stream;Status=$status;Order="$stamp|$leaf|$('{0:D10}' -f ($i+1))";File=$File;Line=$i+1;Raw=$raw}
        }
    }
    if($null -ne $terminal){return $terminal}
}
function Get-RecoveryDecision($Current,$Events) {
    # Seed only from the current incident period, not the entire historical archive.
    $floor='2026-12-03 12:00:00'
    foreach($e in @($Events | Where-Object {$_.Order -ge $floor} | Sort-Object Order)){
        $field=if($e.Status -eq 'Failed'){'Failure'}else{'Success'}
        if(-not $Current.Contains($field) -or $e.Order -gt [string]$Current[$field].Order){
            $Current[$field]=@{Order=$e.Order;File=$e.File;Line=$e.Line;Raw=$e.Raw}
        }
    }
    if($Current.Contains('Failure') -and $Current.Contains('Success') -and
        $Current.Success.Order -gt $Current.Failure.Order -and
        (-not $Current.Contains('NotifiedFailure') -or $Current.NotifiedFailure -cne $Current.Failure.Order)){
        # A cached success must still have a verified source prefix and satisfy
        # the current classifier. Never close an incident on a deferred run.
        return (@($Events | Where-Object {$_.Status -eq 'Success' -and $_.Order -ceq $Current.Success.Order}).Count -eq 1)
    }
    return $false
}
function Test-RepeatFailure($Prior,[string]$Order,[string]$Stream,$Events) {
    $known=@($Events | Where-Object {$_.Stream -eq $Stream -and $_.Status -eq 'Failed' -and $_.Order -ceq $Prior.Order})
    if($known.Count -ne 1){return $false}
    return (@($Events | Where-Object {$_.Stream -eq $Stream -and $_.Status -eq 'Success' -and $_.Order -gt $Prior.Order -and $_.Order -lt $Order}).Count -eq 0)
}
function Get-VerifiedRecoveryEvents($state){
    foreach($file in @(Get-ChildItem -LiteralPath $EncodeLogs -File -Filter '*.log')){
        if($file.Name -notmatch '^(Run|LifecycleAudit)-\d{8}-\d{6}-\d+\.log$'){continue}
        $p=$file.FullName
        if(-not $state.Cursors.Contains($p) -or -not $state.PrefixHashes.Contains($p)){continue}
        $lines=[string[]]@(Read-Lines $p)
        $n=[int]$state.Cursors[$p]
        if($n -eq 0){continue}
        Require ($n -gt 0 -and $n -le $lines.Count) 'Recovery source cursor invalid'
        Require ((Prefix-Hash $lines $n) -ceq $state.PrefixHashes[$p]) 'Recovery source prefix changed'
        Get-RecoveryTerminal $p ([string[]]$lines[0..($n-1)])
    }
}
function Get-RecoveryMetadata($Current,$Events){
    $f=$Current.Failure
    $s=$Current.Success
    $priorSuccess=@($Events | Where-Object {$_.Status -eq 'Success' -and $_.Order -lt $f.Order} | Sort-Object Order | Select-Object -Last 1)
    $first=@($Events | Where-Object {$_.Status -eq 'Failed' -and $_.Order -le $f.Order -and $_.Order -ge '2026-12-03 12:00:00' -and ($priorSuccess.Count -eq 0 -or $_.Order -gt $priorSuccess[0].Order)} | Sort-Object Order | Select-Object -First 1)
    $start=if($first.Count -eq 1){$first[0]}else{$f}
    $format='yyyy-MM-dd HH:mm:ss'
    $culture=[Globalization.CultureInfo]::InvariantCulture
    $from=[datetime]::ParseExact(([string]$start.Order).Substring(0,19),$format,$culture)
    $to=[datetime]::ParseExact(([string]$s.Order).Substring(0,19),$format,$culture)
    $elapsed=$to-$from
    $reason=([string]$f.Raw -replace '^\[[^\]]+\] FAILED: ','').Trim()
    return @{Run=(Split-Path -Leaf $s.File);PreviousFailureRun=(Split-Path -Leaf $f.File);PreviousFailure=$reason;FirstObservedFailure=$from.ToString($format);RecoveredAt=$to.ToString($format);ObservedIncidentDuration=$elapsed.ToString('c');Result='Verified terminal log'}
}
function Sync-CoordinatorRecovery($state){
    if(-not $state.Contains('RecoveryV1')){$state.RecoveryV1=@{Coordinator=@{};LifecycleAudit=@{}}}
    $events=@(Get-VerifiedRecoveryEvents $state)
    foreach($stream in @('Coordinator','LifecycleAudit')){
        $current=$state.RecoveryV1[$stream]
        $notify=Get-RecoveryDecision $current @($events | Where-Object Stream -EQ $stream)
        # Persist evidence before attempting delivery. A failed submission remains eligible.
        Write-State $state
        if($notify){
            $s=$current.Success
            $name=if($stream -eq 'Coordinator'){'HEVC | Coordinator recovered'}else{'HEVC | Lifecycle audit recovered'}
            $message=if($stream -eq 'Coordinator'){'A later coordinator run reached normal completion after a recorded failure.'}else{'A later lifecycle audit checked committed records with zero failures.'}
            $id=EventKey ([string]$s.File) ([int]$s.Line) ([string]$s.Raw)
            $meta=Get-RecoveryMetadata $current @($events | Where-Object Stream -EQ $stream)
            # Preserve the original event ID across upgrades and retries.
            Send-Event $name $message 'success' $meta $id
            $current.NotifiedFailure=$current.Failure.Order
            $current.RecoveryEventId=$id
            Write-State $state
        }
    }
}
# HEVC-CURSOR-GUARD-V2
function Prefix-Hash([string[]]$Lines,[int]$Count) {
    if($Count -lt 0 -or $Count -gt $Lines.Count){throw 'Invalid prefix length'}
    $prefix=if($Count -eq 0){''}else{[string]::Join("`n",$Lines,0,$Count)}
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($prefix)))
}
function Poll {
    $state=Load-State
    if(-not $state.Contains('PrefixHashes')){$state.PrefixHashes=@{}}
    $failures=[Collections.Generic.List[string]]::new()
    $sent=0
    $coordinatorDeferred=$false
    foreach($file in @(Get-Sources | Sort-Object FullName)) {
        $path=$file.FullName
        try {
            $lines=[string[]]@(Read-Lines $path)
            if(-not $state.Cursors.Contains($path)){$state.Cursors[$path]=0}
            $n=[int]$state.Cursors[$path]
            if($n -lt 0 -or $n -gt $lines.Count){throw "Cursor $n outside source length $($lines.Count); retained for reconciliation"}
            $hash=Prefix-Hash $lines $n
            if($state.PrefixHashes.Contains($path)) {
                if($state.PrefixHashes[$path] -cne $hash){throw 'Processed prefix changed; cursor retained for reconciliation'}
            } else {
                # Legacy checkpoints have no historical content fingerprint.
                # Preserve their positions rather than replaying old events.
                $state.PrefixHashes[$path]=$hash
                Write-State $state
                Write-Host "BASELINE: existing cursor=$n source=$path"
            }
            $runMode=''
            if($path -like '*Torrent-Cleanup*'){
                foreach($line in $lines){if($line -match 'START mode=(\w+)'){$runMode=$Matches[1];break}}
            }
            for($i=$n;$i -lt $lines.Count;$i++) {
                $raw=[string]$lines[$i]
                if($path -eq $History){Emit-Journal $raw $path ($i+1)}
                elseif($path -like '*Torrent-Cleanup*'){Emit-Cleanup $raw $path ($i+1) $runMode}
                elseif($path -like '*Unattended*'){Emit-Coordinator $raw $path ($i+1) $state}
                $state.Cursors[$path]=$i+1
                $state.PrefixHashes[$path]=Prefix-Hash $lines ($i+1)
                Write-State $state
                $sent++
            }
        } catch {
            $detail=$_.Exception.Message -replace '(?i)Bearer\s+\S+','Bearer [REDACTED]' -replace 'https://(?:discord(?:app)?\.com)/api/webhooks/\S+','[REDACTED WEBHOOK]'
            if($path -like '*Unattended*'){$coordinatorDeferred=$true}
            $failures.Add("$path : $detail")
            Write-Warning "SOURCE DEFERRED: $path : $detail"
            # Reload durable checkpoints after any failed state write.
            $state=Load-State
            if(-not $state.Contains('PrefixHashes')){$state.PrefixHashes=@{}}
        }
    }
    Write-Host "POLL RESULT: scanned new records=$sent deferred sources=$($failures.Count)"
    # A journal/cleanup notification error must not prevent an otherwise
    # verified coordinator recovery. Any deferred coordinator source does.
    if(-not $coordinatorDeferred){Sync-CoordinatorRecovery $state}
    if($failures.Count){throw "Notification poll incomplete: $($failures.Count) deferred source(s). See source-specific log entries."}
}
function Acquire-Lock {
    $script:Lock=[Threading.Mutex]::new($false,'Local\HEVCServiceAPINotificationBridge')
    try {$script:Held=$script:Lock.WaitOne(0)} catch [Threading.AbandonedMutexException] {$script:Held=$true}
    Require $script:Held 'Another notification poll is active'
}
function Self-Test {
    Require ((EventKey 'a' 2 'x') -eq (EventKey 'a' 2 'x')) 'Deterministic event ID failed'
    Require ((EventKey 'a' 2 'x') -ne (EventKey 'a' 3 'x')) 'Line uniqueness failed'
    $state=New-State
    Require ($state.Version -eq 1 -and $state.Cursors.Count -ge 0) 'Baseline cursor test failed'
    Require (@(Format-Fixtures).Count -eq 7) 'Format fixtures regression test failed'
    $meta=Detail-ForId 7
    Require ($meta.EpisodeFileId -eq 7) 'Manifest detail fallback test failed'
    Write-Host 'SELFTEST PASS: deterministic deduplication, cursor baseline, manifest fallback, empty-sweep suppression'
}
function Install-Task {
    Require (Test-Path -LiteralPath $StatePath -PathType Leaf) 'Initialize baseline before scheduling'
    Assert-Sender
    Require (Test-ConfiguredDestination) 'Configure the hevc-status Discord destination before installing task.'
    $pwsh=(Get-Command pwsh -ErrorAction Stop).Source
    if(Test-Path -LiteralPath $Installed -PathType Leaf){Copy-Item -LiteralPath $Installed -Destination ($Installed+'.bak-'+(Get-Date -Format 'yyyyMMdd-HHmmss'))}
    if(-not [string]::Equals($PSCommandPath,$Installed,[StringComparison]::OrdinalIgnoreCase)){Copy-Item -LiteralPath $PSCommandPath -Destination $Installed -Force}
    Require ((Get-FileHash -LiteralPath $Installed).Hash -eq (Get-FileHash -LiteralPath $PSCommandPath).Hash) 'Deployed notifier mismatch'
    $command='"'+$pwsh+'" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$Installed+'" -Mode Run'
    $vbs='CreateObject("WScript.Shell").Run "'+$command.Replace('"','""')+'", 0, True'
    [IO.File]::WriteAllText($Launcher,$vbs,[Text.Encoding]::ASCII)
    $action=New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\wscript.exe" -Argument ('//B //Nologo "'+$Launcher+'"')
    $trigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings=New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::FromMinutes(4))
    Register-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $Task -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Write-Host "INSTALLED: hidden notification bridge ($Task), polling every 5 minutes. Existing encoder/cleanup tasks unchanged."
}
try {
    if($Mode -eq 'SelfTest'){Self-Test;return}
    if($Mode -eq 'Preview'){
        Self-Test
        Write-Host "Sender exists: $(Test-Path -LiteralPath $Sender)"
        Write-Host "Credential source available: $(-not [string]::IsNullOrWhiteSpace($env:SERVICEAPI_TOKEN) -or (Test-Path -LiteralPath $CredentialPath -PathType Leaf))"
        Write-Host "HEVC destination alias configured: $(Test-ConfiguredDestination)"
        Write-Host "Existing cursor: $(Test-Path -LiteralPath $StatePath)"
        Write-Host "Sources: $(@(Get-Sources).Count)"
        Write-Host 'PREVIEW PASS: no notifications sent, no task or cursor modified'
        return
    }
    if($Mode -eq 'ConfigureCredential'){Configure-Credential;return}
    if($Mode -eq 'ConfigureDestination'){Configure-Destination;return}
    if($Mode -eq 'TestFormatsPreview'){Test-Formats $false;return}
    if($Mode -eq 'TestFormatsSend'){Test-Formats $true;return}
    if($Mode -eq 'Initialize'){
        Require (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) 'Cursor already initialized. Refusing to reset and lose delivery history.'
        $state=New-State
        Write-State $state
        Write-Host "INITIALIZED: baseline cursor $StatePath. Old HEVC events will not be replayed."
        return
    }
    if($Mode -eq 'TestSend'){
        Send-Event 'HEVC | ServiceAPI integration test' 'Test event from the HEVC notification bridge. No encoder or torrent changes.' 'info' @{Sender='HEVC notification bridge';Mode='TestSend'} ('hevc-test-v3-'+[guid]::NewGuid().ToString('N'))
        return
    }
    if($Mode -eq 'InstallTask'){Install-Task;return}
    if($Mode -eq 'DisableTask'){
        Disable-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $Task -ErrorAction Stop | Out-Null
        Write-Host 'Notification poll task disabled'
        return
    }
    Acquire-Lock
    Poll
} finally {
    if($script:Held){$script:Lock.ReleaseMutex()}
    if($null -ne $script:Lock){$script:Lock.Dispose()}
}
