<#
.SYNOPSIS
Enforce calendar sharing policy on eligible qBittorrent transfers.
.DESCRIPTION
Read the local queue and defer while HEVC operations are busy.
.EXAMPLE
Get-Help .\Set-TorrentCalendarPolicy.ps1 -Full
.NOTES
Name: Set-TorrentCalendarPolicy.ps1
Component: HEVC
Maintainer: HomeLab
Execution: Scheduled
Trigger: \HomeLab\Media\Torrents\EnforceSharingPolicy
Parameters: None
Dependencies: PowerShell 7, qBittorrent
Permissions: HEVC operator with access to the configured media and worker paths
Inputs: Read the local queue and defer while HEVC operations are busy.
Outputs: Enforce calendar sharing policy on eligible qBittorrent transfers.
Logging: D:\Services\HEVC\Logs
ExitCodes: 0 on success, nonzero on failure. A maintenance deferral may return without processing.
SideEffects: Updates sharing limits and stops media downloads that would consume the 10 GiB reserve.
Recovery: Resume held downloads after freeing space.
#>
#requires -Version 7.0
$ErrorActionPreference = 'Stop'

$root = 'D:\Services\HEVC\Workers'
$base = 'http://127.0.0.1:9432'
$log = Join-Path 'D:\Services\HEVC' 'Logs\TorrentCalendarPolicy.log'

function Log($message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$message
    Write-Host $line
    Add-Content -LiteralPath $log -Value $line
}

function Flatten($value) {
    foreach ($item in $value) {
        if ($item -is [array]) {
            Flatten $item
        } elseif ($null -ne $item) {
            $item
        }
    }
}

$mutex = [Threading.Mutex]::new($false,'Local\TorrentCalendarPolicy')
$held = $false
$coordinatorHeld=$false
$coordinatorMutex=$null

