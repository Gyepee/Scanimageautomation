param(
    [string]$ConfigPath = "C:\Users\ScanImage\Documents\ScanImageAutomation\config\upload_sessions_config.json"
)

$ErrorActionPreference = "Stop"
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$localRoot = [string]$cfg.dataRoot
if ([string]::IsNullOrWhiteSpace($localRoot)) { throw "dataRoot is not set in $ConfigPath" }
$remoteRoot = ([string]$cfg.remoteRoot).TrimEnd('/')
$dll = @(
    "C:\Program Files (x86)\WinSCP\WinSCPnet.dll",
    "C:\Program Files\WinSCP\WinSCPnet.dll"
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $dll) { throw "WinSCPnet.dll not found" }
Add-Type -Path $dll

$options = New-Object WinSCP.SessionOptions
$options.Protocol = [WinSCP.Protocol]::Sftp
$options.HostName = [string]$cfg.winscp.host
$options.UserName = [string]$cfg.winscp.user
$options.Password = [string]$cfg.winscp.password
$options.SshHostKeyFingerprint = [string]$cfg.winscp.hostKey
$options.Timeout = [TimeSpan]::FromMinutes(5)

$transfer = New-Object WinSCP.TransferOptions
$transfer.TransferMode = [WinSCP.TransferMode]::Binary
$transfer.PreserveTimestamp = $false
$transfer.OverwriteMode = [WinSCP.OverwriteMode]::Overwrite

$items = @(
    @{ Session='JJ_ROS-2172_2026-02-03_scan9FYITH1X_sess9FYITH1X'; Files=@('collection_manifest.json') },
    @{ Session='JJ_ROS-2338_2026-09-18_scan9G29ZO23_sess9G29ZO23'; Files=@('collection_manifest.json','external_copy_status.json') },
    @{ Session='JJ_ROS-2172_2025-11-27_scan9FXE9MYB_sess9FXE9MYB'; Files=@('scan9FXE9MYB_JJ_ROS-2172_00011.tif','scan9FXE9MYB_JJ_ROS-2172_0011.h5','scan9FXE9MYB_mini2p2_top_video_2025-11-27T13_21_39.mp4','scan9FXE9MYB_mini2p2_top_video_timestamps_tracking_2025-11-27T13_21_39.csv') },
    @{ Session='JJ_ROS-2338_2026-09-14_scan9G27LW84_sess9G27LW84'; Files=@('scan9G27LW84_mini2p2_top_video_2026-09-14T16_40_48.mp4','scan9G27LW84_mini2p2_top_video_timestamps_tracking_2026-09-14T16_40_48.csv','collection_manifest.json') },
    @{ Session='JJ_ROS-2172_2025-11-21_scan9FXASTQ4_sess9FXASTQ4'; Files=@('scan9FXASTQ4_mini2p2_top_video_2025-11-21T17_35_50.mp4') }
)

$session = New-Object WinSCP.Session
try {
    $session.Open($options)
    foreach ($item in $items) {
        $remoteDir = "$remoteRoot/$($item.Session)"
        if (-not $session.FileExists($remoteDir)) { throw "Remote folder missing: $remoteDir" }
        foreach ($name in $item.Files) {
            $local = Join-Path (Join-Path $localRoot $item.Session) $name
            if (-not (Test-Path -LiteralPath $local -PathType Leaf)) { throw "Local file missing: $local" }
            $remote = "$remoteDir/$name"
            Write-Host "UPLOAD $($item.Session)/$name"
            $result = $session.PutFiles($local, $remote, $false, $transfer)
            $result.Check()
            $localBytes = (Get-Item -LiteralPath $local).Length
            $remoteBytes = $session.GetFileInfo($remote).Length
            if ([int64]$localBytes -ne [int64]$remoteBytes) {
                throw "Size mismatch after upload: $remote local=$localBytes remote=$remoteBytes"
            }
            Write-Host "OK bytes=$localBytes"
        }
    }

    $reportLocal = Join-Path $localRoot 'manifest_audit_response_2026-10-02.md'
    $reportRemote = "$remoteRoot/manifest_audit_response_2026-10-02.md"
    $result = $session.PutFiles($reportLocal, $reportRemote, $false, $transfer)
    $result.Check()
    $localBytes = (Get-Item -LiteralPath $reportLocal).Length
    $remoteBytes = $session.GetFileInfo($reportRemote).Length
    if ([int64]$localBytes -ne [int64]$remoteBytes) { throw "Audit response size mismatch" }
    Write-Host "DONE report_bytes=$localBytes"
}
finally {
    $session.Dispose()
}
