param(
    [Parameter(Mandatory=$true)]
    [string]$JobPath
)

$ErrorActionPreference = "Stop"

$script:Job = $null
$script:CopyWorkerVersion = "2.2.0"

function NowStamp {
    return (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff")
}

function Write-Status {
    param(
        [string]$Status,
        [string]$Message,
        [object[]]$Items = @()
    )

    $ok   = @($Items | Where-Object status -eq "OK").Count
    $warn = @($Items | Where-Object status -eq "WARN").Count
    $skip = @($Items | Where-Object status -eq "SKIP").Count
    $fail = @($Items | Where-Object status -eq "FAIL").Count

    $j = $script:Job
    $obj = [ordered]@{
        status            = $Status
        worker_version    = $script:CopyWorkerVersion
        message           = $Message
        session_timestamp = if ($j) { [string]$j.session_timestamp } else { "" }
        animal_label      = if ($j) { [string]$j.animalID } else { "" }
        animal_code       = if ($j) { [string]$j.animalCode } else { "" }
        scan_id           = if ($j) { [string]$j.experimentID } else { "" }
        destination       = if ($j) { [string]$j.data_path } else { "" }
        ok_count          = $ok
        warn_count        = $warn
        skip_count        = $skip
        fail_count        = $fail
        items             = $Items
        updated_at        = NowStamp
    }
    $obj | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:StatusPath -Encoding UTF8
}

# collection_manifest.json is read by the server, so it is written as UTF-8
# without a BOM (Set-Content -Encoding UTF8 adds one in PowerShell 5.1).
function Write-ManifestJson {
    param([Parameter(Mandatory = $true)] $Manifest, [Parameter(Mandatory = $true)] [string]$Path)
    $json = ($Manifest | ConvertTo-Json -Depth 12) + [Environment]::NewLine
    [IO.File]::WriteAllText($Path, $json, (New-Object Text.UTF8Encoding($false)))
}

function Add-Item {
    param(
        [string]$Label,
        [string]$Pattern,
        [string]$Status,
        [string]$Note,
        [string]$Src = "",
        [string]$Dst = "",
        [double]$TimeDiffMin = -1
    )

    $item = [pscustomobject]@{
        label   = $Label
        pattern = $Pattern
        status  = $Status
        note    = $Note
        src     = $Src
        dst     = $Dst
    }
    if ($TimeDiffMin -ge 0) {
        $item | Add-Member -NotePropertyName time_diff_min -NotePropertyValue ([math]::Round($TimeDiffMin, 1))
    }
    $script:Items += $item
    Write-Host "[$Status] $Label - $Note"
}

function Parse-Date {
    param([string]$Text)
    try {
        return [datetime]::ParseExact($Text, "yyyy-MM-dd HH:mm:ss.fff", [Globalization.CultureInfo]::InvariantCulture)
    } catch {
        return Get-Date
    }
}

function Wait-Stable {
    param(
        [string]$Path,
        [double]$StableSec,
        [double]$TimeoutSec
    )

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }

    $last = -1L
    $stableStart = Get-Date
    $overallStart = Get-Date

    while (((Get-Date) - $overallStart).TotalSeconds -le $TimeoutSec) {
        if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
            Start-Sleep -Milliseconds 250
            continue
        }

        $len = (Get-Item -LiteralPath $Path).Length
        if ($len -eq $last) {
            if (((Get-Date) - $stableStart).TotalSeconds -ge $StableSec) {
                return $true
            }
        } else {
            $last = $len
            $stableStart = Get-Date
        }

        Start-Sleep -Milliseconds 500
    }

    return $false
}

function Select-SameDayClosest {
    param(
        [string]$Root,
        [string]$Pattern,
        [datetime]$SessionTime
    )

    if (!(Test-Path -LiteralPath $Root -PathType Container)) {
        return [pscustomobject]@{ File = $null; Detail = "folder not accessible: $Root" }
    }

    $files = @(Get-ChildItem -LiteralPath $Root -Filter $Pattern -File -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) {
        return [pscustomobject]@{ File = $null; Detail = "no files match pattern $Pattern in $Root" }
    }

    $sameDay = @($files | Where-Object { $_.LastWriteTime.Date -eq $SessionTime.Date })
    if ($sameDay.Count -eq 0) {
        $latest = $files | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        return [pscustomobject]@{
            File = $null
            Detail = "files exist but none on session date; latest is $($latest.Name) at $($latest.LastWriteTime)"
        }
    }

    $best = $sameDay | Sort-Object @{ Expression = { [math]::Abs(($_.LastWriteTime - $SessionTime).TotalMinutes) } } | Select-Object -First 1
    return [pscustomobject]@{ File = $best; Detail = "selected closest same-day file by LastWriteTime" }
}

function Copy-WithPrefix {
    param(
        [System.IO.FileInfo]$File,
        [string]$ExperimentID,
        [string]$Dest
    )

    $dst = Join-Path $Dest ("scan{0}_{1}" -f $ExperimentID, $File.Name)
    Copy-Item -LiteralPath $File.FullName -Destination $dst -Force
    return $dst
}

function Get-AnimalCode {
    param([string]$AnimalID)
    $m = [regex]::Match($AnimalID, "ROS-\d{4}")
    if ($m.Success) { return $m.Value }
    return ""
}

function Get-AnimalLabel {
    param([string]$Text)
    $m = [regex]::Match($Text, '([A-Za-z]+_)?ROS-\d{4}')
    if ($m.Success) { return $m.Value }
    return ""
}

function Get-ReferenceImagingFile {
    param([string]$Dest)

    if (!(Test-Path -LiteralPath $Dest -PathType Container)) {
        return $null
    }

    $imagingFiles = @(Get-ChildItem -LiteralPath $Dest -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like "*.tif" -or $_.Name -like "*.h5"
    })

    if ($imagingFiles.Count -eq 0) {
        return $null
    }

    return ($imagingFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
}

function Get-ImagingTimeWindow {
    param([string]$Dest, [datetime]$FallbackTime)

    $files = @(Get-ChildItem -LiteralPath $Dest -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Extension -in @(".tif", ".h5")
    })
    if ($files.Count -eq 0) {
        return [pscustomobject]@{
            Files = @()
            Start = $FallbackTime
            End = $FallbackTime
            Reference = $null
            UsedFallback = $true
        }
    }

    $newestTiff = @($files | Where-Object Extension -eq ".tif" | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
    $startFile = if ($newestTiff.Count -gt 0) { $newestTiff[0] } else { $files | Sort-Object CreationTime -Descending | Select-Object -First 1 }
    return [pscustomobject]@{
        Files = $files
        Start = $startFile.CreationTime
        End = ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
        Reference = ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
        UsedFallback = $false
    }
}

