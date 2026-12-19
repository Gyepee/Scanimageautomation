param(
    [string]$JobDir = "C:\Users\ScanImage\Documents\ScanImageAutomation\state\tracking_repair_jobs",
    [switch]$Once,
    [switch]$AlertDiscord
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "..\..\scripts\discord\Send-DiscordAlert.ps1")

$script:DiscordWebhookUrl = ""
$script:DiscordUsername = "ScanImage Repair Bot"

function NowStamp {
    return (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff")
}

function Load-RepairDiscordFromConfig {
    $cfgPath = Join-Path $PSScriptRoot "..\..\config\upload_sessions_config.json"
    $script:DiscordWebhookUrl = ""
    $script:DiscordUsername = "ScanImage Repair Bot"

    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
            if ($cfg.discord -and $cfg.discord.enabled -and -not [string]::IsNullOrWhiteSpace($cfg.discord.webhookUrl)) {
                $script:DiscordWebhookUrl = [string]$cfg.discord.webhookUrl
                if ($cfg.discord.repairUsername) { $script:DiscordUsername = [string]$cfg.discord.repairUsername }
            }
        } catch { }
    }
}

function Send-RepairDiscordAlert {
    param([string]$Title, [string]$Message)

    if (-not $AlertDiscord) { return }
    if ([string]::IsNullOrWhiteSpace($script:DiscordWebhookUrl)) { return }

    try {
        Invoke-DiscordWebhook -WebhookUrl $script:DiscordWebhookUrl -Title $Title -Message $Message -Username $script:DiscordUsername
    } catch {
        Write-Host "WARNING: Discord alert failed: $_"
    }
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
            return [pscustomobject]@{ Ok = $false; Note = "mp4 has no moov atom; encoder has not finalized it yet." }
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

function Wait-Stable {
    param(
        [string]$Path,
        [double]$StableSec = 6.0,
        [double]$TimeoutSec = 90.0
    )

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }

    $last = -1L
    $stableStart = Get-Date
    $overallStart = Get-Date
    while (((Get-Date) - $overallStart).TotalSeconds -le $TimeoutSec) {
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

function Save-RepairJob {
    param([string]$Path, [object]$Job)
    $Job | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Set-JobProperty {
    param(
        [object]$Job,
        [string]$Name,
        [object]$Value
    )

    if ($Job.PSObject.Properties.Name -contains $Name) {
        $Job.$Name = $Value
    } else {
        $Job | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}

function Invoke-SessionVerifier {
    param([object]$Job)

    if ([string]::IsNullOrWhiteSpace([string]$Job.session_path)) { return }
    if (!(Test-Path -LiteralPath ([string]$Job.session_path) -PathType Container)) { return }

    $verifyScript = Join-Path $PSScriptRoot "..\..\scripts\upload\verify_session_folder_for_upload.ps1"
    $argsForVerifier = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $verifyScript,
        "-SessionPath", ([string]$Job.session_path),
        "-UpdateStatus"
    )

    & powershell.exe @argsForVerifier
}

function Test-SourceReady {
    param([object]$Job)

    $kind = ([string]$Job.kind).ToLowerInvariant()
    if ($kind -eq "mp4") {
        return Test-Mp4ContainerClosed -Path ([string]$Job.source_path)
    }
    return [pscustomobject]@{ Ok = $false; Note = "unsupported repair job kind: $($Job.kind)" }
}

if (!(Test-Path -LiteralPath $JobDir -PathType Container)) {
    Write-Host "No tracking repair job directory found: $JobDir"
    return
}

if ($AlertDiscord) {
    Load-RepairDiscordFromConfig
}

$jobs = @(Get-ChildItem -LiteralPath $JobDir -File -Filter "*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
if ($jobs.Count -eq 0) {
    Write-Host "No tracking repair jobs pending."
    return
}

foreach ($jobFile in $jobs) {
    $job = Get-Content -LiteralPath $jobFile.FullName -Raw | ConvertFrom-Json
    if ([string]$job.status -eq "DONE") { continue }

    $job.attempt_count = if ($null -ne $job.attempt_count) { [int]$job.attempt_count + 1 } else { 1 }
    Set-JobProperty -Job $job -Name "last_attempt_at" -Value (NowStamp)

    if (!(Test-Path -LiteralPath ([string]$job.source_path) -PathType Leaf)) {
        $job.status = "WAITING"
        $job.last_result = "source file is not available: $($job.source_path)"
        Save-RepairJob -Path $jobFile.FullName -Job $job
        Write-Host "[WAITING] $($jobFile.Name): $($job.last_result)"
        continue
    }

    if (-not (Wait-Stable -Path ([string]$job.source_path))) {
        $job.status = "WAITING"
        $job.last_result = "source file did not become size-stable before timeout"
        Save-RepairJob -Path $jobFile.FullName -Job $job
        Write-Host "[WAITING] $($jobFile.Name): $($job.last_result)"
        continue
    }

    $ready = Test-SourceReady -Job $job
    if (-not $ready.Ok) {
        $job.status = "WAITING"
        $job.last_result = $ready.Note
        Save-RepairJob -Path $jobFile.FullName -Job $job
        Write-Host "[WAITING] $($jobFile.Name): $($ready.Note)"
        continue
    }

    Copy-Item -LiteralPath ([string]$job.source_path) -Destination ([string]$job.destination_path) -Force

    $destReady = Test-SourceReady -Job ([pscustomobject]@{
        kind = $job.kind
        source_path = $job.destination_path
    })
    if (-not $destReady.Ok) {
        $job.status = "FAILED"
        $job.last_result = "copied destination still failed validation: $($destReady.Note)"
        Save-RepairJob -Path $jobFile.FullName -Job $job
        Write-Host "[FAILED] $($jobFile.Name): $($job.last_result)"
        continue
    }

    $csvResult = "no paired CSV path recorded"
    if (-not [string]::IsNullOrWhiteSpace([string]$job.csv_source_path) -and
        -not [string]::IsNullOrWhiteSpace([string]$job.csv_destination_path)) {
        if (Test-Path -LiteralPath ([string]$job.csv_source_path) -PathType Leaf) {
            if (Wait-Stable -Path ([string]$job.csv_source_path) -StableSec 3 -TimeoutSec 30) {
                $csvReady = Test-TrackingCsvComplete -Path ([string]$job.csv_source_path)
                if ($csvReady.Ok) {
                    Copy-Item -LiteralPath ([string]$job.csv_source_path) -Destination ([string]$job.csv_destination_path) -Force
                    $csvResult = "paired CSV copied; $($csvReady.Note)"
                } else {
                    $csvResult = "paired CSV not copied because source is still incomplete: $($csvReady.Note)"
                }
            } else {
                $csvResult = "paired CSV not copied because source did not become size-stable"
            }
        } else {
            $csvResult = "paired CSV source missing: $($job.csv_source_path)"
        }
    }

    $job.status = "DONE"
    $job.last_result = "copied finalized mp4 from source and verified destination; $($destReady.Note); $csvResult"
    Set-JobProperty -Job $job -Name "completed_at" -Value (NowStamp)
    Save-RepairJob -Path $jobFile.FullName -Job $job
    Write-Host "[DONE] $($jobFile.Name): $($job.last_result)"

    Invoke-SessionVerifier -Job $job

    $verifyStatus = ""
    if (-not [string]::IsNullOrWhiteSpace([string]$job.status_path) -and
        (Test-Path -LiteralPath ([string]$job.status_path) -PathType Leaf)) {
        try {
            $statusData = Get-Content -LiteralPath ([string]$job.status_path) -Raw | ConvertFrom-Json
            $verifyStatus = "Verifier status: $($statusData.status); ok=$($statusData.ok_count), warn=$($statusData.warn_count), fail=$($statusData.fail_count)"
        } catch {
            $verifyStatus = "Verifier status could not be read from external_copy_status.json"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($verifyStatus)) {
        Write-Host "[VERIFY] $($jobFile.Name): $verifyStatus"
    }

    if ($Once) { break }
}
