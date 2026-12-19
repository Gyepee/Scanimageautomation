param(
    [datetime]$ExcludeDate = [datetime]::Today,
    [string[]]$Animals = @("ROS-2335", "ROS-2338")
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "..\common\site_config.ps1")
$site = Get-ScanImageSiteConfig
if ([string]::IsNullOrWhiteSpace([string]$site.rspaceOpsRoot)) { throw "Site config is missing 'rspaceOpsRoot'." }
$repoRoot = [string]$site.rspaceOpsRoot
$dataRoot = [string]$site.dataRoot
$python = "C:\Users\ScanImage\AppData\Local\Programs\Python\Python312\python.exe"
$personalConfig = Join-Path $repoRoot "archive\legacy_1_data_qc\config\rspace_personal_conf.legacy_1_data_qc.json"
$logRoot = Join-Path $repoRoot "outputs\scheduled_raw_imaging"
$stamp = Get-Date -Format "yyyyMMdd_HHmmss"
$logPath = Join-Path $logRoot "raw_imaging_backfill_$stamp.log"

New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
Start-Transcript -LiteralPath $logPath -Force

try {
    $uploadTask = Get-ScheduledTask -TaskName "ScanImageCompletedSessionUpload" -ErrorAction Stop
    $transferProcesses = @(
        Get-CimInstance Win32_Process |
            Where-Object { $_.Name -ieq "WinSCP.com" }
    )
    if ($uploadTask.State -eq "Running" -or $transferProcesses.Count -gt 0) {
        throw "Data upload is active; raw-imaging backfill will not compete for disk or network I/O."
    }

    if (-not (Test-Path -LiteralPath $python)) {
        throw "Python runtime not found: $python"
    }
    if (-not (Test-Path -LiteralPath $repoRoot)) {
        throw "RSpace repository is not accessible: $repoRoot"
    }
    if (-not (Test-Path -LiteralPath $dataRoot)) {
        throw "Data root is not accessible: $dataRoot"
    }

    $beforeDate = $ExcludeDate.ToString("yyyy-MM-dd")
    $env:PYTHONPATH = Join-Path $repoRoot "src"

    $draftArgs = @(
        "-m", "rspace_ops.raw_imaging_notes",
        "--navigator-root", $repoRoot,
        "--data-root", $dataRoot,
        "--before-date", $beforeDate,
        "--make-images"
    )
    foreach ($animal in $Animals) {
        $draftArgs += @("--animal", $animal)
    }

    Write-Host "Generating first-500-frame previews for $($Animals -join ', ') before $beforeDate."
    & $python @draftArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Raw-imaging preview generation failed with exit code $LASTEXITCODE."
    }

    $applyArgs = @(
        "-m", "rspace_ops.raw_imaging_rspace",
        "--navigator-root", $repoRoot,
        "--personal-config", $personalConfig,
        "--apply"
    )
    foreach ($animal in $Animals) {
        $applyArgs += @("--animal", $animal)
    }

    Write-Host "Updating one RSpace date document per animal/date and refreshing local mirrors."
    & $python @applyArgs
    if ($LASTEXITCODE -ne 0) {
        throw "RSpace raw-imaging apply failed with exit code $LASTEXITCODE."
    }

    Write-Host "Raw-imaging backfill completed successfully."
}
finally {
    Stop-Transcript
}