function Test-BpodMatAgainstImagingTime {
    param(
        [System.IO.FileInfo]$BpodMat,
        [string]$Dest,
        [double]$MaxDiffMin
    )

    $ref = Get-ReferenceImagingFile -Dest $Dest
    if ($null -eq $ref) {
        return [pscustomobject]@{
            Ok = $false
            DiffMin = [double]::PositiveInfinity
            ImagingFile = $null
            Note = "No ScanImage imaging reference file (*.tif or *.h5) found in destination; BPod copy blocked."
        }
    }

    $diff = [math]::Abs(($BpodMat.LastWriteTime - $ref.LastWriteTime).TotalMinutes)
    if ($diff -gt $MaxDiffMin) {
        return [pscustomobject]@{
            Ok = $false
            DiffMin = $diff
            ImagingFile = $ref
            Note = ("BPod .mat LastWriteTime differs from ScanImage imaging file by {0:n1} min, limit {1:n1} min. Check ScanImage basename/animal label." -f $diff, $MaxDiffMin)
        }
    }

    return [pscustomobject]@{
        Ok = $true
        DiffMin = $diff
        ImagingFile = $ref
        Note = ("BPod .mat and ScanImage imaging write times agree within {0:n1} min; |dt|={1:n1} min." -f $MaxDiffMin, $diff)
    }
}