try {
    try {
        $held = $mutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        $held = $true
    }

    if (-not $held) { return }

    # HEVC_ACTIVE_POLICY_V1
    $coordinatorMutex=[Threading.Mutex]::new($false,'Local\MediaHEVCUnattendedController')
    try {$coordinatorHeld=$coordinatorMutex.WaitOne(0)}
    catch [Threading.AbandonedMutexException] {$coordinatorHeld=$true}
    $active=@(Get-CimInstance Win32_Process | Where-Object {
        $_.ProcessId -ne $PID -and $_.Name -eq 'pwsh.exe' -and
        $_.CommandLine -match 'Invoke-HEVC|Test-HEVCEncoding|Invoke-HEVCStagingRetention'
    })
    $busy=(-not $coordinatorHeld -or $active.Count -gt 0)
    if ($busy) {Log 'ACTIVE HEVC: stop-only calendar enforcement; share-limit edits deferred'}

    $credential = Import-Clixml "D:\Services\HEVC\Configuration\QBittorrentCredential.xml"
    $session = [Microsoft.PowerShell.Commands.WebRequestSession]::new()

    $headers = @{
        Referer = "$base/"
        Origin = $base
    }

    $login = Invoke-WebRequest `
        -Method Post `
        -Uri "$base/api/v2/auth/login" `
        -WebSession $session `
        -Headers $headers `
        -Body @{
            username = $credential.UserName
            password = $credential.GetNetworkCredential().Password
        }

    if ($login.StatusCode -ne 204 -and
        $login.Content -notmatch '^Ok\.$') {
        throw 'Authentication failed'
    }

    function Get-Qbit($endpoint) {
        $r = Invoke-WebRequest `
            -Uri "$base/api/v2/$endpoint" `
            -WebSession $session `
            -Headers $headers `
            -TimeoutSec 30

        ConvertFrom-Json -InputObject $r.Content
    }

    function Post-Qbit($endpoint,$body) {

        $pairs = foreach ($entry in $body.GetEnumerator()) {
            $key = [uri]::EscapeDataString([string]$entry.Key)
            $value = [uri]::EscapeDataString([string]$entry.Value)
            "$key=$value"
        }

        $encoded = $pairs -join '&'

        $response = Invoke-WebRequest `
            -Uri "$base/api/v2/$endpoint" `
            -Method Post `
            -WebSession $session `
            -Headers $headers `
            -ContentType 'application/x-www-form-urlencoded' `
            -Body $encoded `
            -TimeoutSec 30 `
            -SkipHttpErrorCheck

        if ([int]$response.StatusCode -notin @(200,204)) {
            Log "API FAILED: endpoint=$endpoint HTTP=$($response.StatusCode)"
            Log "API REQUEST: $encoded"
            Log "API RESPONSE: $($response.Content)"

            throw "qBittorrent rejected $endpoint with HTTP $($response.StatusCode)"
        }
    }

    if (-not $busy) {
    $preferences = Get-Qbit 'app/preferences'

    if ($preferences.max_ratio -ne 2 -or
        -not $preferences.max_ratio_enabled -or
        $preferences.max_seeding_time_enabled -or
        $preferences.max_inactive_seeding_time_enabled -or
        $preferences.max_ratio_act -ne 0) {

        Post-Qbit 'app/setPreferences' @{
            json = (@{
                max_ratio_enabled = $true
                max_ratio = 2.0
                max_ratio_act = 0
                max_seeding_time_enabled = $false
                max_inactive_seeding_time_enabled = $false
            } | ConvertTo-Json -Compress)
        }

        Log 'UPDATED: Global share-limit policy'
    }

    $p = Get-Qbit 'app/preferences'

    if ($p.max_ratio -ne 2 -or
        -not $p.max_ratio_enabled -or
        $p.max_seeding_time_enabled -or
        $p.max_inactive_seeding_time_enabled -or
        $p.max_ratio_act -ne 0) {
        throw 'Global policy verification failed'
    }

    }
    $torrents = @(Flatten (Get-Qbit 'torrents/info?filter=all'))

    $managed = @(
        $torrents | Where-Object {
            $_.hash -match '^[a-fA-F0-9]{40,64}$'
        }
    )

    if ($managed.Count -eq 0) {
        throw 'No managed torrents returned'
    }

    # Reserve room for backup verification and staging across concurrent downloads.
    $budget = (Get-PSDrive F).Free - 10GB
    foreach ($item in $managed | Sort-Object amount_left) {
        if ($item.save_path -notlike '/data/Torrenting/Seerr/*' -or $item.amount_left -le 0 -or
            $item.state -notin 'downloading','stalledDL','queuedDL','forcedDL','metaDL','forcedMetaDL') {continue}
        if ($item.amount_left -gt $budget) {
            Post-Qbit 'torrents/stop' @{hashes=$item.hash}
            Log "SPACE HOLD: $($item.hash) remaining=$($item.amount_left) budget=$budget"
        } else {
            $budget -= $item.amount_left
        }
    }

    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $updated = 0
    $stopped = 0

    foreach ($torrent in $managed) {
        if (-not $busy -and ($torrent.max_ratio -ne 2 -or
            $torrent.max_seeding_time -ne -1 -or
            $torrent.max_inactive_seeding_time -ne -1)) {

            Post-Qbit 'torrents/setShareLimits' @{
                hashes = $torrent.hash
                ratioLimit = '2.0'
                seedingTimeLimit = '-1'
                inactiveSeedingTimeLimit = '-1'
                shareLimitAction = 'Stop'
                shareLimitsMode = 'MatchAny'
            }

            $updated++
        }

        if ($torrent.progress -lt 0.999999) {
            continue
        }

        $added = [int64]$torrent.added_on
        $ratio = [double]$torrent.ratio

        if ($added -le 0 -or
            $added -gt $now -or
            -not [double]::IsFinite($ratio) -or
            $ratio -lt 0) {
            Log "SKIP: Invalid eligibility data $($torrent.hash)"
            continue
        }

        $eligible = (
            $ratio -ge 2 -or
            ($now - $added) -ge 1209600
        )

        if ($eligible -and
            $torrent.state -in @(
                'uploading','stalledUP','queuedUP','forcedUP'
            )) {

            Post-Qbit 'torrents/stop' @{
                hashes = $torrent.hash
            }

            $stopped++
            Log "STOPPED: Ratio-or-age threshold met: $($torrent.hash)"
        }
    }

    $after = @(Flatten (Get-Qbit 'torrents/info?filter=all'))

    if ($busy) {
        Log "PASS: stop-only calendar enforcement managed=$($managed.Count) stopped=$stopped; limit verification deferred"
        return
    }
    $incorrect = @(
        $after | Where-Object {
            $_.hash -match '^[a-fA-F0-9]{40,64}$' -and
            (
                $_.max_ratio -ne 2 -or
                $_.max_seeding_time -ne -1 -or
                $_.max_inactive_seeding_time -ne -1
            )
        }
    )

    if ($incorrect.Count -gt 0) {
        throw "Effective share-limit mismatch: $($incorrect.Count)"
    }

    Log "PASS: managed=$($managed.Count) corrected=$updated stopped=$stopped"
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    exit 1
}
finally {
    if ($coordinatorHeld) { $coordinatorMutex.ReleaseMutex() }
    if ($null -ne $coordinatorMutex) { $coordinatorMutex.Dispose() }
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}