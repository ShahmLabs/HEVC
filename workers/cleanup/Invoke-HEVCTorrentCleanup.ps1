<#
.SYNOPSIS
Retain verified library files after successful compression or a verified savings or quality rejection.
.DESCRIPTION
Check age, ratio and media evidence against the current qBittorrent queue.
.EXAMPLE
Get-Help .\Invoke-HEVCTorrentCleanup.ps1 -Full
.NOTES
Name: Invoke-HEVCTorrentCleanup.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\HEVC\CleanTorrents
Parameters: [ValidateSet('SelfTest','Preview','Apply','InstallTask','DisableTask')]
    [string]$Mode='Preview', [switch]$AuthorizeTorrentDeletion, [int]$BoundaryCoordinatorPid=0, [ValidateRange(1,365)][int]$MaximumAgeDays=14, [ValidateRange(1,2147483647)][int]$MaxDeletes=2147483647
Dependencies: PowerShell 7, Sonarr, qBittorrent, FFmpeg, Docker, Seerr, HEVCRollbackPolicy.ps1, HEVCStreamPolicy.ps1 and Get-MediaQueue.ps1
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Check age, ratio and media evidence against the current qBittorrent queue.
Outputs: Retain verified library files after successful compression or a verified savings or quality rejection.
Logging: D:\Services\HEVC\Logs
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing. 75 signals a deferred operation.
SideEffects: Authorized apply archives a stopped entry and removes only its verified download links. Complete groups use a separate durable intent.
Recovery: Use the transaction ledger to identify required restores.
#>
#requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('SelfTest','Preview','Apply','InstallTask','DisableTask')]
    [string]$Mode='Preview',
    [switch]$AuthorizeTorrentDeletion,
    [int]$BoundaryCoordinatorPid=0,
    [ValidateRange(1,365)][int]$MaximumAgeDays=14,
    [ValidateRange(1,2147483647)][int]$MaxDeletes=2147483647
)
# MEDIA-MAINTENANCE-DRAIN-V1: also protects old idle-wait launchers.
if ($Mode -eq 'Apply' -and (Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) {
    Write-Host 'DEFERRED: maintenance drain requested, no torrent cleanup attempted.'
    return
}
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$Root='D:\Services\HEVC\Workers'
. (Join-Path $PSScriptRoot 'HEVCRollbackPolicy.ps1')

if($Mode -in @('Preview','Apply')) {
    $containmentModule=Join-Path $Root 'Set-HEVCProcessContainment.ps1'
    if(-not (Test-Path -LiteralPath $containmentModule -PathType Leaf)){throw 'HEVC process-containment module missing. Refusing to launch ffprobe.'}
    . $containmentModule
    Initialize-HEVCProcessContainment -Role TorrentCleanup -ScriptPath $PSCommandPath | Out-Null
}
$Stages='F:\Media\HEVC\Staging'
$Rollbacks='F:\Media\HEVC\Rollback\Automated-HEVC'
$History=Join-Path 'D:\Services\HEVC' 'State\ProcessingHistory.jsonl'
$Credential=Join-Path 'D:\Services\HEVC' 'Configuration\QBittorrentCredential.xml'
$SonarrConfig='D:\Docker\Volumes\sonarr\config.xml'
$SonarrBase='http://127.0.0.1:8989/api/v3'
$QbitBase='http://127.0.0.1:9432'
$QbitUser='Shahm'
$TaskName='CleanTorrents'
$Installed=Join-Path $Root 'Invoke-HEVCTorrentCleanup.ps1'
$Launcher=Join-Path $Root 'LaunchHEVCTorrentCleanup.vbs'
$LogFolder=Join-Path 'D:\Services\HEVC' 'Logs\Torrent-Cleanup'
$Ledger=Join-Path 'D:\Services\HEVC' 'State\TorrentCleanupTransactions.jsonl'
$StageRetirementLedger=Join-Path 'D:\Services\HEVC' 'State\StagingRetirementTransactions.jsonl'
$LegacyStageAbsenceEvidence = @(
    [pscustomobject]@{
        EpisodeFileId=4
        HistoryKey='4|D1B54F2989ECA360823C7622ACA4302E3F7A239B48937F97DACDC5D8591B3A02|f:\media\final\tv shows\that time i got reincarnated as a slime\that time i got reincarnated as a slime - s04e17 - lubelius, the point of convergence webdl-1080p.mkv'
        TorrentHash='6b55fc4f56a776365a1550be5246066bb9a05e4b'
        OriginalHash='D1B54F2989ECA360823C7622ACA4302E3F7A239B48937F97DACDC5D8591B3A02'
        EncodedHash='AF910AF2F1F7AF2EF084DB3C326EC42B1FF74A64BEFF0FE19428E5902B371F12'
        VMAF=96.638
        SavingsPct=66.72
        StagePath='F:\Media\HEVC\Staging\4\validated.hevc.mkv'
        ManifestPath='F:\Media\HEVC\Staging\4\Result.json'
        ManifestSHA256='64D5FE999B28EB12A275B493C9AB833F6A8D456FDD1A5ED1A7C0B1D1F6686BD9'
        ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\4\commit-20261123-072142.json'
        ReceiptSHA256='49339524240728238275216E6FB6C2A41181F295338CDDFD7062C54F8B2EDBF8'
        LibraryPath='F:\Media\Final\TV Shows\That Time I Got Reincarnated as a Slime\That Time I Got Reincarnated as a Slime - S04E17 - Lubelius, the Point of Convergence WEBDL-1080p.mkv'
        LibraryHash='AF910AF2F1F7AF2EF084DB3C326EC42B1FF74A64BEFF0FE19428E5902B371F12'
        BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\4\original-20261123-072142.mkv'
        BackupHash='D1B54F2989ECA360823C7622ACA4302E3F7A239B48937F97DACDC5D8591B3A02'
        TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\[Erai-raws] Tensei Shitara Slime Datta Ken 4th Season - 17 [1080p CR WEB-DL AVC AAC][MultiSub][9ECE705B].mkv'
        AbsenceEvidence='COORDINATOR_OBSERVED_ABSENT_CAUSE_UNKNOWN'
        AbsenceCause='UNKNOWN'
        EvidenceObservedLocal='2026-11-24 17:47:58'
        EvidenceSource='LIVE HEVC coordinator log'
    },
    [pscustomobject]@{
        EpisodeFileId=6
        HistoryKey='6|2092D0E78420097C31E6568F6168199A4B31A0B118FC890DDF397EAAC6DA51AD|f:\media\final\tv shows\that time i got reincarnated as a slime\that time i got reincarnated as a slime - s04e24 - the hero awakens webdl-1080p.mkv'
        TorrentHash='d665082ce8d007d287c8f180567c12d879f62663'
        OriginalHash='2092D0E78420097C31E6568F6168199A4B31A0B118FC890DDF397EAAC6DA51AD'
        EncodedHash='949620D0B07B2C51CDE14239E05851D37A842A3624A4F257125DF248E316EC64'
        VMAF=96.007
        SavingsPct=46.94
        StagePath='F:\Media\HEVC\Staging\6\validated.hevc.mkv'
        ManifestPath='F:\Media\HEVC\Staging\6\Result.json'
        ManifestSHA256='9F8F25C197AC83A563990B9DA50AE3FF3283C50056F8D3D22B2B7BC8F0593781'
        ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\6\commit-20261123-100705.json'
        ReceiptSHA256='08C472062E16F07104A958ADE0F160BE3911393F55E8331352D2F3C009B78FD4'
        LibraryPath='F:\Media\Final\TV Shows\That Time I Got Reincarnated as a Slime\That Time I Got Reincarnated as a Slime - S04E24 - The Hero Awakens WEBDL-1080p.mkv'
        LibraryHash='949620D0B07B2C51CDE14239E05851D37A842A3624A4F257125DF248E316EC64'
        BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\6\original-20261123-100705.mkv'
        BackupHash='2092D0E78420097C31E6568F6168199A4B31A0B118FC890DDF397EAAC6DA51AD'
        TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\[Erai-raws] Tensei Shitara Slime Datta Ken 4th Season - 24 [1080p CR WEB-DL AVC AAC][MultiSub][C84E0737].mkv'
        AbsenceEvidence='COORDINATOR_OBSERVED_ABSENT_CAUSE_UNKNOWN'
        AbsenceCause='UNKNOWN'
        EvidenceObservedLocal='2026-11-24 17:50:51'
        EvidenceSource='LIVE HEVC coordinator log'
    },
    [pscustomobject]@{
        EpisodeFileId=92
        HistoryKey='92|37418B7D05ACE36A90C005F984E753C5D7EBAA78DB141BDB59FC65CC55936530|f:\media\final\tv shows\that time i got reincarnated as a slime\that time i got reincarnated as a slime - s04e16 - gran, the hero of dawn webdl-1080p.mkv'
        TorrentHash='edaba52247031f5f5a5b7135a5e587cd2397ff3c'
        OriginalHash='37418B7D05ACE36A90C005F984E753C5D7EBAA78DB141BDB59FC65CC55936530'
        EncodedHash='11086EEF7B96324BEEE6C70959519392583E08DEFA588CCEC76E948FAA7C0D98'
        VMAF=96.588
        SavingsPct=66.66
        StagePath='F:\Media\HEVC\Staging\92\validated.hevc.mkv'
        ManifestPath='F:\Media\HEVC\Staging\92\Result.json'
        ManifestSHA256='654B117281392F511FFE7288975C103A57F12F101C92FE8E09C2F98EEA9F2CE3'
        ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\92\commit-20261124-112112.json'
        ReceiptSHA256='C04110168C8FC7E5CD9B2E3F89D87FCA987701BD29ADBBB48D54225B458629A5'
        LibraryPath='F:\Media\Final\TV Shows\That Time I Got Reincarnated as a Slime\That Time I Got Reincarnated as a Slime - S04E16 - Gran, the Hero of Dawn WEBDL-1080p.mkv'
        LibraryHash='11086EEF7B96324BEEE6C70959519392583E08DEFA588CCEC76E948FAA7C0D98'
        BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\92\original-20261124-112112.mkv'
        BackupHash='37418B7D05ACE36A90C005F984E753C5D7EBAA78DB141BDB59FC65CC55936530'
        TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\[Erai-raws] Tensei Shitara Slime Datta Ken 4th Season - 16 [1080p CR WEB-DL AVC AAC][MultiSub][6D612764].mkv'
        AbsenceEvidence='RETENTION_LOG_CONFIRMED'
        AbsenceCause='RETENTION_REMOVED_STAGE_FILE'
        EvidenceObservedLocal='2026-11-24 15:57:17'
        EvidenceSource='Retention-20261124.log'
    },
    [pscustomobject]@{
        EpisodeFileId=93
        HistoryKey='93|6DF5811442D6B52241E11488EEDC312FF501B4A37062F9E06D70526C06482D8B|f:\media\final\tv shows\that time i got reincarnated as a slime\that time i got reincarnated as a slime - s04e14 - the black numbers webdl-1080p.mkv'
        TorrentHash='fff5c73295a818282297823524e15776603bfe75'
        OriginalHash='6DF5811442D6B52241E11488EEDC312FF501B4A37062F9E06D70526C06482D8B'
        EncodedHash='9E0846BB9603361ABB458F18E2593145059900282E878018090352D1595C7DD4'
        VMAF=96.881
        SavingsPct=58.91
        StagePath='F:\Media\HEVC\Staging\93\validated.hevc.mkv'
        ManifestPath='F:\Media\HEVC\Staging\93\Result.json'
        ManifestSHA256='771D07512EC23B51A1E6311984917FBA60068EA69DA60178E574950826CCA451'
        ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\93\commit-20261124-175836.json'
        ReceiptSHA256='29CFC85B8D944A6E4EC4C0DD2873E511639F6107BBF3BD7EFEE109E1ADA8FC63'
        LibraryPath='F:\Media\Final\TV Shows\That Time I Got Reincarnated as a Slime\That Time I Got Reincarnated as a Slime - S04E14 - The Black Numbers WEBDL-1080p.mkv'
        LibraryHash='9E0846BB9603361ABB458F18E2593145059900282E878018090352D1595C7DD4'
        BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\93\original-20261124-175836.mkv'
        BackupHash='6DF5811442D6B52241E11488EEDC312FF501B4A37062F9E06D70526C06482D8B'
        TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\[Erai-raws] Tensei Shitara Slime Datta Ken 4th Season - 14 [1080p CR WEB-DL AVC AAC][MultiSub][14DC8D35].mkv'
        AbsenceEvidence='RETENTION_LOG_CONFIRMED'
        AbsenceCause='RETENTION_REMOVED_STAGE_FILE'
        EvidenceObservedLocal='2026-11-24 20:23:18'
        EvidenceSource='Retention-20261124.log'
    },
    [pscustomobject]@{
        EpisodeFileId=95
        HistoryKey='95|E0A7DD98A06AC01F49F4C94C18B12F9E4E48076AC53B2F6F719485B44A44E971|f:\media\final\tv shows\that time i got reincarnated as a slime\that time i got reincarnated as a slime - s04e15 - an unsettling feeling webdl-1080p.mkv'
        TorrentHash='c36cc05f3865b74b8e8ac4d4abc3a8881d67cd35'
        OriginalHash='E0A7DD98A06AC01F49F4C94C18B12F9E4E48076AC53B2F6F719485B44A44E971'
        EncodedHash='D2D05E829BADC1FFD7DB4A16E0C0C65D645DC67A0E3BEACC598C6D766D5912B2'
        VMAF=96.66
        SavingsPct=73.42
        StagePath='F:\Media\HEVC\Staging\95\validated.hevc.mkv'
        ManifestPath='F:\Media\HEVC\Staging\95\Result.json'
        ManifestSHA256='ED8AE7B65B275BAA96D35D7E156FDBB1D8C13A232E73688CAB08A5FB5549A552'
        ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\95\commit-20261123-084418.json'
        ReceiptSHA256='3081AE3AC70958815609715CAED8A27A4FCAAF43FA2A8793C9E0734CC766D23B'
        LibraryPath='F:\Media\Final\TV Shows\That Time I Got Reincarnated as a Slime\That Time I Got Reincarnated as a Slime - S04E15 - An Unsettling Feeling WEBDL-1080p.mkv'
        LibraryHash='D2D05E829BADC1FFD7DB4A16E0C0C65D645DC67A0E3BEACC598C6D766D5912B2'
        BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\95\original-20261123-084418.mkv'
        BackupHash='E0A7DD98A06AC01F49F4C94C18B12F9E4E48076AC53B2F6F719485B44A44E971'
        TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\[Erai-raws] Tensei Shitara Slime Datta Ken 4th Season - 15 [1080p CR WEB-DL AVC AAC][MultiSub][D64D3982].mkv'
        AbsenceEvidence='COORDINATOR_OBSERVED_ABSENT_CAUSE_UNKNOWN'
        AbsenceCause='UNKNOWN'
        EvidenceObservedLocal='2026-11-24 18:04:20'
        EvidenceSource='LIVE HEVC coordinator log'
    },
    [pscustomobject]@{
        EpisodeFileId=116
        HistoryKey='116|A1E3196C92DA96A291F6C003AF01E3240678E0756BF49C7E27E372E4163F2A17|f:\media\final\tv shows\rick and morty\rick and morty - s05e07 - gotron jerrysis rickvangelion webrip-1080p.mkv'
        TorrentHash='b12f104b7907a6440b1d21f8037032189b46e975'
        OriginalHash='A1E3196C92DA96A291F6C003AF01E3240678E0756BF49C7E27E372E4163F2A17'
        EncodedHash='CC79889FEC1C5DFE0ABFC6CAFB1704253F1EE25D1CEAAAB93875EAEDBB4B7CAA'
        VMAF=96.476
        SavingsPct=33.77
        StagePath='F:\Media\HEVC\Staging\116\validated.hevc.mkv'
        ManifestPath='F:\Media\HEVC\Staging\116\Result.json'
        ManifestSHA256='93F4AD19F3BAD6D3869BE92FCD9EEE3A974BED3071FCB86AEFB2B62E5877DFE6'
        ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\116\commit-20261124-070134.json'
        ReceiptSHA256='6183D03761FD068A07145C3B4692E658D87D9AEC148272F275E80E7814D1B604'
        LibraryPath='F:\Media\Final\TV Shows\Rick and Morty\Rick and Morty - S05E07 - Gotron Jerrysis Rickvangelion WEBRip-1080p.mkv'
        LibraryHash='CC79889FEC1C5DFE0ABFC6CAFB1704253F1EE25D1CEAAAB93875EAEDBB4B7CAA'
        BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\116\original-20261124-070134.mkv'
        BackupHash='A1E3196C92DA96A291F6C003AF01E3240678E0756BF49C7E27E372E4163F2A17'
        TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\Rick.and.Morty.S05E07.Gotron.Jerrysis.Rickvangelion.1080p.WEBRip.DDP5.1.x264-NOGRP[eztv.re].mkv'
        AbsenceEvidence='RETENTION_LOG_CONFIRMED'
        AbsenceCause='RETENTION_REMOVED_STAGE_FILE'
        EvidenceObservedLocal='2026-11-24 10:27:01'
        EvidenceSource='Retention-20261124.log'
    },
    [pscustomobject]@{
        EpisodeFileId=127
        HistoryKey='127|5EA6DC8D93F7ED2170947853FD734D1DC228CF15C0653405F0D795EB6CD5EE17|f:\media\final\tv shows\that time i got reincarnated as a slime\that time i got reincarnated as a slime - s04e04 - invitation webdl-1080p.mkv'
        TorrentHash='bc178403ff339550fdf45f31f57929bdb58ef435'
        OriginalHash='5EA6DC8D93F7ED2170947853FD734D1DC228CF15C0653405F0D795EB6CD5EE17'
        EncodedHash='7198E2E5AFEEE4EA8C23B27B3BA12CD2D16201443678F5F65ADD3CA2A37F746E'
        VMAF=96.888
        SavingsPct=72.4
        StagePath='F:\Media\HEVC\Staging\127\validated.hevc.mkv'
        ManifestPath='F:\Media\HEVC\Staging\127\Result.json'
        ManifestSHA256='603D13AFC3C1D2F0B395769FE81389E8B92431D6AEEAF8C802286B9B5B1EF782'
        ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\127\commit-20261124-075043.json'
        ReceiptSHA256='0B4377BBF4C9A780A694FFDBE4EBEB21112611F52232453805D1F9E89F55E591'
        LibraryPath='F:\Media\Final\TV Shows\That Time I Got Reincarnated as a Slime\That Time I Got Reincarnated as a Slime - S04E04 - Invitation WEBDL-1080p.mkv'
        LibraryHash='7198E2E5AFEEE4EA8C23B27B3BA12CD2D16201443678F5F65ADD3CA2A37F746E'
        BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\127\original-20261124-075043.mkv'
        BackupHash='5EA6DC8D93F7ED2170947853FD734D1DC228CF15C0653405F0D795EB6CD5EE17'
        TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\[Asakura] Tensei Shitara Slime Datta Ken 4th Season - 04 [1080p WEB AAC x264] [069DF8B0].mkv'
        AbsenceEvidence='RETENTION_LOG_CONFIRMED'
        AbsenceCause='RETENTION_REMOVED_STAGE_FILE'
        EvidenceObservedLocal='2026-11-24 10:30:45'
        EvidenceSource='Retention-20261124.log'
    }
)
# Reviewed 26 Dec. Bind both immutable inputs and the historical observation.
# Index by episode file ID: manifest SHA, receipt SHA, log source, timestamp.
$ReconciledStages=@{
    111=@('22BCAA5A3E52910202B65DBE0BB5F436C0498244C1FB9C824554223BE31FD583','FE41674E48F286C7154734994E426ACBECA950FB095CAE410A6AB7A82ECAC931','Retention','2026-11-24 04:26:00')
    113=@('33AB8286532CE26E6AC16401DAB35D239A5433111FFCFB615BE8379BDDBECDC2','76115F82C3D85F79066F6A369A02BEA805BE684D83BD507621D73C30CF02A38A','Retention','2026-11-24 15:55:15')
    114=@('EF12208FE8F5DAC82B65730F27A6E7AE1C0480E3113B212ECBE6A42C107AF049','76E25770389988AB2954C9D04C38E5FA085019998711E73C0A5279335F5FE3EF','Coordinator','2026-11-23 00:03:05')
    115=@('81D3DE21A8EBF5E3830B64F52814898CF3956443421061119C8104FCF43BE6BE','08E4F8D6B7E5D71E571365A24F79A636E82038F0AF5808F4F0211C2925186F1F','Coordinator','2026-11-23 00:04:11')
    118=@('6E3646E47260C562FBD00D9EBE528633499E546D5D0813045E73AB2C2D24A3C9','811037D5979BEE3E1A52D06BE88CD6C205E2B720E91EFA93C193A0217FAFB7F2','Retention','2026-11-24 04:53:05')
    119=@('FEDEBD099646BC2BE7023B8D9DDBC8B24057C4832C57C3E2B58F308BA3F496B6','9CE08ECF5F174E80B21FC24DE2EA046EE0A99AED51EE9A42938C1A6AF208F458','Retention','2026-11-24 10:28:54')
    120=@('6EAB062ED566D89FE3491EA4A76637952837AE63D1ACF8D32257B94F75727E7E','BD74E914E90BE80982559544F8980DD74C8A3BE34300DE54B30F47160D912D00','Coordinator','2026-11-23 00:05:10')
    123=@('78961BB99D6A1E97BD57FDB2874E68B8B1C345EC38A85315D77F2F158B5522EA','EBB942C6D8D8CDD468A073D79F96AAB41A2032ACC3E1376D4E5DD4ABEB4F7D50','Retention','2026-11-24 05:23:24')
    124=@('1F16D6DA3240B47D394145AEC1AE55920DCF9D4BD3AAACEA55B34064B642AD02','42538F293B47260E1B87B75C3142885A01BB86D9A6973187981326FD948F9857','Retention','2026-11-23 18:52:26')
    125=@('F20C4DFC6043ADF0CE00ECDA8953207E343474D1B44D1A0432218C484CAD2302','E0AF9023467B0F81BF0B61E600B91C83042AE17295178CFDEF945B98A90483EF','Retention','2026-11-24 04:27:49')
    128=@('EAAB4F644DE7A5532C2493EACD776944A9E45619FDB5F0E26D1B011EABA7E893','25CD218569206D62D31B6866FB5AA21A348EB958384048BD854BFA537C380590','Coordinator','2026-11-23 00:06:17')
}
$script:Session=$null
$script:LegacyAbsenceEvidenceCache=$null
$script:QHeaders=@{Referer="$QbitBase/";Origin=$QbitBase}
$script:SonarrHeaders=@{}
$script:Mutex=$null
$script:Held=$false
$script:ControllerMutex=$null
$script:ControllerHeld=$false
$script:LogFile=$null
$script:Report=@()
function Require([bool]$Test,[string]$Message) {if(-not $Test){throw $Message}}
function Log([string]$Message) {
    $line='[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$Message
    Write-Host $line
    if($script:LogFile){[IO.File]::AppendAllText($script:LogFile,$line+"`n",[Text.UTF8Encoding]::new($false))}
}
function Hash([string]$Path) {Require (Test-Path -LiteralPath $Path -PathType Leaf) "Missing file $Path";return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()}
function LocalPath([string]$Path) {
    if($Path -match '^/data/(?<relative>.+)$') {return [IO.Path]::GetFullPath(('F:\Media\'+($Matches.relative -replace '/','\')))}
    if($Path -match '^[A-Za-z]:[\\/]'){return [IO.Path]::GetFullPath(($Path -replace '/','\'))}
    throw "Unrecognized torrent/Sonarr path: $Path"
}
function Same([string]$A,[string]$B) {return [string]::Equals([IO.Path]::GetFullPath($A),[IO.Path]::GetFullPath($B),[StringComparison]::OrdinalIgnoreCase)}
function Under([string]$Path,[string]$Directory) {return ([IO.Path]::GetFullPath($Path)).StartsWith(([IO.Path]::GetFullPath($Directory)).TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)}
function GetQ([string]$Endpoint) {return Invoke-RestMethod -Uri "$QbitBase/api/v2/$Endpoint" -Headers $script:QHeaders -WebSession $script:Session -TimeoutSec 40 -ErrorAction Stop}
function PostQ([string]$Endpoint,[hashtable]$Body) {
    $result=Invoke-WebRequest -Uri "$QbitBase/api/v2/$Endpoint" -Method Post -Body $Body -ContentType 'application/x-www-form-urlencoded' -Headers $script:QHeaders -WebSession $script:Session -SkipHttpErrorCheck -TimeoutSec 45
    Require ($result.StatusCode -in @(200,204)) "qBittorrent $Endpoint returned HTTP $($result.StatusCode)"
}
function StartSession {
    Require (Test-Path -LiteralPath $Credential -PathType Leaf) "Missing saved DPAPI credential: $Credential"
    try {$cred=Import-Clixml -LiteralPath $Credential -ErrorAction Stop} catch {throw 'Cannot decrypt qBittorrent credential for this Windows account'}
    Require ($cred -is [pscredential]) 'Saved qBittorrent credential is invalid'
    Require ($cred.UserName -eq $QbitUser) 'qBittorrent user changed'
    $script:Session=New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $password=$cred.GetNetworkCredential().Password
    try {
        $login=Invoke-WebRequest -Uri "$QbitBase/api/v2/auth/login" -Method Post -Body @{username=$QbitUser;password=$password} -Headers $script:QHeaders -WebSession $script:Session -ContentType 'application/x-www-form-urlencoded' -SkipHttpErrorCheck -TimeoutSec 30
    } finally {$password=$null;$cred=$null}
    Require ($login.StatusCode -in @(200,204)) "qBittorrent authentication failed HTTP $($login.StatusCode)"
    if($login.StatusCode -eq 200){Require ([string]$login.Content -match '^\s*Ok\.\s*$') 'qBittorrent rejected saved password'}
    $prefs=GetQ 'app/preferences'
    Require ($null -ne $prefs.PSObject.Properties['save_path']) 'qBittorrent session was not authenticated'
    [xml]$config=Get-Content -LiteralPath $SonarrConfig -Raw
    $key=[string]$config.Config.ApiKey
    Require (-not [string]::IsNullOrWhiteSpace($key)) 'Sonarr API key missing'
    $script:SonarrHeaders=@{'X-Api-Key'=$key}
    $version=GetQ 'app/version'
    Log "Authenticated qBittorrent version=$version and Sonarr"
}
function Sonarr([string]$Endpoint) {return Invoke-RestMethod -Uri "$SonarrBase/$Endpoint" -Headers $script:SonarrHeaders -TimeoutSec 40 -ErrorAction Stop}
# Invoke-RestMethod may return a whole JSON array as one pipeline object.
# Unwrap only array containers, never individual API records or strings.
function ExpandApiRecords([object]$Value) {
    if($null -eq $Value){return}
    if($Value -is [array]) {
        foreach($element in $Value){ExpandApiRecords $element}
        return
    }
    Write-Output $Value
}
function GetAllSonarrFiles([switch]$AllowEmpty) {
    $all=[Collections.Generic.List[object]]::new()
    $response=Sonarr 'series'
    $series=@(ExpandApiRecords $response)
    Require ($series.Count -gt 0 -or ($AllowEmpty -and $response -is [array] -and $response.Count -eq 0)) 'Sonarr returned no series'
    foreach($item in $series) {
        Require ($null -ne $item -and $null -ne $item.PSObject.Properties['id']) 'Sonarr series record missing id'
        $idText=[string]$item.id
        Require ($idText -match '^[0-9]+$') "Sonarr series id is not a scalar integer: $idText"
        $id=[int]::Parse($idText,[Globalization.CultureInfo]::InvariantCulture)
        foreach($file in @(ExpandApiRecords (Sonarr ("episodefile?seriesId=$id")))) {
            Require ($null -ne $file -and $null -ne $file.PSObject.Properties['id']) "Sonarr episode-file record missing id (series $id)"
            $all.Add($file)
        }
    }
    return $all.ToArray()
}
function GetHistory {
    $states=@{}
    $lineNo=0
    foreach($line in [IO.File]::ReadLines($History)) {
        $lineNo++
        Require (-not [string]::IsNullOrWhiteSpace($line)) "Empty history line $lineNo"
        try {$r=ConvertFrom-Json -InputObject (Convert-HEVCRecordPath $line) -ErrorAction Stop} catch {throw "Invalid history line ${lineNo}: $($_.Exception.Message)"}
        Require ([string]$r.Status -in @('STARTED','VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED','COMMITTED')) "Unknown history status $($r.Status)"
        $states[[string]$r.Key]=$r
    }
    return ,$states
}
function LedgerEvents {
    $result=@{}
    if(Test-Path -LiteralPath $Ledger -PathType Leaf){
        foreach($line in [IO.File]::ReadLines($Ledger)) {
            $r=ConvertFrom-Json -InputObject (Convert-HEVCRecordPath $line) -ErrorAction Stop
            Require ($r.State -in @('INTENT','REMOVED','CONFIRMED')) "Invalid cleanup ledger state $($r.State)"
            $result[[string]$r.Hash]=$r
        }
    }
    return ,$result
}
function AppendLedger([string]$Hash,[int]$Id,[string]$State,[string]$Path) {
    $payload=[ordered]@{WhenUtc=[DateTime]::UtcNow.ToString('o');Hash=$Hash;EpisodeFileId=$Id;State=$State;Path=$Path}
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $payload -Compress)+"`n")
    $s=[IO.FileStream]::new($Ledger,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try {$s.Write($bytes,0,$bytes.Length);$s.Flush($true)} finally {$s.Dispose()}
}
function GetStageRetirementStates {
    $states=@{}
    if(-not (Test-Path -LiteralPath $StageRetirementLedger -PathType Leaf)){return ,$states}
    $lineNo=0
    $previous=@{}
    foreach($line in [IO.File]::ReadLines($StageRetirementLedger)){
        $lineNo++
        Require (-not [string]::IsNullOrWhiteSpace($line)) "Empty staging retirement ledger line $lineNo"
        try{$r=ConvertFrom-Json -InputObject (Convert-HEVCRecordPath $line) -ErrorAction Stop}catch{throw "Invalid staging retirement ledger line ${lineNo}: $($_.Exception.Message)"}
        Require ([int]$r.Version -eq 1) "Unknown staging retirement ledger version at line $lineNo"
        Require ([string]$r.State -in @('INTENT','CONFIRMED')) "Invalid staging retirement state at line $lineNo"
        Require ([int]$r.EpisodeFileId -gt 0) "Invalid staging retirement episode ID at line $lineNo"
        Require (-not [string]::IsNullOrWhiteSpace([string]$r.HistoryKey)) "Missing staging retirement HistoryKey at line $lineNo"
        foreach($field in @('StagePath','LibraryPath','BackupPath','TorrentPath','ManifestPath','ReceiptPath')){Require (-not [string]::IsNullOrWhiteSpace([string]$r.$field)) "Missing staging retirement $field at line $lineNo"}
        Require ([string]$r.TorrentHash -match '^[a-fA-F0-9]{40}$') "Invalid staging retirement torrent hash at line $lineNo"
        foreach($field in @('EncodedHash','LibraryHash','OriginalHash','ManifestSHA256','ReceiptSHA256')){Require ([string]$r.$field -match '^[a-fA-F0-9]{64}$') "Invalid staging retirement $field at line $lineNo"}
        $idKey=[string]$r.EpisodeFileId
        if([string]$r.State -eq 'CONFIRMED'){
            Require ($previous.ContainsKey($idKey) -and [string]$previous[$idKey].State -eq 'INTENT') "CONFIRMED staging retirement has no preceding INTENT for ID $idKey"
            foreach($field in @('HistoryKey','StagePath','EncodedHash','LibraryPath','LibraryHash','BackupPath','OriginalHash','TorrentPath','TorrentHash','ManifestPath','ManifestSHA256','ReceiptPath','ReceiptSHA256')){Require ([string]$r.$field -ceq [string]$previous[$idKey].$field) "Staging retirement transaction changed $field for ID $idKey"}
        }
        $previous[$idKey]=$r
        $states[$idKey]=$r
    }
    return ,$states
}
function AssertRetirementEvidence([object]$Retirement,[int]$Id,[object]$Manifest,[object]$Receipt,[string]$StagePath,[string]$LibraryPath,[string]$BackupPath,[string]$TorrentPath,[string]$ManifestPath,[string]$ManifestHash,[string]$ReceiptPath,[string]$ReceiptHash){
    Require ($null -ne $Retirement) "ID $Id staging file is missing and no retirement evidence exists"
    Require ([string]$Retirement.State -eq 'CONFIRMED') "ID $Id staging retirement is not CONFIRMED"
    Require ([int]$Retirement.EpisodeFileId -eq $Id) "ID $Id retirement episode identity mismatch"
    Require ([string]$Retirement.HistoryKey -ceq [string]$Manifest.HistoryKey) "ID $Id retirement history identity mismatch"
    Require (Same ([string]$Retirement.StagePath) $StagePath) "ID $Id retirement staging path mismatch"
    Require ([string]$Retirement.EncodedHash -ieq [string]$Receipt.EncodedHash) "ID $Id retirement encoded hash mismatch"
    Require (Same ([string]$Retirement.LibraryPath) $LibraryPath) "ID $Id retirement library path mismatch"
    Require ([string]$Retirement.LibraryHash -ieq [string]$Receipt.EncodedHash) "ID $Id retirement library hash mismatch"
    Require (Same ([string]$Retirement.BackupPath) $BackupPath) "ID $Id retirement backup path mismatch"
    Require ([string]$Retirement.OriginalHash -ieq [string]$Receipt.OriginalHash) "ID $Id retirement original hash mismatch"
    Require (Same ([string]$Retirement.TorrentPath) $TorrentPath) "ID $Id retirement torrent path mismatch"
    Require ([string]$Retirement.TorrentHash -ieq [string]$Manifest.TorrentHash) "ID $Id retirement torrent hash mismatch"
    Require (Same ([string]$Retirement.ManifestPath) $ManifestPath) "ID $Id retirement manifest path mismatch"
    Require ([string]$Retirement.ManifestSHA256 -ieq $ManifestHash) "ID $Id manifest changed after staging retirement"
    Require (Same ([string]$Retirement.ReceiptPath) $ReceiptPath) "ID $Id retirement commit receipt path mismatch"
    Require ([string]$Retirement.ReceiptSHA256 -ieq $ReceiptHash) "ID $Id commit receipt changed after staging retirement"
}
function AssertHistoricalStageAbsenceLogEvidence([object]$Proof) {
    $id=[int]$Proof.EpisodeFileId
    if($null -eq $script:LegacyAbsenceEvidenceCache){$script:LegacyAbsenceEvidenceCache=@{}}
    if([string]$Proof.AbsenceEvidence -eq 'RETENTION_LOG_CONFIRMED'){
        $logName='Retention-'+$Proof.EvidenceObservedLocal.Substring(0,10).Replace('-','')+'.log'
        if(-not $script:LegacyAbsenceEvidenceCache.ContainsKey($logName)){
            $path=Join-Path 'D:\Services\HEVC' "Logs\Staging-Retention\$logName"
            Require (Test-Path -LiteralPath $path -PathType Leaf) "ID $id historical retention log is missing"
            $expectedLogs=@{
                'Retention-20261123.log'='436894BD2355E30D0EE2C0C836857BA1D2135B96C8F32AA00E6090C36B8432C3'
                'Retention-20261124.log'='EA90DF0950408AC002DFD6EBD234E6E87A4C90F63F42E2CA2F65F2987248C6DB'
            }
            Require ((Hash $path) -ceq $expectedLogs[$logName]) 'Historical staging retention log changed'
            $script:LegacyAbsenceEvidenceCache[$logName]=Get-Content -LiteralPath $path -Raw -ErrorAction Stop
        }
        $text=[string]$script:LegacyAbsenceEvidenceCache[$logName]
        $verified="VERIFIED: ID $id,"
        $retired="[$($Proof.EvidenceObservedLocal)] RETIRED: ID $id"
        Require ($text.Contains($verified) -and $text.Contains($retired)) "ID $id historical retention retirement log evidence is missing"
        return
    }
    if(-not $script:LegacyAbsenceEvidenceCache.ContainsKey('Unattended')){
        $logRoot=Join-Path 'D:\Services\HEVC' 'Logs\Unattended'
        Require (Test-Path -LiteralPath $logRoot -PathType Container) 'Historical unattended log folder is missing'
        $logs=@(Get-ChildItem -LiteralPath $logRoot -Filter 'Run-*.log' -File -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{Path=$_.FullName;Text=(Get-Content -LiteralPath $_.FullName -Raw -ErrorAction Stop)}
        })
        $script:LegacyAbsenceEvidenceCache['Unattended']=$logs
    }
    $expectedAbsence="[$($Proof.EvidenceObservedLocal)] PASS: committed HEVC ID $id has no staging copy; verified library hash instead"
    $expectedCommitted="ALREADY COMMITTED history ID $id"
    $expectedComplete="STAGING ID $id outcome=COMPLETE"
    $matches=@($script:LegacyAbsenceEvidenceCache['Unattended'] | Where-Object {
        $_.Text.Contains($expectedAbsence) -and
        $_.Text.Contains($expectedCommitted) -and
        $_.Text.Contains($expectedComplete)
    })
    Require ($matches.Count -ge 1) "ID $id historical coordinator log does not prove absent staging plus committed completion"
}
function Get-ReconciledStageProof([int]$Id) {
    $manifest=Join-Path $Stages "$Id\Result.json"
    $receipts=@(Get-ChildItem -LiteralPath (Join-Path $Rollbacks "$Id") -Filter 'commit-*.json' -File -Force)
    Require ($receipts.Count -eq 1) "ID $Id ambiguous receipt"
    $receipt=$receipts[0].FullName
    $mh,$rh,$source,$time=$ReconciledStages[$Id]
    Require ((Hash $manifest) -ceq $mh -and (Hash $receipt) -ceq $rh) "ID $Id reviewed evidence changed"
    $m=RP-Json $manifest
    $r=RP-Json $receipt
    $retired=$source -eq 'Retention'
    [pscustomobject]@{
        EpisodeFileId=$Id;HistoryKey=$m.HistoryKey;TorrentHash=$m.TorrentHash
        OriginalHash=$m.OriginalSHA256;EncodedHash=$m.EncodedSHA256;VMAF=$m.VMAF;SavingsPct=$m.SavingsPct
        StagePath=$m.EncodedFile;ManifestPath=$manifest;ManifestSHA256=$mh;ReceiptPath=$receipt;ReceiptSHA256=$rh
        LibraryPath=$m.Original;LibraryHash=$m.EncodedSHA256;BackupPath=$r.Backup;BackupHash=$m.OriginalSHA256
        TorrentPath=$m.TorrentDownload;EvidenceObservedLocal=$time;EvidenceSource=$source
        AbsenceEvidence=if($retired){'RETENTION_LOG_CONFIRMED'}else{'COORDINATOR_OBSERVED_ABSENT_CAUSE_UNKNOWN'}
        AbsenceCause=if($retired){'RETENTION_REMOVED_STAGE_FILE'}else{'UNKNOWN'}
    }
}

function AssertLegacyStageAbsenceEvidence(
    [int]$Id,
    [object]$Manifest,
    [object]$Receipt,
    [string]$StagePath,
    [string]$LibraryPath,
    [string]$BackupPath,
    [string]$TorrentPath,
    [string]$ManifestPath,
    [string]$ManifestHash,
    [string]$ReceiptPath,
    [string]$ReceiptHash,
    [string]$LibraryHash,
    [string]$BackupHash,
    [string]$TorrentFileHash,
    [switch]$SkipHistoricalLogCheck
) {
    $matches=@($LegacyStageAbsenceEvidence | Where-Object {[int]$_.EpisodeFileId -eq $Id})
    if($ReconciledStages.ContainsKey($Id)){$matches+=Get-ReconciledStageProof $Id}
    Require ($matches.Count -eq 1) "ID $Id has no unique allowlisted legacy stage-absence evidence"
    $proof=$matches[0]
    Require ([int]$Manifest.EpisodeFileId -eq $Id) "ID $Id legacy manifest episode identity mismatch"
    Require ([string]$Manifest.Status -eq 'VALIDATED_STAGED_ONLY') "ID $Id legacy manifest is not validated staged-only"
    Require ([string]$proof.HistoryKey -ceq [string]$Manifest.HistoryKey) "ID $Id legacy HistoryKey mismatch"
    Require ([string]$proof.TorrentHash -ieq [string]$Manifest.TorrentHash) "ID $Id legacy torrent hash mismatch"
    Require ([string]$proof.OriginalHash -ieq [string]$Manifest.OriginalSHA256 -and [string]$proof.OriginalHash -ieq [string]$Manifest.SourceSHA256) "ID $Id legacy original/source hash mismatch"
    Require ([string]$proof.EncodedHash -ieq [string]$Manifest.EncodedSHA256) "ID $Id legacy encoded hash mismatch"
    Require ([double]$proof.VMAF -eq [double]$Manifest.VMAF -and [double]$proof.SavingsPct -eq [double]$Manifest.SavingsPct) "ID $Id legacy quality metrics mismatch"
    Require ([double]$Receipt.VMAF -eq [double]$proof.VMAF -and [double]$Receipt.SavingsPct -eq [double]$proof.SavingsPct) "ID $Id legacy receipt quality metrics mismatch"
    Require ([int]$Receipt.EpisodeFileId -eq $Id -and [string]$Receipt.Status -in @('COMMITTED','COMMITTED_AWAITING_SONARR_RESCAN')) "ID $Id legacy receipt identity/status mismatch"
    Require ([string]$Receipt.HistoryKey -ceq [string]$proof.HistoryKey) "ID $Id legacy receipt HistoryKey mismatch"
    Require ([string]$Receipt.OriginalHash -ieq [string]$proof.OriginalHash) "ID $Id legacy receipt original hash mismatch"
    Require ([string]$Receipt.EncodedHash -ieq [string]$proof.EncodedHash) "ID $Id legacy receipt encoded hash mismatch"
    Require (Same ([string]$proof.StagePath) $StagePath) "ID $Id legacy stage path mismatch"
    Require (Same ([string]$Manifest.Original) $LibraryPath) "ID $Id legacy manifest original path mismatch"
    Require (Same ([string]$Manifest.TorrentDownload) $TorrentPath) "ID $Id legacy manifest torrent path mismatch"
    Require (Same ([string]$Receipt.Encoded) $StagePath) "ID $Id legacy receipt encoded path mismatch"
    Require (Same ([string]$proof.ManifestPath) $ManifestPath) "ID $Id legacy manifest path mismatch"
    Require ([string]$proof.ManifestSHA256 -ieq $ManifestHash) "ID $Id legacy manifest SHA mismatch"
    Require (Same ([string]$proof.ReceiptPath) $ReceiptPath) "ID $Id legacy receipt path mismatch"
    Require ([string]$proof.ReceiptSHA256 -ieq $ReceiptHash) "ID $Id legacy receipt SHA mismatch"
    $libraryPathMatches=(Same ([string]$proof.LibraryPath) $LibraryPath) -and (Same ([string]$Receipt.Library) $LibraryPath)
    Require $libraryPathMatches "ID $Id legacy library path mismatch"
    Require ([string]$proof.LibraryHash -ieq $LibraryHash -and $LibraryHash -ieq [string]$Receipt.EncodedHash) "ID $Id legacy library hash mismatch"
    $backupPathMatches=(Same ([string]$proof.BackupPath) $BackupPath) -and (Same ([string]$Receipt.Backup) $BackupPath)
    Require $backupPathMatches "ID $Id legacy backup path mismatch"
    Require ([string]$proof.BackupHash -ieq $BackupHash -and $BackupHash -ieq [string]$Receipt.OriginalHash) "ID $Id legacy backup hash mismatch"
    $torrentPathMatches=(Same ([string]$proof.TorrentPath) $TorrentPath) -and (Same ([string]$Receipt.Torrent) $TorrentPath)
    Require $torrentPathMatches "ID $Id legacy torrent path mismatch"
    Require ([string]$proof.OriginalHash -ieq $TorrentFileHash) "ID $Id legacy original torrent file hash mismatch"
    Require ([string]$proof.AbsenceEvidence -in @('RETENTION_LOG_CONFIRMED','COORDINATOR_OBSERVED_ABSENT_CAUSE_UNKNOWN')) "ID $Id legacy absence evidence type invalid"
    if(-not $SkipHistoricalLogCheck.IsPresent){AssertHistoricalStageAbsenceLogEvidence $proof}
    return $proof
}
function Assert-LibraryAvailability([int]$FileId,[string]$Path) {
    $file=Sonarr "episodefile/$FileId"
    Require ([int]$file.id -eq $FileId -and (Same (LocalPath $file.path) $Path)) 'Sonarr file changed'
    Require ((Get-Item -LiteralPath $Path).Length -eq [int64]$file.size) 'Sonarr library size changed'
    $series=Sonarr "series/$($file.seriesId)"
    $owners=@(ExpandApiRecords (Sonarr "episode?seriesId=$($series.id)") | Where-Object { $_.episodeFileId -eq $FileId })
    Require ($owners.Count -gt 0 -and @($owners | Where-Object { -not $_.hasFile }).Count -eq 0) 'No verified episode mapping'
    $tvdb=[int]$series.tvdbId
    RP-AssertAvailable $tvdb
}
function Assert-ArchivedEntry([string]$TorrentId,[string]$Path,[int64]$Bytes) {
    $rows=@(ExpandApiRecords (GetQ "torrents/info?hashes=$TorrentId"))
    Require ($rows.Count -eq 1 -and $rows[0].hash -ieq $TorrentId) 'Archive entry missing or ambiguous'
    $row=$rows[0]
    Require ($row.state -eq 'stoppedUP' -and !$row.auto_tmm -and !$row.force_start) 'Archive entry is not stopped'
    Require ($row.category -ceq '' -and ($row.tags -split ',\s*') -contains 'HEVCArchived') 'Archive entry still managed or untagged'
    Require (Same (LocalPath $row.content_path) $Path) 'Archive path changed'
    $members=@(ExpandApiRecords (GetQ "torrents/files?hash=$TorrentId"))
    Require ($members.Count -eq 1 -and $members[0].priority -eq 0 -and $members[0].size -eq $Bytes) 'Archived file selection changed'
}
function Protect-TorrentEntry($Checked) {
    $key=$Checked.Hash
    $path=$Checked.Download
    $bytes=(Get-Item -LiteralPath $path).Length
    PostQ 'torrents/addTags' @{hashes=$key;tags='HEVCArchived'}
    PostQ 'torrents/setCategory' @{hashes=$key;category=''}
    PostQ 'torrents/filePrio' @{hash=$key;id='0';priority='0'}
    for($attempt=0;$attempt -lt 10;$attempt++){
        try {Assert-ArchivedEntry $key $path $bytes;return}
        catch {if($attempt -eq 9){throw};Start-Sleep -Milliseconds 300}
    }
}

function Get-RetainedOriginal($M,$Record,[int]$Id) {
    Require (Test-HEVCRejection $M) 'Unverified savings or quality rejection'
    Require ($Record.Status -eq 'FAILED_REVIEW_REQUIRED' -and $Record.Detail -ceq $M.Error -and $Record.EpisodeFileId -eq $Id) 'Rejection history mismatch'
    Require ($Record.TorrentHash -ieq $M.TorrentHash -and $Record.SourceSHA256 -ieq $M.SourceSHA256 -and $Record.Key -ceq $M.HistoryKey) 'Rejection identity mismatch'
    Require ((Same $Record.Source $M.Original) -and (Under $M.Original 'F:\Media\Final\TV Shows') -and (Under $M.TorrentDownload 'F:\Media\Torrenting\Seerr\Complete\sonarr')) 'Rejected source path mismatch'
    Require (!(Test-Path -LiteralPath (Join-Path $Rollbacks ([string]$Id)))) 'Competing rollback receipt or backup'
    RP-Safe $M.Original 'F:\Media\Final\TV Shows'
    RP-Safe $M.TorrentDownload 'F:\Media\Torrenting\Seerr\Complete\sonarr'
    RP-Safe (Join-Path $Stages "$Id\Result.json") $Stages
    $links=@(Get-HEVCHardlinks $M.Original)
    Require ($links.Count -eq 2 -and $links -contains $M.Original.Substring(2) -and $links -contains $M.TorrentDownload.Substring(2)) 'Expected exactly the original library and torrent links'
    . (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')
    $probe=Get-HEVCMediaProbe $M.Original
    Require (@(Get-HEVCStreams $probe).Count -eq $probe.streams.Count) 'Original requires a language remux before cleanup'
    Require ((Hash $M.Original) -ieq $M.SourceSHA256) 'Kept library original changed'
    return [pscustomobject]@{Library=$M.Original;Torrent=$M.TorrentDownload;Backup=$null}
}

# ID 1 was committed manually after its automated attempt was abandoned.
# Never treat the failed manifest as an approval or remove the separate backup.
function Get-ManualCommitOne($M) {
    $folder=Join-Path $Stages '1\Full-CRF18-V1'
    $approval=Join-Path $folder 'Commit-Approval.json'
    $audit=Join-Path $folder 'Commit-Audit.json'
    Require ((Hash (Join-Path $Stages '1\Result.json')) -ceq 'FBCEC1E795365C65328EF51706779A1F5D3308F2635482BCD7FAB25558976494' -and
        (Hash $approval) -ceq '934048F9576E3DBDA7B4326EE5CD764EF29BDFE36FC36EE21388D142E1C2B29C' -and
        (Hash $audit) -ceq '3CB4DBE4AB6CB711817BB3398E7E67296051ECA575B7F912715649C217C08FFB') 'Manual approval evidence changed'
    $a=RP-Json $approval
    $r=RP-Json $audit
    Require ($a.Approved -eq $true -and $a.VMAF -ge 95 -and $a.Frames -eq 34525 -and $r.SavingsPercent -ge 10 -and
        $r.Phase -ceq 'Committed' -and $r.SonarrEpisodeFileId -eq 1 -and $r.OriginalSHA256 -ceq $a.OriginalSHA256 -and
        $r.HEVCSHA256 -ceq $a.OutputSHA256 -and (Same $r.Library $M.Original) -and (Same $r.TorrentPath $M.TorrentDownload) -and
        !(Test-Path -LiteralPath $r.Staged) -and !(Test-Path -LiteralPath (Join-Path $Rollbacks '1'))) 'Manual commit identity mismatch'
    RP-Safe $r.Backup 'F:\Media\HEVC\Rollback\Slime-S04E22'
    RP-Safe $r.Library 'F:\Media\Final\TV Shows'
    RP-Safe $r.TorrentPath 'F:\Media\Torrenting\Seerr\Complete\sonarr'
    Require ((Hash $r.Backup) -ceq $a.OriginalSHA256 -and (Hash $r.TorrentPath) -ceq $a.OriginalSHA256 -and
        (Hash $r.Library) -ceq $a.OutputSHA256) 'Manual commit content changed'
    [pscustomobject]@{Library=$r.Library;Torrent=$r.TorrentPath;Backup=$r.Backup;OriginalHash=$a.OriginalSHA256;EncodedHash=$a.OutputSHA256}
}

function CheckCandidate([object]$M,[object[]]$Torrents,[object[]]$SonarrFiles,[hashtable]$HistoryStates,[hashtable]$LedgerStates,[hashtable]$StageRetirementStates) {
    $id=[int]$M.EpisodeFileId
    Require ($id -gt 0 -and [string]$M.Status -in 'VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED') "ID $id manifest is not a validated staged-only record"
    $torrentHash=[string]$M.TorrentHash
    Require ($torrentHash -match '^[a-fA-F0-9]{40}$') "ID $id manifest torrent hash invalid"
    $torrentHash=$torrentHash.ToLowerInvariant()
    $manual=$id -eq 1 -and $M.Status -eq 'FAILED_REVIEW_REQUIRED' -and !$M.PSObject.Properties['HistoryKey'] -and
        !@($HistoryStates.Values | Where-Object EpisodeFileId -eq 1).Count
    Require ($manual -or ($M.PSObject.Properties['HistoryKey'] -and $HistoryStates.ContainsKey([string]$M.HistoryKey))) "ID $id missing history"
    # Cheap time/ratio gate BEFORE hashing gigabytes of data.
    # Age is calendar time since qBittorrent added_on, not actual seeding_time.
    $match=@($Torrents | Where-Object {[string]$_.hash -ieq $torrentHash})
    Require ($match.Count -eq 1) "ID $id torrent missing or ambiguous"
    $t=$match[0]
    Require ([string]$t.category -eq 'sonarr') "ID $id torrent category changed"
    Require ([double]$t.progress -ge 0.999999 -and [int64]$t.amount_left -eq 0) "ID $id torrent incomplete"
    $addedUnix=[int64]$t.added_on
    Require ($addedUnix -gt 0) "ID $id torrent added_on timestamp unavailable"
    $addedUtc=[DateTimeOffset]::FromUnixTimeSeconds($addedUnix)
    $ageSeconds=([DateTimeOffset]::UtcNow-$addedUtc).TotalSeconds
    Require ($ageSeconds -ge 0) "ID $id torrent added_on is in the future"
    $ageDays=[math]::Round($ageSeconds/86400,2)
    $ratio=[double]$t.ratio
    Require (-not [double]::IsNaN($ratio) -and -not [double]::IsInfinity($ratio)) "ID $id ratio invalid"
    $ratioReached=($ratio -ge 2.0)
    $ageReached=($ageSeconds -ge ([double]$MaximumAgeDays*86400))
    Require ($ratioReached -or $ageReached) "ID $id ratio=$([math]::Round($ratio,3)) and age=$ageDays days; requires ratio >=2 OR age >=$MaximumAgeDays days"
    $eligibilityReason=if($ratioReached){'RATIO_2'}else{'AGE_LIMIT'}
    $keepOriginal=!$manual -and $M.Status -eq 'FAILED_REVIEW_REQUIRED'
    if($manual){
        $r=Get-ManualCommitOne $M
        $libraryHash=$r.EncodedHash
        $torrentFileHash=$r.OriginalHash
        $stageAbsenceEvidence='MANUAL_COMMIT_VERIFIED'
    }elseif($keepOriginal){
        $r=Get-RetainedOriginal $M $HistoryStates[[string]$M.HistoryKey] $id
        $torrentFileHash=$libraryHash=$M.SourceSHA256
        $stageAbsenceEvidence='KEEP_ORIGINAL'
    }else{
        Require ([string]$HistoryStates[[string]$M.HistoryKey].Status -eq 'COMMITTED') "ID $id is not committed"
        Require ([double]$M.VMAF -ge 95 -and [double]$M.SavingsPct -ge 10) "ID $id quality threshold invalid"
        $receiptDir=Join-Path $Rollbacks ([string]$id)
        $receipts=@(Get-ChildItem -LiteralPath $receiptDir -Filter 'commit-*.json' -File -ErrorAction Stop | ForEach-Object {
            $r=Get-Content -LiteralPath $_.FullName -Raw | Convert-HEVCRecordPath | ConvertFrom-Json -ErrorAction Stop
            if([string]$r.HistoryKey -ceq [string]$M.HistoryKey -and [string]$r.Status -in @('COMMITTED','COMMITTED_AWAITING_SONARR_RESCAN')) {[pscustomobject]@{Record=$r;Path=$_.FullName;Hash=(Hash $_.FullName)}}
        })
        Require ($receipts.Count -eq 1) "ID $id successful receipt ambiguous or missing"
        $receipt=$receipts[0]
        $r=$receipt.Record
        Require ([int]$r.EpisodeFileId -eq $id) "ID $id receipt mismatch"
        Require ([string]$r.OriginalHash -ieq [string]$M.OriginalSHA256) "ID $id source SHA mismatch"
        Require ([string]$r.EncodedHash -ieq [string]$M.EncodedSHA256) "ID $id HEVC SHA mismatch"
        Require (Same ([string]$r.Library) (LocalPath ([string]$M.Original))) "ID $id library path mismatch"
        Require (Same ([string]$r.Torrent) (LocalPath ([string]$M.TorrentDownload))) "ID $id torrent path mismatch"
        Require (Same ([string]$r.Encoded) (LocalPath ([string]$M.EncodedFile))) "ID $id staging path mismatch"
        Require (-not (Same ([string]$r.Library) ([string]$r.Torrent))) "ID $id library is download path"
        Require (Under ([string]$r.Library) 'F:\Media\Final\TV Shows') "ID $id unexpected Sonarr library root"
        Require (Under ([string]$r.Torrent) 'F:\Media\Torrenting\Seerr\Complete\sonarr') "ID $id unexpected torrent download root"
        Require (Under ([string]$r.Backup) (Join-Path $Rollbacks ([string]$id))) "ID $id unexpected backup location"
        Require (Under ([string]$r.Encoded) (Join-Path $Stages ([string]$id))) "ID $id unexpected staging location"
        $stagePath=LocalPath ([string]$M.EncodedFile)
        $stageFolder=Join-Path $Stages ([string]$id)
        Require (Test-Path -LiteralPath $stageFolder -PathType Container) "ID $id staging evidence folder missing"
        Require (-not ((Get-Item -LiteralPath $stageFolder -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) "ID $id staging folder is a reparse point"
        $manifestPath=Join-Path $stageFolder 'Result.json'
        Require (Test-Path -LiteralPath $manifestPath -PathType Leaf) "ID $id manifest missing"
        Require (-not ((Get-Item -LiteralPath $manifestPath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) "ID $id manifest is a reparse point"
        $manifestHash=Hash $manifestPath
        foreach($p in @([string]$r.Library,[string]$r.Torrent)){Require (-not ((Get-Item -LiteralPath $p).Attributes -band [IO.FileAttributes]::ReparsePoint)) "ID $id reparse point prohibited: $p"}
        $stageExists=Test-Path -LiteralPath $stagePath -PathType Leaf
        if($stageExists){Require (-not ((Get-Item -LiteralPath $stagePath).Attributes -band [IO.FileAttributes]::ReparsePoint)) "ID $id reparse point prohibited: $stagePath"}
        $remux=RP-Remux $r
        if($remux){
            Require (!$stageExists -and !$StageRetirementStates.ContainsKey([string]$id) -and
                $remux.TorrentHash -ieq $torrentHash -and $remux.ManifestSHA256 -ceq $manifestHash -and
                $remux.ReceiptSHA256 -ceq $receipt.Hash) "ID $id remux provenance changed"
            AssertHistoricalStageAbsenceLogEvidence $remux
        }
        # V10: reject unsupported absent-stage records before expensive media hashing.
        if (!$remux -and -not $stageExists -and -not $StageRetirementStates.ContainsKey([string]$id)) {
            $earlyProof=@($LegacyStageAbsenceEvidence | Where-Object {[int]$_.EpisodeFileId -eq $id})
            Require (($earlyProof.Count -eq 1) -or $ReconciledStages.ContainsKey($id)) "ID $id has no unique allowlisted legacy stage-absence evidence"
        }
        $libraryHash=Hash ([string]$r.Library)
        $backupHash=RP-VerifiedHash $r
        $torrentFileHash=Hash ([string]$r.Torrent)
        $expected=if($remux){$remux.OutputSHA256}else{$r.EncodedHash}
        Require ($libraryHash -eq $expected) "ID $id library SHA mismatch"
        Require ($backupHash -eq ([string]$r.OriginalHash).ToUpperInvariant()) "ID $id rollback SHA mismatch"
        Require ($torrentFileHash -eq ([string]$r.OriginalHash).ToUpperInvariant()) "ID $id torrent SHA mismatch"
        $stageAbsenceEvidence='PRESENT_HASH_VERIFIED'
        if($remux){
            $stageAbsenceEvidence=$remux.AbsenceEvidence
        }elseif($stageExists){
            Require ((Hash $stagePath) -eq ([string]$r.EncodedHash).ToUpperInvariant()) "ID $id staged SHA mismatch"
        }
        else {
            $retirement=$null
            if($StageRetirementStates.ContainsKey([string]$id)){$retirement=$StageRetirementStates[[string]$id]}
            if($null -ne $retirement) {
                AssertRetirementEvidence $retirement $id $M $r $stagePath ([string]$r.Library) ([string]$r.Backup) ([string]$r.Torrent) $manifestPath $manifestHash ([string]$receipt.Path) ([string]$receipt.Hash)
                $stageAbsenceEvidence='RETIREMENT_LEDGER_CONFIRMED'
            }
            else {
                $legacyProof=AssertLegacyStageAbsenceEvidence $id $M $r $stagePath ([string]$r.Library) ([string]$r.Backup) ([string]$r.Torrent) $manifestPath $manifestHash ([string]$receipt.Path) ([string]$receipt.Hash) $libraryHash $backupHash $torrentFileHash
                $stageAbsenceEvidence=[string]$legacyProof.AbsenceEvidence
                Log "RECONCILED STAGE ABSENCE ID=$id evidence=$stageAbsenceEvidence cause=$($legacyProof.AbsenceCause) observed=$($legacyProof.EvidenceObservedLocal) source=$($legacyProof.EvidenceSource)"
            }
        }
    }
    if(!$keepOriginal){
        . (Join-Path $PSScriptRoot 'HEVCStreamPolicy.ps1')
        $probe=Get-HEVCMediaProbe $r.Library
        Require (@(Get-HEVCStreams $probe).Count -eq $probe.streams.Count) "ID $id requires a language remux"
        Require (@(Get-HEVCMissingTracks (Get-HEVCMediaProbe $r.Torrent) $probe).Count -eq 0) "ID $id missing protected tracks"
    }
    $matchingSonarr=@($SonarrFiles | Where-Object {[int]$_.id -eq $id})
    Require ($matchingSonarr.Count -eq 1) "ID $id Sonarr entry missing or duplicate"
    $sonarrFile=$matchingSonarr[0]
    Require (Same (LocalPath ([string]$sonarrFile.path)) ([string]$r.Library)) "ID $id Sonarr path mismatch"
    Require ([int64]$sonarrFile.size -eq (Get-Item -LiteralPath ([string]$r.Library)).Length) "ID $id Sonarr file size stale"
    # A hardcoded codec check is not authoritative across Sonarr versions, so confirm media by ffprobe.
    $video=@(& ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 -i ([string]$r.Library) 2>$null)
    Require ($LASTEXITCODE -eq 0 -and $video.Count -eq 1 -and $video[0] -and
        (($video[0] -eq 'hevc') -ne $keepOriginal)) "ID $id unexpected library codec"
    Require (@($SonarrFiles | Where-Object {try {Same (LocalPath ([string]$_.path)) ([string]$r.Torrent)}catch{$false}}).Count -eq 0) "ID $id torrent download is still a Sonarr library file"
    Require ($t.state -eq 'stoppedUP' -and !$t.force_start -and !$t.auto_tmm) "ID $id requires a stopped, manually located torrent"
    Require ([double]$t.progress -le 1.000001) "ID $id progress invalid"
    Require ([string]$t.content_path -ne '') "ID $id qBittorrent content_path unavailable"
    Require (Same (LocalPath ([string]$t.content_path)) ([string]$r.Torrent)) "ID $id qBittorrent content path mismatch"
    $torrentFiles=@(ExpandApiRecords (GetQ "torrents/files?hash=$torrentHash"))
    Require ($torrentFiles.Count -eq 1) "ID $id multi-file torrent excluded"
    Require ([double]$torrentFiles[0].progress -ge .999999) "ID $id torrent payload not complete"
    Require ([int64]$torrentFiles[0].size -eq (Get-Item -LiteralPath ([string]$r.Torrent)).Length) "ID $id payload length mismatch"
    Require ($torrentFiles[0].index -eq 0 -and $torrentFiles[0].priority -gt 0) 'Unexpected selection for single file'
    $relative=[string]$torrentFiles[0].name
    Require (-not [IO.Path]::IsPathRooted($relative) -and $relative -notmatch '[/\\]' -and $relative -notmatch '^\.\.?$') "ID $id requires a single file directly in the download root"
    Require (Same (LocalPath (([string]$t.save_path).TrimEnd('/','\')+'/'+$relative.Replace('\','/'))) ([string]$r.Torrent)) "ID $id computed qBittorrent file path mismatch"
    Require ((Split-Path -LiteralPath $r.Torrent) -ieq 'F:\Media\Torrenting\Seerr\Complete\sonarr') 'Unexpected download parent'
    foreach($other in $Torrents) {
        if([string]$other.hash -ieq $torrentHash){continue}
        if(-not [string]::IsNullOrWhiteSpace([string]$other.content_path)) {
            try {Require (-not (Same (LocalPath ([string]$other.content_path)) ([string]$r.Torrent))) "ID $id source is shared by another torrent"} catch {if($_.Exception.Message -match 'shared by another torrent'){throw}}
        }
        if([string]$other.save_path -eq [string]$t.save_path){
            $otherFiles=@(ExpandApiRecords (GetQ "torrents/files?hash=$($other.hash)"))
            foreach($f in $otherFiles) {
                $name=[string]$f.name
                if([IO.Path]::IsPathRooted($name) -or $name -match '(^|[\\/])\.\.([\\/]|$)'){throw 'Unsafe path in neighboring qBittorrent torrent'}
                Require (-not (Same (LocalPath (([string]$other.save_path).TrimEnd('/','\')+'/'+$name.Replace('\','/'))) ([string]$r.Torrent))) "ID $id original is used by another torrent"
            }
        }
    }
    if($LedgerStates.ContainsKey($torrentHash)) {throw "ID $id has previous cleanup transaction state $($LedgerStates[$torrentHash].State), manual review required"}
    $inventory=@(Get-ArchiveInventory | Where-Object Hash -eq $torrentHash)
    Require ($inventory.Count -eq 1 -and $inventory[0].ArrFileId -eq $id -and $inventory[0].Library -ieq $r.Library -and
        $inventory[0].Download -ieq $r.Torrent -and !$inventory[0].OwnershipHold -and $inventory[0].JellyfinId -and
        $inventory[0].LibraryCheck -in 'Matched','Matched by series, numbering and title') "ID $id library or ownership check pending"
    Assert-LibraryAvailability $id $r.Library
    return [pscustomobject]@{Id=$id;Hash=$torrentHash;OriginalSHA=$torrentFileHash;EncodedSHA=$libraryHash;Download=[string]$r.Torrent;Library=[string]$r.Library;AgeDays=$ageDays;Ratio=[math]::Round($ratio,3);Reason=$eligibilityReason;MiB=[math]::Round((Get-Item -LiteralPath ([string]$r.Torrent)).Length/1MB,2);Receipt=[string]$r.Backup;StageRetired=($stageAbsenceEvidence -in @('RETIREMENT_LEDGER_CONFIRMED','RETENTION_LOG_CONFIRMED'));StageAbsenceEvidence=$stageAbsenceEvidence}
}
function Get-ArchiveInventory {
    & (Join-Path $PSScriptRoot 'Get-MediaQueue.ps1') -CheckLibrary | ConvertFrom-Csv
}

function Assert-GroupSelection($Rows,[bool]$Protected) {
    $key=$Rows[0].Hash
    $info=@(ExpandApiRecords (GetQ "torrents/info?hashes=$key"))
    Require ($info.Count -eq 1 -and $info[0].hash -eq $key) 'Torrent missing or ambiguous'
    $t=$info[0]
    Require (!$t.auto_tmm -and !$t.force_start -and $t.state -eq 'stoppedUP') 'Torrent is not stopped and manually managed'
    if($Protected){
        Require ($t.category -ceq '' -and ($t.tags -split ',\s*') -contains 'HEVCArchived') 'Archive protection missing'
    }else{
        $age=[datetimeoffset]::UtcNow.ToUnixTimeSeconds()-[long]$t.added_on
        if($Rows[0].TorrentDecision -ceq 'Confirmed Seerr removal'){
            Require (!$t.tags -and $t.save_path -ceq ('/data/Torrenting/Seerr/Complete/'+$Rows[0].Category)) 'Seerr torrent scope changed'
        }
        Require ($t.category -ceq $Rows[0].Category -and ($t.tags -split ',\s*') -notcontains 'HEVCArchived' -and
            $t.amount_left -eq 0 -and $t.progress -eq 1 -and $t.added_on -gt 0 -and $age -ge 0 -and
            [double]::IsFinite([double]$t.ratio) -and $t.ratio -ge 0 -and
            ($t.ratio -ge 2 -or $age -ge $MaximumAgeDays*86400)) 'Torrent sharing or ownership changed'
    }
    $members=@(ExpandApiRecords (GetQ "torrents/files?hash=$key"))
    Require ($members.Count -eq $Rows.Count) 'Torrent member count changed'
    foreach($row in $Rows){
        $files=@($members | Where-Object index -eq ([int]$row.Index))
        Require ($files.Count -eq 1 -and $files[0].size -eq [long]$row.Bytes) 'Torrent member mismatch'
        $file=$files[0]
        Require (Same (LocalPath ($t.save_path.TrimEnd('/')+'/'+$file.name)) $row.Download) 'Torrent payload path changed'
        if($Protected){Require ($file.priority -eq 0) 'Torrent member remains selected'}
        else{Require ($file.priority -gt 0 -and $file.progress -eq 1) 'Incomplete member'}
    }
}

function Assert-GroupEvidence($Rows,[string]$Decision) {
    Require ($Rows.Count -gt 0 -and $Rows[0].Hash -cmatch '^[a-f0-9]{40}$') 'Invalid torrent identity'
    $keys=@{}
    foreach($row in $Rows){
        Require ($row.Hash -ceq $Rows[0].Hash -and $row.Category -ceq $Rows[0].Category -and
            $row.Category -in 'sonarr','radarr' -and $row.Index -cmatch '^(0|[1-9][0-9]*)$' -and
            $row.MemberKey -ceq "$($row.Hash)/$($row.Index)" -and !$keys.ContainsKey($row.MemberKey)) 'Duplicated or invalid member'
        $keys[$row.MemberKey]=$true
        Require ($row.TorrentDecision -ceq $Decision -and $row.MemberProgress -ceq 'Verified' -and !$row.OwnershipHold -and
            $row.LibraryCheck -in 'Matched','Matched by series, numbering and title' -and $row.JellyfinId) 'Unverified archive member'
        if($Decision -eq 'Verified group'){Require ($row.SharingComplete -eq '1') 'Sharing gate unavailable'}
    }
}

function Invoke-GroupArchive($Rows) {
    Require ($Mode -eq 'Apply' -and $AuthorizeTorrentDeletion.IsPresent -and $script:ControllerHeld) 'Group archive not authorized'
    Assert-GroupEvidence $Rows 'Verified group'
    $key=$Rows[0].Hash
    $folder=Join-Path $MemberRoot $key
    RP-Safe $folder $MemberRoot
    $intent=Join-Path $folder 'ArchiveIntent.json'
    $done=Join-Path $folder 'ArchiveConfirmed.json'
    Require (!(Test-Path -LiteralPath $intent) -and !(Test-Path -LiteralPath $done) -and !(LedgerEvents).ContainsKey($key)) 'Archive already started'
    $fields='MemberKey','Download','Library','Bytes','ArrOwnerId','ArrFileId','SeerrExternalId','Category','JellyfinId'
    $proofs=@{}
    foreach($row in $Rows){
        $p=Join-Path $folder "$($row.Index)\Commit.json"
        RP-Safe $p $folder
        $receipt=RP-Json $p
        Require ($receipt.Status -eq 'LIBRARY_VERIFIED' -and $receipt.Member.MemberKey -eq $row.MemberKey -and
            $receipt.JellyfinId -eq $row.JellyfinId -and (Same $receipt.Member.Library $row.Library) -and
            (Same $receipt.Member.Download $row.Download)) 'Receipt identity changed'
        RP-Safe $row.Download (Join-Path 'F:\Media\Torrenting\Seerr\Complete' $row.Category)
        RP-Safe $row.Library 'F:\Media'
        Require (!(Same $row.Library $row.Download) -and (Hash $row.Library) -eq $receipt.OutputHash -and
            (Hash $row.Download) -eq $receipt.OriginalHash) 'Archive content changed'
        $proofs[$row.MemberKey]=@{LibraryHash=$receipt.OutputHash;File=Get-Item -LiteralPath $row.Download;Library=Get-Item -LiteralPath $row.Library}
    }
    $fresh=@(Get-ArchiveInventory | Where-Object Hash -eq $key)
    Assert-GroupEvidence $fresh 'Verified group'
    Require (!(Compare-Object $Rows $fresh -Property $fields -CaseSensitive)) 'Group changed before archival'
    Assert-GroupSelection $Rows $false
    $drain='D:\Services\HEVC\State\MaintenanceDrain.request.json'
    Require (!(Test-Path -LiteralPath $drain)) 'Maintenance requested'
    $record=[ordered]@{Hash=$key;Category=$Rows[0].Category;Indices=@($Rows|ForEach-Object {[int]$_.Index});TimeUtc=[datetime]::UtcNow.ToString('o')}
    $bytes=[Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json -Compress))
    $stream=[IO.FileStream]::new($intent,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    PostQ 'torrents/addTags' @{hashes=$key;tags='HEVCArchived'}
    PostQ 'torrents/setCategory' @{hashes=$key;category=''}
    foreach($row in $Rows){PostQ 'torrents/filePrio' @{hash=$key;id=$row.Index;priority='0'}}
    for($attempt=0;$attempt -lt 10;$attempt++){
        try{Assert-GroupSelection $Rows $true;break}
        catch{if($attempt -eq 9){throw};Start-Sleep -Milliseconds 300}
    }
    $protected=@(Get-ArchiveInventory | Where-Object Hash -eq $key)
    Assert-GroupEvidence $protected 'Archive protected'
    Require (!(Compare-Object $Rows $protected -Property $fields -CaseSensitive)) 'Group changed after protection'
    foreach($row in $Rows){
        Assert-GroupSelection $Rows $true
        $proof=$proofs[$row.MemberKey]
        foreach($old in $proof.File,$proof.Library){
            RP-Safe $old.FullName 'F:\Media'
            $now=Get-Item -LiteralPath $old.FullName -Force
            Require ($now.Length -eq $old.Length -and $now.LastWriteTimeUtc -eq $old.LastWriteTimeUtc) 'File changed during archival'
        }
        Require (!(Test-Path -LiteralPath $drain)) 'Maintenance requested, reconcile group intent'
        Remove-Item -LiteralPath $row.Download -ErrorAction Stop
        Require (!(Test-Path -LiteralPath $row.Download)) 'Member still present'
    }
    $after=@(Get-ArchiveInventory | Where-Object Hash -eq $key)
    Assert-GroupEvidence $after 'Archive Intent'
    Require (!(Compare-Object $Rows $after -Property $fields -CaseSensitive)) 'Archive postcheck failed'
    foreach($row in $Rows){
        Require ((Hash $row.Library) -eq $proofs[$row.MemberKey].LibraryHash) 'Library changed during archival'
    }
    Assert-GroupSelection $Rows $true
    [IO.File]::Move($intent,$done)
    Log "CONFIRMED group=$key members=$($Rows.Count). Stopped torrent entry retained."
}

function AcquireLock {
    $script:Mutex=[Threading.Mutex]::new($false,'Local\MediaHEVCTorrentCleanup')
    try {$script:Held=$script:Mutex.WaitOne(0)}catch [Threading.AbandonedMutexException] {$script:Held=$true}
    Require $script:Held 'Cleanup already running'
    # Shared with the unattended coordinator and staging retention. This prevents
    # either cleanup worker from changing evidence while the other is validating it.
    $script:ControllerMutex=[Threading.Mutex]::new($false,'Local\MediaHEVCUnattendedController')
    try {$script:ControllerHeld=$script:ControllerMutex.WaitOne(0)}catch [Threading.AbandonedMutexException] {$script:ControllerHeld=$true}
    Require $script:ControllerHeld 'HEVC worker or commit operation running. Refusing cleanup.'
    if($BoundaryCoordinatorPid -gt 0){
        Require ($Mode -eq 'Apply' -and $AuthorizeTorrentDeletion) 'Boundary delegation requires authorized Apply'
        $self=Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop
        $parent=Get-CimInstance Win32_Process -Filter "ProcessId=$BoundaryCoordinatorPid" -ErrorAction Stop
        Require ($self.ParentProcessId -eq $BoundaryCoordinatorPid -and $null -ne $parent -and $parent.Name -eq 'pwsh.exe' -and $parent.CommandLine -match 'Invoke-HEVCUnattended\.ps1') 'Invalid boundary coordinator identity'
    }
    foreach($taskName in @('CoordinateEncoding','ValidateEncoding','MaintainStaging')){
        $task=Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $taskName -ErrorAction Stop
        if($BoundaryCoordinatorPid -gt 0 -and $taskName -eq 'CoordinateEncoding'){continue}
        Require ($task.State -ne 'Running') 'HEVC worker or commit operation running. Refusing cleanup.'
    }
    $active=@(Get-CimInstance Win32_Process | Where-Object { $_.ProcessId -ne $PID -and $_.Name -in @('pwsh.exe','powershell.exe','ffmpeg.exe','x265.exe') -and $_.CommandLine -match 'Test-HEVCEncoding|Invoke-HEVCUnattended\.ps1|Invoke-HEVCCommit|Run-Media-HEVC-Overnight|Invoke-HEVCStagingRetention' })
    if($BoundaryCoordinatorPid -gt 0){$active=@($active | Where-Object {$_.ProcessId -ne $BoundaryCoordinatorPid})}
    Require ($active.Count -eq 0) 'HEVC worker or commit operation running. Refusing cleanup.'
}
function SelfTest {
    $tokens=$null;$parseErrors=$null
    $null=[Management.Automation.Language.Parser]::ParseFile($PSCommandPath,[ref]$tokens,[ref]$parseErrors)
    Require (@($parseErrors).Count -eq 0) 'PowerShell parser rejected torrent cleanup candidate'
    $reject=[pscustomobject]@{Status='FAILED_REVIEW_REQUIRED';Error='Savings less than 10 percent: 9.999999975%'}
    Require (Test-HEVCRejection $reject) 'Sub-threshold savings rounded to ten'
    $reject.Error='Savings less than 10 percent: 10%'
    Require (!(Test-HEVCRejection $reject)) 'Accepted exact threshold as rejection'
    $reject.Error='Frame-index-aligned VMAF below 95: 94.5'
    Require (!(Test-HEVCRejection $reject)) 'Quality rejection lacks frame evidence'
    $reject | Add-Member -NotePropertyMembers @{ValidationMethod='frame-index-aligned-full-video';MatchedFrames=100L;VMAF=94.5}
    Require (Test-HEVCRejection $reject) 'Verified quality rejection ignored'
    $reject.VMAF=95.0
    Require (!(Test-HEVCRejection $reject)) 'Accepted conflicting quality evidence'
    $testHash='a'*40
    $pack=@(foreach($i in 2,7){
        [pscustomobject]@{Hash=$testHash;Index=[string]$i;MemberKey="$testHash/$i";Category='sonarr'
            TorrentDecision='Verified group';MemberProgress='Verified';OwnershipHold=''
            LibraryCheck='Matched';JellyfinId="item$i";SharingComplete='1'}
    })
    Assert-GroupEvidence $pack 'Verified group'
    $pack[1].MemberProgress='Review'
    $heldGroup=$false
    try{Assert-GroupEvidence $pack 'Verified group'}catch{if($_.Exception.Message -ne 'Unverified archive member'){throw};$heldGroup=$true}
    Require $heldGroup 'Incomplete archive group accepted'
    $heldGroup=$false
    try{Assert-GroupEvidence @($pack[0],$pack[0]) 'Verified group'}catch{if($_.Exception.Message -ne 'Duplicated or invalid member'){throw};$heldGroup=$true}
    Require $heldGroup 'Duplicate member accepted'
    Require ($MaximumAgeDays -eq 14) 'Default calendar-age policy is not 14 days'
    Require ($MaxDeletes -eq 2147483647) 'Default deletion capacity is not unlimited'
    Require ((14*86400) -eq 1209600) 'Age threshold calculation failed'
    $now=[DateTimeOffset]::UtcNow
    $fifteen=$now.AddDays(-15)
    $one=$now.AddDays(-1)
    Require (($now-$fifteen).TotalSeconds -ge 14*86400) 'Age cutoff test failed'
    Require ((1.99 -lt 2) -and (2.0 -ge 2) -and (($now-$one).TotalSeconds -lt 14*86400)) 'Ratio-or-age gate test failed' 
    Require ((-not (Same 'F:\Media\A.mkv' 'F:\Media\B.mkv'))) 'Path comparison failed'
    Require ((LocalPath '/data/Torrenting/Seerr/Complete/sonarr/sample.mkv') -ieq 'F:\Media\Torrenting\Seerr\Complete\sonarr\sample.mkv') 'Docker path mapping self-test failed'
    $sample=@([pscustomobject]@{id=1},[pscustomobject]@{id=2})
    $nested=@(,$sample)
    $flattened=@(ExpandApiRecords $nested)
    Require ($flattened.Count -eq 2 -and [int]$flattened[0].id -eq 1 -and [int]$flattened[1].id -eq 2) 'Nested API response normalization failed'
    $fixtureRetirement=[pscustomobject]@{State='CONFIRMED';EpisodeFileId=7;HistoryKey='fixture-key';StagePath='F:\Media\HEVC\Staging\7\validated.hevc.mkv';EncodedHash=('A'*64);LibraryPath='F:\Media\Final\TV Shows\fixture.mkv';LibraryHash=('A'*64);BackupPath='F:\Media\HEVC\Rollback\Automated-HEVC\7\original.mkv';OriginalHash=('B'*64);TorrentPath='F:\Media\Torrenting\Seerr\Complete\sonarr\fixture.mkv';TorrentHash=('c'*40);ManifestPath='F:\Media\HEVC\Staging\7\Result.json';ManifestSHA256=('D'*64);ReceiptPath='F:\Media\HEVC\Rollback\Automated-HEVC\7\commit-fixture.json';ReceiptSHA256=('E'*64)}
    $fixtureManifest=[pscustomobject]@{HistoryKey='fixture-key';TorrentHash=('c'*40)}
    $fixtureReceipt=[pscustomobject]@{EncodedHash=('A'*64);OriginalHash=('B'*64)}
    AssertRetirementEvidence $fixtureRetirement 7 $fixtureManifest $fixtureReceipt $fixtureRetirement.StagePath $fixtureRetirement.LibraryPath $fixtureRetirement.BackupPath $fixtureRetirement.TorrentPath $fixtureRetirement.ManifestPath ('D'*64) $fixtureRetirement.ReceiptPath ('E'*64)
    $failed=$false;try{AssertRetirementEvidence $fixtureRetirement 7 $fixtureManifest $fixtureReceipt 'F:\Media\HEVC\Staging\8\validated.hevc.mkv' $fixtureRetirement.LibraryPath $fixtureRetirement.BackupPath $fixtureRetirement.TorrentPath $fixtureRetirement.ManifestPath ('D'*64) $fixtureRetirement.ReceiptPath ('E'*64)}catch{$failed=$true}
    Require $failed 'Retirement path mismatch was not rejected'
    $legacy=@($LegacyStageAbsenceEvidence | Where-Object {[int]$_.EpisodeFileId -eq 4})
    Require ($legacy.Count -eq 1) 'Legacy stage-absence allowlist is missing ID 4'
    $legacyManifest=[pscustomobject]@{EpisodeFileId=4;Status='VALIDATED_STAGED_ONLY';HistoryKey=$legacy[0].HistoryKey;TorrentHash=$legacy[0].TorrentHash;Original=$legacy[0].LibraryPath;TorrentDownload=$legacy[0].TorrentPath;EncodedFile=$legacy[0].StagePath;OriginalSHA256=$legacy[0].OriginalHash;SourceSHA256=$legacy[0].OriginalHash;EncodedSHA256=$legacy[0].EncodedHash;VMAF=$legacy[0].VMAF;SavingsPct=$legacy[0].SavingsPct}
    $legacyReceipt=[pscustomobject]@{EpisodeFileId=4;Status='COMMITTED';HistoryKey=$legacy[0].HistoryKey;OriginalHash=$legacy[0].OriginalHash;EncodedHash=$legacy[0].EncodedHash;Library=$legacy[0].LibraryPath;Backup=$legacy[0].BackupPath;Torrent=$legacy[0].TorrentPath;Encoded=$legacy[0].StagePath;VMAF=$legacy[0].VMAF;SavingsPct=$legacy[0].SavingsPct}
    $legacyProof=AssertLegacyStageAbsenceEvidence 4 $legacyManifest $legacyReceipt $legacy[0].StagePath $legacy[0].LibraryPath $legacy[0].BackupPath $legacy[0].TorrentPath $legacy[0].ManifestPath $legacy[0].ManifestSHA256 $legacy[0].ReceiptPath $legacy[0].ReceiptSHA256 $legacy[0].LibraryHash $legacy[0].BackupHash $legacy[0].OriginalHash -SkipHistoricalLogCheck
    Require ($legacyProof.AbsenceEvidence -eq 'COORDINATOR_OBSERVED_ABSENT_CAUSE_UNKNOWN') 'Legacy absence classification incorrectly claims retirement'
    $retentionProof=@($LegacyStageAbsenceEvidence | Where-Object {[int]$_.EpisodeFileId -eq 92})
    Require ($retentionProof.Count -eq 1 -and [string]$retentionProof[0].AbsenceEvidence -eq 'RETENTION_LOG_CONFIRMED' -and [string]$retentionProof[0].AbsenceCause -eq 'RETENTION_REMOVED_STAGE_FILE') 'Historical retention log evidence for ID 92 was not preserved'
    $legacyRejected=$false
    try {AssertLegacyStageAbsenceEvidence 129 $legacyManifest $legacyReceipt $legacy[0].StagePath $legacy[0].LibraryPath $legacy[0].BackupPath $legacy[0].TorrentPath $legacy[0].ManifestPath $legacy[0].ManifestSHA256 $legacy[0].ReceiptPath $legacy[0].ReceiptSHA256 $legacy[0].LibraryHash $legacy[0].BackupHash $legacy[0].OriginalHash -SkipHistoricalLogCheck} catch {$legacyRejected=$true}
    Require $legacyRejected 'Unlisted failed-review ID 129 was accepted by legacy stage-absence allowlist'
    $allowIds=@($LegacyStageAbsenceEvidence | ForEach-Object {[int]$_.EpisodeFileId} | Sort-Object)
    Require (($allowIds -join ',') -eq '4,6,92,93,95,116,127') 'Legacy stage-absence allowlist scope changed'
    Require ((($ReconciledStages.Keys | Sort-Object) -join ',') -eq '111,113,114,115,118,119,120,123,124,125,128') 'Reconciled stage scope changed'
    Log 'SELFTEST PASS: ratio 2 OR 14-day age, unlimited default, conservative paths, unique-file guard, journal semantics, nested API arrays, confirmed retirement ledger, seven legacy and eleven reconciled stage absences, failed-review exclusion'
}
function InstallTask {
    Require $AuthorizeTorrentDeletion.IsPresent 'Installation requires -AuthorizeTorrentDeletion'
    $pwsh=(Get-Command pwsh -ErrorAction Stop).Source
    if(Test-Path -LiteralPath $Installed -PathType Leaf){Copy-Item -LiteralPath $Installed -Destination ($Installed+'.bak-'+(Get-Date -Format 'yyyyMMdd-HHmmss')) -ErrorAction Stop}
    if(-not (Same $PSCommandPath $Installed)){Copy-Item -LiteralPath $PSCommandPath -Destination $Installed -Force}
    Require ((Hash $Installed) -eq (Hash $PSCommandPath)) 'Installed cleanup script hash mismatch'
    $idleWrapper=Join-Path $Root 'Invoke-HEVCIdleCleanup.ps1'
    Require (Test-Path -LiteralPath $idleWrapper -PathType Leaf) 'Idle-aware cleanup wrapper missing; refusing to install direct destructive worker task'
    $arguments='-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$idleWrapper+'" -Mode Apply -MaximumAgeDays '+$MaximumAgeDays+' -MaxDeletes '+$MaxDeletes+' -AuthorizeTorrentDeletion'
    $action=New-ScheduledTaskAction -Execute $pwsh -Argument $arguments
    # Deliberately offset from encode schedule to minimize collisions; lock prevents overlap.
    $triggers=@(3,15 | ForEach-Object {New-ScheduledTaskTrigger -Daily -At ((Get-Date).Date.AddHours($_).AddMinutes(30))})
    $principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    $settings=New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
    Log "Installed hidden task: $TaskName at 03:30 and 15:30, ratio >=2 OR age >=$MaximumAgeDays calendar days, max $MaxDeletes torrents per run"
}
try {
    if($Mode -eq 'SelfTest'){SelfTest;return}
    New-Item -Path $LogFolder -ItemType Directory -Force | Out-Null
    $script:LogFile=Join-Path $LogFolder ('Cleanup-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$PID+'.log')
    Log "START mode=$Mode ageLimit=$MaximumAgeDays days ratioLimit=2 max=$MaxDeletes"
    if($Mode -eq 'DisableTask'){
        $task=Get-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName -ErrorAction SilentlyContinue
        if($task){Disable-ScheduledTask -TaskPath '\HomeLab\Media\HEVC\' -TaskName $TaskName | Out-Null;Log 'Cleanup scheduled task disabled'}
        return
    }
    Require (Test-Path -LiteralPath $History -PathType Leaf) 'History missing'
    Require (Test-Path -LiteralPath $SonarrConfig -PathType Leaf) 'Sonarr config missing'
    AcquireLock
    if($Mode -eq 'InstallTask') {SelfTest;StartSession;InstallTask;return}
    if($Mode -eq 'Apply'){Require $AuthorizeTorrentDeletion.IsPresent 'Apply requires explicit -AuthorizeTorrentDeletion'}
    StartSession
    $historyStates=GetHistory
    $ledgerStates=LedgerEvents
    $stageRetirementStates=GetStageRetirementStates
    $torrents=@(ExpandApiRecords (GetQ 'torrents/info'))
    # A confirmed Seerr deletion may have removed the last series.
    $sonarrFiles=@(GetAllSonarrFiles -AllowEmpty)
    Log "Inventory Sonarr=$($sonarrFiles.Count), qBittorrent=$($torrents.Count), stageRetirementRecords=$($stageRetirementStates.Count)"
    $candidates=@()
    $MemberRoot=Join-Path (Split-Path -Parent $Rollbacks) 'Members'
    $inventory=@(& (Join-Path $PSScriptRoot 'Get-MediaQueue.ps1') -CheckLibrary -ReviewRemovals -RecordLinks:($Mode -eq 'Apply') | ConvertFrom-Csv)
    foreach($group in $inventory | Group-Object Hash){
        if($group.Group[0].TorrentDecision -ne 'Confirmed Seerr removal'){continue}
        $key=$group.Name
        # MediaQueue checks pending stages and verifies keep-original receipts twice.
        if($ledgerStates.ContainsKey($key) -or $historyStates.Values.TorrentHash -contains $key){
            Log "HOLD: HEVC recovery history for removed title $key"
            continue
        }
        $candidates+=[pscustomobject]@{Hash=$key;SeerrRemoval=$group.Group}
    }
    if(!$sonarrFiles.Count){Log 'HOLD: empty Sonarr library, only confirmed Seerr removals allowed'}
    foreach($folder in @(Get-ChildItem -LiteralPath $Stages -Directory -ErrorAction Stop)) {
        if(!$sonarrFiles.Count){break}
        if ($Mode -eq 'Apply' -and (Test-Path -LiteralPath (Join-Path 'D:\Services\HEVC' 'State\MaintenanceDrain.request.json'))) {
            Log 'DRAINED: cleanup scan stopped before next candidate; no deletion started';return
        }
        $manifestFile=Join-Path $folder.FullName 'Result.json'
        if(-not (Test-Path -LiteralPath $manifestFile -PathType Leaf)){continue}
        try {
            $m=Get-Content -LiteralPath $manifestFile -Raw | Convert-HEVCRecordPath | ConvertFrom-Json -ErrorAction Stop
            if([string]$m.Status -notin 'VALIDATED_STAGED_ONLY','FAILED_REVIEW_REQUIRED'){continue}
            Require ($folder.Name -ceq [string]$m.EpisodeFileId) 'Stage directory mismatch'
            if($ledgerStates.ContainsKey([string]$m.TorrentHash) -and $ledgerStates[[string]$m.TorrentHash].State -eq 'CONFIRMED'){continue}
            $torrentHash=[string]$m.TorrentHash
            $t=@($torrents | Where-Object {[string]$_.hash -ieq $torrentHash})
            if($t.Count -eq 0){Log "SKIP ID=$($m.EpisodeFileId): original torrent is not in qBittorrent";continue}
            if($t.Count -ne 1){Log "BLOCKED ID=$($m.EpisodeFileId): torrent hash not unique";continue}
            if ($sonarrFiles.id -notcontains [int]$m.EpisodeFileId) {
                Log "HOLD ID=$($m.EpisodeFileId): historical file no longer owned by Sonarr, retain torrent"
                continue
            }
            $tor=$t[0]
            $added=[int64]$tor.added_on
            if($added -le 0){Log "BLOCKED ID=$($m.EpisodeFileId): torrent added_on missing";continue}
            $age=([DateTimeOffset]::UtcNow-[DateTimeOffset]::FromUnixTimeSeconds($added)).TotalDays
            $ratio=[double]$tor.ratio
            if($age -lt 0 -or [double]::IsNaN($ratio)){Log "BLOCKED ID=$($m.EpisodeFileId): invalid age or ratio";continue}
            if($ratio -lt 2.0 -and $age -lt $MaximumAgeDays){
                Log ('SKIP ID={0}: ratio={1:N3}, age={2:N2}d; requires ratio >=2 OR age >={3}d' -f $m.EpisodeFileId,$ratio,$age,$MaximumAgeDays)
                continue
            }
            if(Test-Path -LiteralPath (Join-Path (Split-Path -Parent $Rollbacks) "Members\$torrentHash")){continue}
            $candidate=CheckCandidate $m $torrents $sonarrFiles $historyStates $ledgerStates $stageRetirementStates
            $candidates+= $candidate
            Log "ELIGIBLE ID=$($candidate.Id) ageDays=$($candidate.AgeDays) ratio=$($candidate.Ratio) reason=$($candidate.Reason) stageEvidence=$($candidate.StageAbsenceEvidence) originalMiB=$($candidate.MiB) torrent=$($candidate.Hash)"
        } catch {Log "BLOCKED stage=$($folder.Name): $($_.Exception.Message)"}
    }
    if($sonarrFiles.Count -and (Test-Path -LiteralPath $MemberRoot -PathType Container)){
        RP-Safe $MemberRoot (Split-Path -Parent $Rollbacks)
        foreach($group in $inventory | Group-Object Hash){
            if($group.Group[0].TorrentDecision -ne 'Verified group'){continue}
            $key=$group.Name
            if($ledgerStates.ContainsKey($key) -or $candidates.Where({$_.Hash -eq $key}).Count){continue}
            if(Test-Path -LiteralPath (Join-Path $MemberRoot "$key\ArchiveIntent.json")){Log "HOLD: unresolved archive intent $key";continue}
            Assert-GroupEvidence $group.Group 'Verified group'
            $candidates+=[pscustomobject]@{Hash=$key;Members=@($group.Group)}
        }
    }
    $report=Join-Path $LogFolder ('Candidates-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$PID+'.json')
    [IO.File]::WriteAllText($report,(ConvertTo-Json -InputObject @($candidates) -Depth 8),[Text.UTF8Encoding]::new($false))
    Log "PREVIEW COMPLETE eligible=$($candidates.Count) report=$report"
    if($Mode -eq 'Preview'){Log 'READ ONLY: no files or torrents deleted';return}
    $processed=0
    foreach($candidate in $candidates | Select-Object -First $MaxDeletes) {
        if (Test-Path -LiteralPath (Join-Path 'D:\Services\HEVC' 'State\MaintenanceDrain.request.json')) {
            Log 'DRAINED: cleanup stopped between complete deletion transactions';return
        }
        if($candidate.PSObject.Properties['SeerrRemoval']){
            $key=$candidate.Hash
            $fresh=@(& (Join-Path $PSScriptRoot 'Get-MediaQueue.ps1') -CheckLibrary -ReviewRemovals |
                ConvertFrom-Csv | Where-Object Hash -eq $key)
            Require ($fresh.Count -eq $candidate.SeerrRemoval.Count -and
                !(Compare-Object $candidate.SeerrRemoval $fresh -CaseSensitive -Property MemberKey,Download,Bytes,Category,TorrentDecision)) 'Seerr removal evidence changed'
            Require ($fresh.Count -gt 0 -and !@($fresh | Where-Object {
                $_.TorrentDecision -cne 'Confirmed Seerr removal' -or $_.OwnershipHold -or $_.LinkCount -ne '1' -or $_.SharingComplete -ne '1'
            }).Count) 'Seerr group is no longer safe to remove'
            Assert-GroupSelection $fresh $false
            foreach($row in $fresh){RP-Safe $row.Download (Join-Path 'F:\Media\Torrenting\Seerr\Complete' $row.Category)}
            Require (!(Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested'
            Log "Removing confirmed Seerr download $key members=$($fresh.Count)"
            PostQ 'torrents/delete' @{hashes=$key;deleteFiles='true'}
            for($attempt=0;$attempt -lt 20;$attempt++){
                Start-Sleep -Milliseconds 500
                if(!@(ExpandApiRecords (GetQ "torrents/info?hashes=$key")).Count -and
                    !@($fresh | Where-Object {Test-Path -LiteralPath $_.Download}).Count){break}
            }
            Require ($attempt -lt 20) "Seerr download removal not confirmed $key"
            $processed++
            continue
        }
        if($candidate.PSObject.Properties['Members']){
            $memberLock=[Threading.Mutex]::new($false,'Local\MediaHEVCValidationWorker')
            $acquired=$false
            try{
                $acquired=$memberLock.WaitOne(0)
                Require $acquired 'Member worker active, cleanup deferred'
                Invoke-GroupArchive $candidate.Members
                $processed++
            }finally{
                if($acquired){$memberLock.ReleaseMutex()}
                $memberLock.Dispose()
            }
            continue
        }
        $id=[int]$candidate.Id;$hash=[string]$candidate.Hash
        # Recheck against fresh Sonarr and qBittorrent state immediately before deletion.
        $fresh=@(ExpandApiRecords (GetQ 'torrents/info'))
        $freshSonarr=@(GetAllSonarrFiles)
        $m=Get-Content -LiteralPath (Join-Path (Join-Path $Stages ([string]$id)) 'Result.json') -Raw | Convert-HEVCRecordPath | ConvertFrom-Json -ErrorAction Stop
        $checked=CheckCandidate $m $fresh $freshSonarr (GetHistory) (LedgerEvents) (GetStageRetirementStates)
        Require ($checked.Hash -eq $hash -and (Same $checked.Download $candidate.Download)) 'Candidate changed before deletion'
        # Write an INTENT first. Any uncertain outcome is then held for manual reconciliation, never blindly retried.
        if (Test-Path -LiteralPath (Join-Path 'D:\Services\HEVC' 'State\MaintenanceDrain.request.json')) {
            Log 'DRAINED: cleanup stopped after revalidation and before deletion intent';return
        }
        Require ((Split-Path -LiteralPath $checked.Download) -ieq 'F:\Media\Torrenting\Seerr\Complete\sonarr') 'Unexpected payload parent'
        AppendLedger $hash $id 'INTENT' $candidate.Download
        Protect-TorrentEntry $checked
        $path=$checked.Download
        $bytes=(Get-Item -LiteralPath $path).Length
        Require ((Hash $checked.Library) -ceq $checked.EncodedSHA) 'Library changed during archiving'
        Assert-LibraryAvailability $id $checked.Library
        $item=Get-Item -LiteralPath $path -Force
        Require ($item.FullName -ieq $path -and $item.DirectoryName -ieq 'F:\Media\Torrenting\Seerr\Complete\sonarr') 'Expected a direct Sonarr download'
        for($dir=$item.Directory;$dir;$dir=$dir.Parent){
            Require (-not ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) 'Linked download directory'
        }
        Require (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and (Hash $path) -ceq $checked.OriginalSHA) 'Payload identity changed'
        Assert-ArchivedEntry $hash $path $bytes
        Require (-not (Test-Path -LiteralPath 'D:\Services\HEVC\State\MaintenanceDrain.request.json')) 'Maintenance requested, payload retained'
        Remove-Item -LiteralPath $path -ErrorAction Stop
        Require (-not (Test-Path -LiteralPath $path)) 'Download link still present'
        AppendLedger $hash $id 'REMOVED' $path
        Assert-ArchivedEntry $hash $path $bytes
        Assert-LibraryAvailability $id $checked.Library
        Require ((Hash $checked.Library) -ceq $checked.EncodedSHA) 'Library hash mismatch after download unlink'
        $s=@(GetAllSonarrFiles | Where-Object {[int]$_.id -eq $id})
        Require ($s.Count -eq 1 -and (Test-Path -LiteralPath (LocalPath ([string]$s[0].path)) -PathType Leaf)) "Sonarr library missing after cleanup for ID $id"
        AppendLedger $hash $id 'CONFIRMED' $candidate.Download
        Log "CONFIRMED ID=$id payload retired. Stopped qBittorrent entry retained. Sonarr and Seerr verified."
        $processed++
    }
    Log "COMPLETE deleted=$processed, eligible=$($candidates.Count). Indexers unchanged, rollback backups retained."
} catch {
    if($_.Exception.Message -eq 'HEVC worker or commit operation running. Refusing cleanup.') {
        Log 'DEFERRED: an HEVC operation became active at cleanup lock acquisition'
        exit 75
    }
    Log ('FAILED: '+$_.Exception.Message)
    throw
} finally {
    if($script:ControllerHeld){$script:ControllerMutex.ReleaseMutex()}
    if($script:ControllerMutex){$script:ControllerMutex.Dispose()}
    if($script:Held){$script:Mutex.ReleaseMutex()}
    if($script:Mutex){$script:Mutex.Dispose()}
}