function Send-CopyDiscordAlert {
    param(
        [string]$Title,
        [string]$Message
    )

    if ([string]::IsNullOrWhiteSpace($script:DiscordWebhookUrl)) { return }

    try {
        Invoke-DiscordWebhook -WebhookUrl $script:DiscordWebhookUrl `
            -Title $Title `
            -Message $Message `
            -Username $script:DiscordUsername
    } catch {
        Write-Host "WARNING: Discord alert failed: $_"
    }
}

function Write-TrackingRepairJob {
    param(
        [string]$Kind,
        [string]$SourcePath,
        [string]$DestinationPath,
        [string]$CsvSourcePath = "",
        [string]$CsvDestinationPath = "",
        [string]$Reason,
        [string]$Token,
        [object]$Job
    )

    $jobRoot = Join-Path $PSScriptRoot "..\..\state\tracking_repair_jobs"
    New-Item -ItemType Directory -Path $jobRoot -Force | Out-Null

    $scanID = if ($Job) { [string]$Job.experimentID } else { "unknownscan" }
    $safeToken = if ([string]::IsNullOrWhiteSpace($Token)) { "notoken" } else { $Token -replace '[^\w.-]', '_' }
    $safeKind = $Kind -replace '[^\w.-]', '_'
    $jobPath = Join-Path $jobRoot ("tracking_repair_{0}_{1}_{2}.json" -f $scanID, $safeToken, $safeKind)

    $existingAttempts = 0
    if (Test-Path -LiteralPath $jobPath -PathType Leaf) {
        try {
            $existing = Get-Content -LiteralPath $jobPath -Raw | ConvertFrom-Json
            if ($null -ne $existing.attempt_count) { $existingAttempts = [int]$existing.attempt_count }
        } catch { }
    }

    $repairJob = [ordered]@{
        status = "PENDING"
        kind = $Kind
        reason = $Reason
        source_path = $SourcePath
        destination_path = $DestinationPath
        csv_source_path = $CsvSourcePath
        csv_destination_path = $CsvDestinationPath
        token = $Token
        scan_id = $scanID
        session_timestamp = if ($Job) { [string]$Job.session_timestamp } else { "" }
        session_path = if ($Job) { [string]$Job.data_path } else { "" }
        status_path = if ($Job) { [string]$Job.status_path } else { "" }
        tracking_root = if ($Job) { [string]$Job.tracking_root } else { "" }
        attempt_count = $existingAttempts
        created_or_updated_at = NowStamp
        last_result = ""
    }

    $repairJob | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jobPath -Encoding UTF8
    Write-Host "[REPAIR_JOB] $jobPath"
    return $jobPath
}

function Select-BpodCompanion {
    param(
        [string]$Root,
        [System.IO.FileInfo]$MatFile,
        [string]$Suffix,
        [string]$FallbackPattern,
        [datetime]$SessionTime
    )

    if ($null -ne $MatFile) {
        $base = [System.IO.Path]::GetFileNameWithoutExtension($MatFile.Name)
        $exact = Join-Path $Root ($base + $Suffix)
        if (Test-Path -LiteralPath $exact -PathType Leaf) {
            return [pscustomobject]@{
                File = Get-Item -LiteralPath $exact
                Detail = "selected companion file matching BPod .mat stem"
            }
        }
    }

    return Select-SameDayClosest -Root $Root -Pattern $FallbackPattern -SessionTime $SessionTime
}

function Get-BonsaiToken {
    param([string]$Name)
    $m = [regex]::Match($Name, "\d{4}-\d{2}-\d{2}T\d{2}_\d{2}_\d{2}")
    if ($m.Success) { return $m.Value }
    return ""
}

function Test-Mp4ContainerClosed {
    param([string]$Path)

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Note = "mp4 file not found." }
    }

    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $hasMoov = $false
        $hasMdat = $false
        while ($fs.Position -lt $fs.Length) {
            $offset = $fs.Position
            $header = New-Object byte[] 8
            $read = $fs.Read($header, 0, 8)
            if ($read -lt 8) {
                return [pscustomobject]@{ Ok = $false; Note = "mp4 has trailing bytes too short for an atom header at offset $offset." }
            }

            [array]::Reverse($header, 0, 4)
            $size = [int64][BitConverter]::ToUInt32($header, 0)
            $type = [System.Text.Encoding]::ASCII.GetString($header, 4, 4)
            $headerSize = 8L

            if ($size -eq 1) {
                $wide = New-Object byte[] 8
                $readWide = $fs.Read($wide, 0, 8)
                if ($readWide -lt 8) {
                    return [pscustomobject]@{ Ok = $false; Note = "mp4 extended atom size is truncated at offset $offset." }
                }
                [array]::Reverse($wide)
                $size = [int64][BitConverter]::ToUInt64($wide, 0)
                $headerSize = 16L
            } elseif ($size -eq 0) {
                $size = $fs.Length - $offset
            }

            if ($size -lt $headerSize) {
                return [pscustomobject]@{ Ok = $false; Note = "mp4 atom $type has invalid size $size at offset $offset." }
            }
            $end = $offset + $size
            if ($end -gt $fs.Length) {
                return [pscustomobject]@{ Ok = $false; Note = "mp4 atom $type extends past EOF at offset $offset." }
            }

            if ($type -eq "moov") { $hasMoov = $true }
            if ($type -eq "mdat") { $hasMdat = $true }
            $fs.Seek($end, [System.IO.SeekOrigin]::Begin) | Out-Null
        }

        if (-not $hasMdat) {
            return [pscustomobject]@{ Ok = $false; Note = "mp4 has no mdat media atom." }
        }
        if (-not $hasMoov) {
            return [pscustomobject]@{ Ok = $false; Note = "mp4 has no moov atom; Bonsai/encoder likely had not finalized the file when it was copied." }
        }
        return [pscustomobject]@{ Ok = $true; Note = "mp4 container has mdat and moov atoms." }
    }
    finally {
        $fs.Close()
    }
}

function Test-TrackingCsvComplete {
    param([string]$Path)

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Note = "tracking CSV file not found." }
    }

    $first = @(Get-Content -LiteralPath $Path -TotalCount 1 -ErrorAction Stop)
    $last = @(Get-Content -LiteralPath $Path -Tail 1 -ErrorAction Stop)
    if ($first.Count -eq 0 -or [string]::IsNullOrWhiteSpace($first[0])) {
        return [pscustomobject]@{ Ok = $false; Note = "tracking CSV is empty." }
    }
    if ($last.Count -eq 0 -or [string]::IsNullOrWhiteSpace($last[0])) {
        return [pscustomobject]@{ Ok = $false; Note = "tracking CSV has no final row." }
    }

    $firstCols = ([string]$first[0]).Split(",").Count
    $lastCols = ([string]$last[0]).Split(",").Count
    if ($firstCols -lt 5) {
        return [pscustomobject]@{ Ok = $false; Note = "tracking CSV first row has too few columns ($firstCols)." }
    }
    if ($lastCols -ne $firstCols) {
        return [pscustomobject]@{ Ok = $false; Note = "tracking CSV final row appears truncated: first row has $firstCols columns, final row has $lastCols columns." }
    }

    $ts = ([string]$last[0]).Split(",")[0]
    try {
        [datetimeoffset]::Parse($ts, [Globalization.CultureInfo]::InvariantCulture) | Out-Null
    } catch {
        return [pscustomobject]@{ Ok = $false; Note = "tracking CSV final row timestamp is not parseable: $ts" }
    }

    return [pscustomobject]@{ Ok = $true; Note = "tracking CSV first/final row column counts match ($firstCols), and final timestamp parses." }
}

function Select-TrackingPair {
    param(
        [string]$Root,
        [datetime]$SessionTime,
        [double]$MaxDiffMin = 30.0
    )

    if (!(Test-Path -LiteralPath $Root -PathType Container)) {
        return [pscustomobject]@{
            Video = $null
            Csv = $null
            Token = ""
            DiffMin = [double]::PositiveInfinity
            Detail = "folder not accessible: $Root"
        }
    }

    $candidates = @()
    $csvFiles = @(Get-ChildItem -LiteralPath $Root -Filter "mini2p2_top_video_timestamps*.csv" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 0 -and $_.LastWriteTime.Date -eq $SessionTime.Date })
    foreach ($csv in $csvFiles) {
        $token = Get-BonsaiToken $csv.Name
        if ([string]::IsNullOrWhiteSpace($token)) { continue }
        try {
            $startTime = [datetime]::ParseExact($token, "yyyy-MM-ddTHH_mm_ss", [Globalization.CultureInfo]::InvariantCulture)
        } catch { continue }
        if ($startTime -gt $SessionTime.AddMinutes(2)) { continue }

        $videos = @(Get-ChildItem -LiteralPath $Root -Filter "mini2p2_top_video*.mp4" -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Length -gt 0 -and $_.Name -like "*$token*" })
        if ($videos.Count -eq 0) { continue }

        $video = $videos | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $diff = [math]::Abs(($csv.LastWriteTime - $SessionTime).TotalMinutes)
        $candidates += [pscustomobject]@{ Csv = $csv; Video = $video; Token = $token; DiffMin = $diff; Start = $startTime }
    }

    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{
            Video = $null
            Csv = $null
            Token = ""
            DiffMin = [double]::PositiveInfinity
            Detail = "no non-empty, paired Bonsai mp4/CSV candidate started before the imaging end time"
        }
    }

    $best = $candidates | Sort-Object @{ Expression = { $_.DiffMin }; Ascending = $true }, @{ Expression = { $_.Start }; Descending = $true } | Select-Object -First 1
    $csvDiffMin = $best.DiffMin
    if ($csvDiffMin -gt $MaxDiffMin) {
        return [pscustomobject]@{
            Video = $null
            Csv = $null
            Token = ""
            DiffMin = $csvDiffMin
            Detail = ("closest tracking timestamp file is {0:n1} min from session time; limit is {1:n1} min" -f $csvDiffMin, $MaxDiffMin)
        }
    }

    return [pscustomobject]@{
        Video = $best.Video
        Csv = $best.Csv
        Token = $best.Token
        DiffMin = $best.DiffMin
        Detail = ("selected non-empty paired Bonsai files by imaging-end time; token {0}, |dt|={1:n1} min" -f $best.Token, $best.DiffMin)
    }
}

function Invoke-PostCopyVerifier {
    param(
        [string]$SessionPath,
        [double]$TrackingWarnMin,
        [double]$TrackingMaxMin,
        [double]$BpodMaxMin
    )

    $verifyScript = Join-Path $PSScriptRoot "..\..\scripts\upload\verify_session_folder_for_upload.ps1"
    if (!(Test-Path -LiteralPath $verifyScript -PathType Leaf)) {
        return [pscustomobject]@{ Status = "FAIL"; Note = "post-copy verifier script not found: $verifyScript" }
    }

    # Send verifier output to a log file, never to this worker's stdout. The worker is
    # launched from MATLAB with an inherited stdout pipe that nobody drains; writing the
    # verifier's JSON there filled the pipe buffer and blocked the worker forever.
    $logDir = Join-Path $PSScriptRoot "..\..\logs\copy_worker"
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    $logBase = Join-Path $logDir ("verify_{0}_{1}" -f (Split-Path -Leaf $SessionPath), (Get-Date -Format "yyyyMMdd_HHmmss"))
    $argLine = ('-NoProfile -ExecutionPolicy Bypass -NonInteractive -File "{0}" -SessionPath "{1}" -MaxBpodImagingDiffMin {2} -TrackingWarnDiffMin {3} -MaxTrackingImagingDiffMin {4} -ExitWithStatus' -f `
        $verifyScript, $SessionPath,
        $BpodMaxMin.ToString([Globalization.CultureInfo]::InvariantCulture),
        $TrackingWarnMin.ToString([Globalization.CultureInfo]::InvariantCulture),
        $TrackingMaxMin.ToString([Globalization.CultureInfo]::InvariantCulture))
    $proc = Start-Process -FilePath "powershell.exe" -ArgumentList $argLine -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput ($logBase + ".out.log") -RedirectStandardError ($logBase + ".err.log")
    $exitCode = $proc.ExitCode

    switch ($exitCode) {
        0 { return [pscustomobject]@{ Status = "OK"; Note = "independent post-copy verification passed" } }
        2 { return [pscustomobject]@{ Status = "WARN"; Note = "independent post-copy verification completed with warnings (log: $logBase.out.log)" } }
        default { return [pscustomobject]@{ Status = "FAIL"; Note = "independent post-copy verification failed (exit code $exitCode; log: $logBase.out.log)" } }
    }
}

