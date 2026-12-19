param(
    [string]$ConfigPath = "C:\Users\ScanImage\Documents\ScanImageAutomation\config\upload_sessions_config.json",
    [string]$RunLabel = "20261002_1400"
)

$ErrorActionPreference = "Stop"
$animalPattern = '^JJ_ROS-(2172|2309|2314|2316|2325|2326|2329)_.*_scan.*_sess'
$stateRoot = "C:\Users\ScanImage\Documents\ScanImageAutomation\state\manifest_sync"
New-Item -ItemType Directory -Path $stateRoot -Force | Out-Null
$logPath = Join-Path $stateRoot ("manifest_sync_{0}.log" -f $RunLabel)
$summaryPath = Join-Path $stateRoot ("manifest_sync_{0}.json" -f $RunLabel)

function Write-Log([string]$Message) {
    $line = "{0} {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff'), $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$localRoot = [string]$cfg.dataRoot
if ([string]::IsNullOrWhiteSpace($localRoot)) { throw "dataRoot is not set in $ConfigPath" }
$remoteRoot = ([string]$cfg.remoteRoot).TrimEnd('/')
$dllCandidates = @(
    "C:\Program Files (x86)\WinSCP\WinSCPnet.dll",
    "C:\Program Files\WinSCP\WinSCPnet.dll"
)
$dllPath = $dllCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $dllPath) { throw "WinSCPnet.dll not found" }
Add-Type -Path $dllPath

$options = New-Object WinSCP.SessionOptions
$options.Protocol = [WinSCP.Protocol]::Sftp
$options.HostName = [string]$cfg.winscp.host
$options.UserName = [string]$cfg.winscp.user
$options.Password = [string]$cfg.winscp.password
$options.SshHostKeyFingerprint = [string]$cfg.winscp.hostKey
$options.Timeout = [TimeSpan]::FromMinutes(2)

$transferOptions = New-Object WinSCP.TransferOptions
$transferOptions.TransferMode = [WinSCP.TransferMode]::Binary
$transferOptions.PreserveTimestamp = $false
$transferOptions.OverwriteMode = [WinSCP.OverwriteMode]::Overwrite

$dirs = @(Get-ChildItem -LiteralPath $localRoot -Directory | Where-Object {
    if ($_.Name -match $animalPattern) { return $true }
    $manifestPath = Join-Path $_.FullName 'collection_manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $false }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        return ([string]$manifest.collection_purpose -eq 'headfixed_fov_qc' -and
            [string]$manifest.data_use_notes -like '*Moved from the legacy QC subfolder*')
    }
    catch { return $false }
} | Sort-Object Name)
$uploaded = 0
$skipped = 0
$failed = 0
$items = New-Object System.Collections.Generic.List[object]
$session = New-Object WinSCP.Session

Write-Log "START candidates=$($dirs.Count) remoteRoot=$remoteRoot"
try {
    $session.Open($options)
    foreach ($dir in $dirs) {
        $manifestPath = Join-Path $dir.FullName 'collection_manifest.json'
        $remoteDir = "$remoteRoot/$($dir.Name)"
        $remoteManifest = "$remoteDir/collection_manifest.json"
        try {
            if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
                throw "local manifest missing"
            }
            $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([string]$manifest.schema_version -ne '2.0') {
                throw "local manifest is not schema 2.0"
            }
            if (-not $session.FileExists($remoteDir)) {
                $skipped++
                $items.Add([pscustomobject]@{ session=$dir.Name; status='SKIP'; note='remote session folder does not exist' })
                Write-Log "SKIP $($dir.Name): remote session folder does not exist"
                continue
            }

            $result = $session.PutFiles($manifestPath, $remoteManifest, $false, $transferOptions)
            $result.Check()
            $remoteInfo = $session.GetFileInfo($remoteManifest)
            $localLength = (Get-Item -LiteralPath $manifestPath).Length
            if ([int64]$remoteInfo.Length -ne [int64]$localLength) {
                throw "remote size mismatch: local=$localLength remote=$($remoteInfo.Length)"
            }
            $uploaded++
            $items.Add([pscustomobject]@{ session=$dir.Name; status='UPLOADED'; note='schema 2.0 manifest synchronized' })
            Write-Log "UPLOADED $($dir.Name) bytes=$localLength"
        }
        catch {
            $failed++
            $items.Add([pscustomobject]@{ session=$dir.Name; status='FAILED'; note=$_.Exception.Message })
            Write-Log "FAILED $($dir.Name): $($_.Exception.Message)"
        }
    }
}
finally {
    $session.Dispose()
}

$summary = [ordered]@{
    run_label = $RunLabel
    completed_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    local_root = $localRoot
    remote_root = $remoteRoot
    candidates = $dirs.Count
    uploaded = $uploaded
    skipped_remote_missing = $skipped
    failed = $failed
    items = @($items)
}
[IO.File]::WriteAllText($summaryPath, ($summary | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
Write-Log "DONE uploaded=$uploaded skipped=$skipped failed=$failed summary=$summaryPath"
if ($failed -gt 0) { exit 1 }