. (Join-Path $PSScriptRoot "..\..\scripts\discord\Send-DiscordAlert.ps1")

$script:DiscordWebhookUrl = ""
$script:DiscordUsername = "ScanImage Copy Bot"
$_uploadCfgPath = Join-Path $PSScriptRoot "..\..\config\upload_sessions_config.json"
if (Test-Path -LiteralPath $_uploadCfgPath) {
    try {
        $_uploadCfg = Get-Content -LiteralPath $_uploadCfgPath -Raw | ConvertFrom-Json
        if ($_uploadCfg.discord -and $_uploadCfg.discord.enabled -and
            -not [string]::IsNullOrWhiteSpace($_uploadCfg.discord.webhookUrl)) {
            $script:DiscordWebhookUrl = [string]$_uploadCfg.discord.webhookUrl
            if ($_uploadCfg.discord.copyUsername) { $script:DiscordUsername = [string]$_uploadCfg.discord.copyUsername }
        }
    } catch { }
}

function Find-BpodAnimalFolder {
    param(
        [string]$BpodRoot,
        [string]$AnimalCode
    )

    if ($AnimalCode -eq "" -or !(Test-Path -LiteralPath $BpodRoot -PathType Container)) {
        return $null
    }

    $dirs = @(Get-ChildItem -LiteralPath $BpodRoot -Directory -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match "ROS-\d{4}" -and $Matches[0] -eq $AnimalCode
    })
    if ($dirs.Count -eq 0) { return $null }

    $ranked = $dirs | Sort-Object @{ Expression = {
        if ($_.Name -eq $AnimalCode) { 0 }
        elseif ($_.Name -like "*_$AnimalCode") { 1 }
        else { 2 }
    }}, Name
    return ($ranked | Select-Object -First 1)
}

function Select-BpodSessionFolder {
    param(
        [string]$AnimalFolder,
        [datetime]$SessionTime
    )

    $sessionDirs = @(Get-ChildItem -LiteralPath $AnimalFolder -Recurse -Directory -Filter "Session Data" -ErrorAction SilentlyContinue)
    if ($sessionDirs.Count -eq 0) {
        return [pscustomobject]@{ Folder = $null; Detail = "no Session Data folder under $AnimalFolder"; DiffMin = [double]::PositiveInfinity }
    }

    $candidates = @()
    foreach ($dir in $sessionDirs) {
        $files = @(Get-ChildItem -LiteralPath $dir.FullName -File -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -like "*.mat" -or
            $_.Name -like "*SessionSummary.txt" -or
            $_.Name -like "*SessionSummary.csv" -or
            $_.Name -like "*.m"
        })
        if ($files.Count -eq 0) {
            $latestTime = $dir.LastWriteTime
        } else {
            $latestTime = ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
        }

        $diff = [math]::Abs(($latestTime - $SessionTime).TotalMinutes)
        $sameDayBoost = if ($latestTime.Date -eq $SessionTime.Date) { 0 } else { 1000000 }
        $testPenalty = if ($dir.FullName -match "\\(DEBUG|TEST|TESTING)\\") { 30 } else { 0 }
        $score = $sameDayBoost + $diff + $testPenalty
        $candidates += [pscustomobject]@{ Folder = $dir; LatestTime = $latestTime; DiffMin = $diff; Score = $score }
    }

    $best = $candidates | Sort-Object Score | Select-Object -First 1
    return [pscustomobject]@{
        Folder = $best.Folder
        Detail = ("latest file time {0}, |dt|={1:n1} min" -f $best.LatestTime, $best.DiffMin)
        DiffMin = $best.DiffMin
    }
}

function Select-BpodMatCandidate {
    param(
        [string]$AnimalFolder,
        [datetime]$ImagingStart,
        [datetime]$ImagingEnd,
        [double]$MaxDiffMin,
        [double]$FutureStartToleranceMin = 2.0
    )

    $sessionDirs = @(Get-ChildItem -LiteralPath $AnimalFolder -Recurse -Directory -Filter "Session Data" -ErrorAction SilentlyContinue)
    $candidates = @()
    foreach ($dir in $sessionDirs) {
        $mats = @(Get-ChildItem -LiteralPath $dir.FullName -Filter "*.mat" -File -ErrorAction SilentlyContinue)
        foreach ($mat in $mats) {
            $match = [regex]::Match($mat.BaseName, '_(\d{8}_\d{6})$')
            if (-not $match.Success) { continue }
            try {
                $start = [datetime]::ParseExact($match.Groups[1].Value, "yyyyMMdd_HHmmss", [Globalization.CultureInfo]::InvariantCulture)
            } catch { continue }
            if ($start.Date -ne $ImagingEnd.Date) { continue }
            if ($start -gt $ImagingStart.AddMinutes($FutureStartToleranceMin)) { continue }
            if ($mat.LastWriteTime -lt $ImagingStart.AddMinutes(-2)) { continue }

            $diff = [math]::Abs(($mat.LastWriteTime - $ImagingEnd).TotalMinutes)
            $candidates += [pscustomobject]@{
                Folder = $dir
                Mat = $mat
                Start = $start
                DiffMin = $diff
            }
        }
    }

    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{
            Folder = $null
            Mat = $null
            DiffMin = [double]::PositiveInfinity
            Detail = "no same-day BPod .mat candidate overlaps the imaging interval and starts no later than 2 min after imaging start"
        }
    }

    $best = $candidates | Sort-Object @{ Expression = { $_.DiffMin }; Ascending = $true }, @{ Expression = { $_.Start }; Descending = $true } | Select-Object -First 1
    if ($best.DiffMin -gt $MaxDiffMin) {
        return [pscustomobject]@{
            Folder = $null
            Mat = $best.Mat
            DiffMin = $best.DiffMin
            Detail = ("closest eligible BPod .mat is {0:n1} min from imaging end; limit is {1:n1} min" -f $best.DiffMin, $MaxDiffMin)
        }
    }

    return [pscustomobject]@{
        Folder = $best.Folder
        Mat = $best.Mat
        DiffMin = $best.DiffMin
        Detail = ("selected individual BPod .mat by imaging-end time; |dt|={0:n1} min" -f $best.DiffMin)
    }
}

function Update-CollectionManifestBehavior {
    param(
        [string]$Dest,
        [string]$BehaviorType
    )

    $manifestPath = Join-Path $Dest "collection_manifest.json"
    if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        Write-Host "[WARN] Collection manifest not found; behavior type was not recorded: $manifestPath"
        return
    }

    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $manifest.PSObject.Properties["behavior_protocol"]) {
            $manifest | Add-Member -NotePropertyName behavior_protocol -NotePropertyValue $BehaviorType
        } else {
            $manifest.behavior_protocol = $BehaviorType
        }
        $tmpPath = "$manifestPath.tmp"
        Write-ManifestJson -Manifest $manifest -Path $tmpPath
        Move-Item -LiteralPath $tmpPath -Destination $manifestPath -Force
        Write-Host "[OK] Collection manifest behavior type: $BehaviorType"
    } catch {
        Write-Host "[WARN] Could not update collection manifest behavior metadata: $_"
    }
}

function Read-BpodBehaviorSessions {
    param([string]$Path)
    $rows = @(Import-Csv -LiteralPath $Path)
    foreach ($group in ($rows | Where-Object { $_.Session -match '^\d+$' } | Group-Object Session)) {
        $summary = $group.Group | Where-Object RowType -eq 'SESSION' | Select-Object -Last 1
        $labels = @($group.Group | Where-Object { $_.GoalLabel } | Select-Object -ExpandProperty GoalLabel -Unique)
        $label = if ($labels.Count -eq 1) { $labels[0] } else { $null }
        $day = $null
        if ($label -match '^(SameDay|ChangeDay)_S(\d+)$') {
            if ([int]$Matches[2] -eq [int]$group.Name) { $day = $Matches[1] } else { $label = $null }
        }
        $elapsed = 0.0
        $trials = 0
        $protocol = $group.Group | Where-Object { $_.Protocol } | Select-Object -First 1 -ExpandProperty Protocol
        [ordered]@{
            session_number = [int]$group.Name
            session_type = $label
            day_type = $day
            protocol = $protocol
            elapsed_sec = if ([double]::TryParse($summary.ElapsedSec, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$elapsed) -and $elapsed -ge 0 -and -not [double]::IsInfinity($elapsed)) { $elapsed } else { $null }
            completed_trials = if ([int]::TryParse($summary.CompletedTrials, [ref]$trials)) { $trials } else { $null }
        }
    }
}

function Finalize-CollectionManifest {
    param([string]$Dest)

    $manifestPath = Join-Path $Dest "collection_manifest.json"
    if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $files = @(Get-ChildItem -LiteralPath $Dest -File | Where-Object {
            $_.Name -notin @("collection_manifest.json", "external_copy_status.json")
        } | Sort-Object Name | ForEach-Object {
            [ordered]@{
                name = $_.Name
                bytes = $_.Length
            }
        })
        if ($manifest.schema_version -eq '3.0') {
            $summaries = @(Get-ChildItem -LiteralPath $Dest -File -Filter '*SessionSummary.csv')
            if ($summaries.Count -eq 1) {
                try {
                    $sessions = @(Read-BpodBehaviorSessions -Path $summaries[0].FullName)
                    # Training sessions are recorded as "training", never null, so a
                    # missing label cannot be mistaken for a training session.
                    if ([string]$manifest.collection_purpose -eq 'behavior_training') {
                        foreach ($s in $sessions) {
                            $s.session_type = 'training'
                            $s.day_type = 'training'
                        }
                    }
                    if ($sessions.Count) {
                        $manifest | Add-Member -NotePropertyName behavior_sessions -NotePropertyValue $sessions -Force
                    }
                } catch {
                    Write-Host "[WARN] Could not read Bpod summary metadata: $_"
                }
            }
        }
        $manifest.collected_files = $files
        $manifest.collection_status = "finalized"
        $manifest.finalized_at = NowStamp
        $tmpPath = "$manifestPath.tmp"
        Write-ManifestJson -Manifest $manifest -Path $tmpPath
        Move-Item -LiteralPath $tmpPath -Destination $manifestPath -Force
        Write-Host "[OK] Collection manifest finalized with $($files.Count) files"
    } catch {
        Write-Host "[WARN] Could not finalize collection manifest: $_"
    }
}

function Set-QCManifestClassification {
    param([string]$Dest, [bool]$HasTrackingVideo)

    $manifestPath = Join-Path $Dest "collection_manifest.json"
    if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $capture = $manifest.qc_capture
        if ($HasTrackingVideo) {
            $manifest.collection_purpose = "openfield_fov_qc"
            $manifest.behavior_protocol = "openfield_free"
            $manifest.data_use_notes = "FOV QC with tracking video/timestamps; FastZ identifies the miniscope focal-plane setting."
            if ($null -ne $capture -and $null -ne $capture.utlens_z_candidate) {
                $manifest | Add-Member -Force -NotePropertyName utlens_z -NotePropertyValue $capture.utlens_z_candidate
            }
            $manifest.PSObject.Properties.Remove("motor_position")
        } else {
            $manifest.collection_purpose = "headfixed_fov_qc"
            $manifest.behavior_protocol = "none"
            $manifest.data_use_notes = "Head-fixed FOV QC without tracking video; motor coordinates identify the relative FOV location."
            if ($null -ne $capture -and $null -ne $capture.motor_position_candidate) {
                $manifest | Add-Member -Force -NotePropertyName motor_position -NotePropertyValue $capture.motor_position_candidate
            }
            $manifest.PSObject.Properties.Remove("utlens_z")
        }
        $manifest.PSObject.Properties.Remove("qc_capture")
        $tmpPath = "$manifestPath.tmp"
        Write-ManifestJson -Manifest $manifest -Path $tmpPath
        Move-Item -LiteralPath $tmpPath -Destination $manifestPath -Force
    } catch {
        Write-Host "[WARN] Could not classify QC manifest: $_"
    }
}

function Set-StandardManifestClassification {
    param([string]$Dest, [string]$BehaviorType)

    $manifestPath = Join-Path $Dest "collection_manifest.json"
    if (!(Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $hasPower = $false
        foreach ($beam in @($manifest.laser_power.beams)) {
            if (($null -ne $beam.power_fraction -and [double]$beam.power_fraction -gt 0) -or
                ($null -ne $beam.power_percent_legacy -and [double]$beam.power_percent_legacy -gt 0)) {
                $hasPower = $true
            }
        }
        if ($BehaviorType -match "Training") {
            $manifest.collection_purpose = "behavior_training"
            $manifest.PSObject.Properties.Remove("utlens_z")
        } elseif ($BehaviorType -match "Experiment") {
            if ($hasPower) {
                $manifest.collection_purpose = "openfield_experiment"
            } else {
                $manifest.collection_purpose = "behavior_only_experiment"
                $manifest.PSObject.Properties.Remove("utlens_z")
            }
        } else {
            $manifest.collection_purpose = "behavior_training"
            $manifest.PSObject.Properties.Remove("utlens_z")
        }
        $tmpPath = "$manifestPath.tmp"
        Write-ManifestJson -Manifest $manifest -Path $tmpPath
        Move-Item -LiteralPath $tmpPath -Destination $manifestPath -Force
    } catch {
        Write-Host "[WARN] Could not classify standard manifest: $_"
    }
}

try {
    if (!(Test-Path -LiteralPath $JobPath -PathType Leaf)) {
        throw "Job file not found: $JobPath"
    }

    $job = Get-Content -LiteralPath $JobPath -Raw | ConvertFrom-Json
    $script:Job = $job
    $script:StatusPath = $job.status_path
    $script:Items = @()

    Write-Status -Status "RUNNING" -Message "External copy worker started"

    . (Join-Path $PSScriptRoot '..\..\scripts\network\resolve_copy_source_path.ps1')
    $job.tracking_root = Resolve-CopySourcePath -PrimaryPath $job.tracking_root
    $job.bpod_root = Resolve-CopySourcePath -PrimaryPath $job.bpod_root

    $sessionTime = Parse-Date $job.session_timestamp
    $dest = [string]$job.data_path
    $exp = [string]$job.experimentID
    $timeDiffWarnMin = if ($null -ne $job.timeDiffWarnMin) { [double]$job.timeDiffWarnMin } else { 5.0 }
    $bpodImagingMaxDiffMin = if ($null -ne $job.bpodImagingMaxDiffMin) { [double]$job.bpodImagingMaxDiffMin } else { 15.0 }
    $trackingImagingMaxDiffMin = if ($null -ne $job.trackingImagingMaxDiffMin) { [double]$job.trackingImagingMaxDiffMin } else { 10.0 }
    $isFovQc = ([string]$job.collection_mode -eq "fov_qc")

    $jobAnimalCode = [string]$job.animalCode
    if ($jobAnimalCode -eq "") { $jobAnimalCode = Get-AnimalCode ([string]$job.animalID) }

    $pathAnimalLabel = Get-AnimalLabel $dest
    $pathAnimalCode = Get-AnimalCode $pathAnimalLabel
    if ($pathAnimalCode -ne "" -and $jobAnimalCode -ne "" -and $pathAnimalCode -ne $jobAnimalCode) {
        Add-Item -Label "Animal code guard" -Pattern "data_path vs job" -Status "WARN" -Note "Job animal code $jobAnimalCode did not match destination animal code $pathAnimalCode; using destination code for BPod lookup."
        $jobAnimalCode = $pathAnimalCode
        $job.animalCode = $pathAnimalCode
        if ($pathAnimalLabel -ne "") { $job.animalID = $pathAnimalLabel }
    } elseif ($jobAnimalCode -eq "" -and $pathAnimalCode -ne "") {
        Add-Item -Label "Animal code guard" -Pattern "data_path" -Status "WARN" -Note "Job animal code was empty; using destination animal code $pathAnimalCode for BPod lookup."
        $jobAnimalCode = $pathAnimalCode
        $job.animalCode = $pathAnimalCode
        if ($pathAnimalLabel -ne "") { $job.animalID = $pathAnimalLabel }
    }

    $imagingWindow = Get-ImagingTimeWindow -Dest $dest -FallbackTime $sessionTime
    $matchingTime = $imagingWindow.End
    if ($imagingWindow.UsedFallback) {
        Add-Item -Label "Imaging time anchor" -Pattern "*.tif/*.h5" -Status "FAIL" `
            -Note "No TIFF/H5 was present; external files cannot be matched safely from the consolidation time alone."
    } else {
        Add-Item -Label "Imaging time anchor" -Pattern "*.tif/*.h5" -Status "OK" `
            -Note ("Using captured imaging file times: start {0}, end {1}. Consolidation time is ignored." -f $imagingWindow.Start, $imagingWindow.End) `
            -Src $imagingWindow.Reference.FullName
    }

    if ($imagingWindow.UsedFallback) {
        $trackingPair = [pscustomobject]@{
            Video = $null
            Csv = $null
            Token = ""
            DiffMin = [double]::PositiveInfinity
            Detail = "tracking selection skipped because no TIFF/H5 imaging-time anchor exists"
        }
    } else {
        $trackingPair = Select-TrackingPair -Root $job.tracking_root -SessionTime $matchingTime -MaxDiffMin $trackingImagingMaxDiffMin
    }
    if ($null -eq $trackingPair.Csv) {
        $missingTrackingStatus = if ($isFovQc) { "SKIP" } else { "FAIL" }
        Add-Item -Label "Tracking timestamps (.csv)" -Pattern "mini2p2_top_video_timestamps*.csv" -Status $missingTrackingStatus -Note $trackingPair.Detail
        Add-Item -Label "Tracking video (.mp4)" -Pattern "mini2p2_top_video*.mp4" -Status $missingTrackingStatus -Note "No timestamp CSV was available to identify the matching Bonsai mp4."
    } elseif ($null -eq $trackingPair.Video) {
        Add-Item -Label "Tracking timestamps (.csv)" -Pattern "mini2p2_top_video_timestamps*.csv" -Status "OK" -Note $trackingPair.Detail -Src $trackingPair.Csv.FullName
        Add-Item -Label "Tracking video (.mp4)" -Pattern "mini2p2_top_video*.mp4" -Status "FAIL" -Note $trackingPair.Detail
    } else {
        $trackingTimingStatus = if ($trackingPair.DiffMin -gt $timeDiffWarnMin) { "WARN" } else { "OK" }
        foreach ($pairItem in @(
            @{ Label = "Tracking video (.mp4)"; Pattern = "mini2p2_top_video*.mp4"; File = $trackingPair.Video },
            @{ Label = "Tracking timestamps (.csv)"; Pattern = "mini2p2_top_video_timestamps*.csv"; File = $trackingPair.Csv }
        )) {
            if (!(Wait-Stable -Path $pairItem.File.FullName -StableSec ([double]$job.externalStableSec) -TimeoutSec ([double]$job.externalSettleTimeoutSec))) {
                Add-Item -Label $pairItem.Label -Pattern $pairItem.Pattern -Status "FAIL" -Note "file did not become size-stable before timeout" -Src $pairItem.File.FullName
                continue
            }

            $dst = Copy-WithPrefix -File $pairItem.File -ExperimentID $exp -Dest $dest
            if ($pairItem.Pattern -like "*.mp4") {
                $mp4Check = Test-Mp4ContainerClosed -Path $dst
                if (-not $mp4Check.Ok) {
                    $pairedCsvDst = if ($trackingPair.Csv) { Join-Path $dest ("scan{0}_{1}" -f $exp, $trackingPair.Csv.Name) } else { "" }
                    $pairedCsvSrc = if ($trackingPair.Csv) { $trackingPair.Csv.FullName } else { "" }
                    Add-Item -Label $pairItem.Label -Pattern $pairItem.Pattern -Status "FAIL" `
                        -Note ($trackingPair.Detail + "; " + $mp4Check.Note) `
                        -Src $pairItem.File.FullName -Dst $dst
                    Write-TrackingRepairJob -Kind "mp4" `
                        -SourcePath $pairItem.File.FullName `
                        -DestinationPath $dst `
                        -CsvSourcePath $pairedCsvSrc `
                        -CsvDestinationPath $pairedCsvDst `
                        -Reason $mp4Check.Note `
                        -Token $trackingPair.Token `
                        -Job $job | Out-Null
                    continue
                }
                Add-Item -Label $pairItem.Label -Pattern $pairItem.Pattern -Status $trackingTimingStatus `
                    -Note ($trackingPair.Detail + "; " + $mp4Check.Note + " mp4 LastWriteTime is ignored because post-session merging can update it.") `
                    -Src $pairItem.File.FullName -Dst $dst -TimeDiffMin $trackingPair.DiffMin
            } elseif ($pairItem.Pattern -like "*.csv") {
                $csvCheck = Test-TrackingCsvComplete -Path $dst
                if (-not $csvCheck.Ok) {
                    Add-Item -Label $pairItem.Label -Pattern $pairItem.Pattern -Status "WARN" `
                        -Note ($trackingPair.Detail + "; " + $csvCheck.Note) `
                        -Src $pairItem.File.FullName -Dst $dst
                    continue
                }
                Add-Item -Label $pairItem.Label -Pattern $pairItem.Pattern -Status $trackingTimingStatus `
                    -Note ($trackingPair.Detail + "; " + $csvCheck.Note) `
                    -Src $pairItem.File.FullName -Dst $dst -TimeDiffMin $trackingPair.DiffMin
            } else {
                Add-Item -Label $pairItem.Label -Pattern $pairItem.Pattern -Status "OK" `
                    -Note $trackingPair.Detail `
                    -Src $pairItem.File.FullName -Dst $dst
            }
        }
    }

    $qcHasTrackingVideo = ($null -ne $trackingPair.Csv -and $null -ne $trackingPair.Video)
    $animalCode = $jobAnimalCode
    if (-not $isFovQc) {
    $animalFolder = Find-BpodAnimalFolder -BpodRoot $job.bpod_root -AnimalCode $animalCode
    if ($imagingWindow.UsedFallback) {
        Add-Item -Label "BPod session files" -Pattern "*.mat/*.txt/*.csv" -Status "FAIL" -Note "BPod selection skipped because no TIFF/H5 imaging-time anchor exists."
    } elseif ($null -eq $animalFolder) {
        Add-Item -Label "BPod session files" -Pattern "*.mat/*.txt/*.csv" -Status "FAIL" -Note "No BPod animal folder matched core animal code $animalCode"
    } else {
        $bpodSel = Select-BpodMatCandidate -AnimalFolder $animalFolder.FullName `
            -ImagingStart $imagingWindow.Start -ImagingEnd $matchingTime `
            -MaxDiffMin $bpodImagingMaxDiffMin
        if ($null -eq $bpodSel.Folder) {
            $candidatePath = if ($bpodSel.Mat) { $bpodSel.Mat.FullName } else { "" }
            Add-Item -Label "BPod session files" -Pattern "Session Data" -Status "FAIL" -Note $bpodSel.Detail -Src $candidatePath
        } else {
            $bpodMatSel = [pscustomobject]@{ File = $bpodSel.Mat; Detail = $bpodSel.Detail }
            $bpodTimingOk = $false

            if ($null -eq $bpodMatSel.File) {
                Add-Item -Label "BPod session (.mat)" -Pattern "*.mat" -Status "FAIL" -Note $bpodMatSel.Detail
            } else {
                $timingCheck = Test-BpodMatAgainstImagingTime -BpodMat $bpodMatSel.File -Dest $dest -MaxDiffMin $bpodImagingMaxDiffMin
                if (-not $timingCheck.Ok) {
                    $imgPath = if ($timingCheck.ImagingFile) { $timingCheck.ImagingFile.FullName } else { "" }
                    Add-Item -Label "BPod vs ScanImage timing guard" -Pattern "*.mat vs *.tif/*.h5" -Status "FAIL" `
                        -Note $timingCheck.Note `
                        -Src $bpodMatSel.File.FullName -Dst $imgPath -TimeDiffMin $timingCheck.DiffMin

                    $sessionLabel = if ($script:Job) { [string]$script:Job.animalID } else { "?" }
                    $scanID = if ($script:Job) { [string]$script:Job.experimentID } else { "?" }
                    $imgLines = if ($timingCheck.ImagingFile) {
                        @(
                            "ScanImage file: $($timingCheck.ImagingFile.FullName)",
                            "ScanImage LastWriteTime: $($timingCheck.ImagingFile.LastWriteTime)"
                        )
                    } else {
                        @("ScanImage file: NOT FOUND")
                    }
                    $lines = @(
                        "BPod files were not copied.",
                        "Reason: $($timingCheck.Note)",
                        "",
                        "Session time: $($job.session_timestamp)",
                        "Destination: $dest",
                        "BPod mat: $($bpodMatSel.File.FullName)",
                        "BPod LastWriteTime: $($bpodMatSel.File.LastWriteTime)"
                    ) + $imgLines + @(
                        "",
                        "Action needed: check the ScanImage basename/animal label. If needed, manually place the correct BPod files in the session folder, then run the verification worker."
                    )
                    Send-CopyDiscordAlert -Title "BPod copy blocked: $sessionLabel scan$scanID" -Message ($lines -join "`n")
                } else {
                    Add-Item -Label "BPod vs ScanImage timing guard" -Pattern "*.mat vs *.tif/*.h5" -Status "OK" `
                        -Note $timingCheck.Note `
                        -Src $bpodMatSel.File.FullName -Dst $timingCheck.ImagingFile.FullName -TimeDiffMin $timingCheck.DiffMin
                    $bpodTimingOk = $true
                }
            }

            if ($bpodTimingOk) {
            foreach ($spec in @(
                @{ Label = "BPod session (.mat)"; Pattern = "*.mat" },
                @{ Label = "BPod session summary (.txt)"; Pattern = "*SessionSummary.txt" },
                @{ Label = "BPod session summary (.csv)"; Pattern = "*SessionSummary.csv" }
            )) {
                if ($spec.Pattern -eq "*.mat") {
                    $sel = $bpodMatSel
                } elseif ($spec.Pattern -eq "*SessionSummary.txt") {
                    $sel = Select-BpodCompanion -Root $bpodSel.Folder.FullName -MatFile $bpodMatSel.File -Suffix "_SessionSummary.txt" -FallbackPattern $spec.Pattern -SessionTime $matchingTime
                } else {
                    $sel = Select-BpodCompanion -Root $bpodSel.Folder.FullName -MatFile $bpodMatSel.File -Suffix "_SessionSummary.csv" -FallbackPattern $spec.Pattern -SessionTime $matchingTime
                }
                if ($null -eq $sel.File) {
                    Add-Item -Label $spec.Label -Pattern $spec.Pattern -Status "FAIL" -Note $sel.Detail
                    continue
                }
                $dst = Copy-WithPrefix -File $sel.File -ExperimentID $exp -Dest $dest
                $tDiff = [math]::Abs(($sel.File.LastWriteTime - $matchingTime).TotalMinutes)
                if ($tDiff -gt $timeDiffWarnMin) {
                    Add-Item -Label $spec.Label -Pattern $spec.Pattern -Status "WARN" `
                        -Note ("{0}; {1:n1} min from session time - review required" -f $sel.Detail, $tDiff) `
                        -Src $sel.File.FullName -Dst $dst -TimeDiffMin $tDiff
                } else {
                    Add-Item -Label $spec.Label -Pattern $spec.Pattern -Status "OK" `
                        -Note $sel.Detail -Src $sel.File.FullName -Dst $dst -TimeDiffMin $tDiff
                }
            }

            $mFile = @(Get-ChildItem -LiteralPath $bpodSel.Folder.FullName -Filter "*.m" -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1)
            if ($mFile.Count -gt 0) {
                $dst = Copy-WithPrefix -File $mFile[0] -ExperimentID $exp -Dest $dest
                Add-Item -Label "BPod protocol backup (.m)" -Pattern "*.m" -Status "OK" `
                    -Note "Copied latest protocol backup; timestamp may be older when protocol code has not changed" `
                    -Src $mFile[0].FullName -Dst $dst
            } else {
                Add-Item -Label "BPod protocol backup (.m)" -Pattern "*.m" -Status "SKIP" -Note "No protocol backup found"
            }

            $behaviorType = $bpodSel.Folder.Parent.Name
            Update-CollectionManifestBehavior -Dest $dest `
                -BehaviorType $behaviorType
            Set-StandardManifestClassification -Dest $dest `
                -BehaviorType $behaviorType
            }
        }
    }
    }

    if ($isFovQc) {
        Set-QCManifestClassification -Dest $dest -HasTrackingVideo $qcHasTrackingVideo
    }

    Finalize-CollectionManifest -Dest $dest

    if ($isFovQc) {
        Add-Item -Label "Post-copy verifier" -Pattern "session folder" -Status "SKIP" `
            -Note "standard-session verifier does not apply to FOV QC collections" -Src $dest
    } else {
        $postVerify = Invoke-PostCopyVerifier -SessionPath $dest `
            -TrackingWarnMin $timeDiffWarnMin `
            -TrackingMaxMin $trackingImagingMaxDiffMin `
            -BpodMaxMin $bpodImagingMaxDiffMin
        Add-Item -Label "Post-copy verifier" -Pattern "session folder" `
            -Status $postVerify.Status -Note $postVerify.Note -Src $dest
    }

    $fail = @($script:Items | Where-Object status -eq "FAIL").Count
    $failItems = @($script:Items | Where-Object status -eq "FAIL")
    $allWarnItems = @($script:Items | Where-Object status -eq "WARN")
    $warnItems = @($script:Items | Where-Object { $_.status -eq "WARN" -and $null -ne $_.time_diff_min })

    if ($failItems.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($script:DiscordWebhookUrl)) {
        $sessionLabel = if ($script:Job) { [string]$script:Job.animalID } else { "?" }
        $scanID       = if ($script:Job) { [string]$script:Job.experimentID } else { "?" }
        $lines = @(
            "Copy completed with failures; upload will be blocked.",
            "",
            "Session date/time: $($job.session_timestamp)",
            "Scan: scan$scanID",
            "Destination: $dest",
            "",
            "Files needing manual review:"
        )
        foreach ($it in $failItems) {
            $lines += "  - [$($it.status)] $($it.label): $($it.note)"
            if (-not [string]::IsNullOrWhiteSpace([string]$it.src)) { $lines += "    src: $($it.src)" }
            if (-not [string]::IsNullOrWhiteSpace([string]$it.dst)) { $lines += "    dst: $($it.dst)" }
        }
        $lines += ""
        $lines += "Action needed: re-copy or regenerate the flagged files, then run the verifier before upload."
        Send-CopyDiscordAlert -Title "Copy failed/manual review: $sessionLabel scan$scanID" -Message ($lines -join "`n")
    }

    if ($warnItems.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($script:DiscordWebhookUrl)) {
        $sessionLabel = if ($script:Job) { [string]$script:Job.animalID } else { "?" }
        $scanID       = if ($script:Job) { [string]$script:Job.experimentID } else { "?" }
        $lines = @(
            "Session time: $($job.session_timestamp)",
            "",
            "Files with large time gap (>${timeDiffWarnMin} min from session):"
        )
        foreach ($it in $warnItems) {
            $lines += "  - $($it.label) - $($it.time_diff_min) min"
        }
        $lines += ""
        $bpodWarn  = @($warnItems | Where-Object { $_.label -like "BPod*" }).Count
        $trackWarn = @($warnItems | Where-Object { $_.label -notlike "BPod*" }).Count
        if ($bpodWarn -gt 0 -and $trackWarn -eq 0) {
            $lines += "Tip: only BPod files are flagged. ScanImage animal label may not have been updated before scanning."
        }
        try {
            Invoke-DiscordWebhook -WebhookUrl $script:DiscordWebhookUrl `
                -Title "Review required: $sessionLabel scan$scanID" `
                -Message ($lines -join "`n") `
                -Username $script:DiscordUsername
        } catch { Write-Host "WARNING: Discord alert failed: $_" }
    }

    if ($fail -gt 0) {
        Write-Status -Status "FAILED" -Message "External copy completed with failures; manual review required" -Items $script:Items
    } elseif ($allWarnItems.Count -gt 0) {
        Write-Status -Status "DONE" -Message "External copy completed with warnings; review required" -Items $script:Items
    } else {
        Write-Status -Status "DONE" -Message "External copy completed" -Items $script:Items
    }
} catch {
    if ($script:StatusPath) {
        Write-Status -Status "FAILED" -Message $_.Exception.Message -Items $script:Items
    }
    throw
}
