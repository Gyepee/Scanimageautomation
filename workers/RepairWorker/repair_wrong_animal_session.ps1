param(
    [string]$ScanId,

    [string]$SessionPath,

    [Parameter(Mandatory = $true)]
    [string]$CorrectAnimalCode,

    [string]$DataRoot = "",
    [string]$BpodRoot = "",
    [double]$MaxBpodImagingDiffMin = 3.0,
    [string]$Reason = "ScanImage basename/animal label was incorrect during acquisition.",
    [switch]$Apply
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($DataRoot) -or [string]::IsNullOrWhiteSpace($BpodRoot)) {
    . (Join-Path $PSScriptRoot "..\..\scripts\network\resolve_copy_source_path.ps1")
    $site = Get-ScanImageSiteConfig
    if ([string]::IsNullOrWhiteSpace($DataRoot)) { $DataRoot = [string]$site.dataRoot }
    if ([string]::IsNullOrWhiteSpace($BpodRoot)) { $BpodRoot = Resolve-CopySourcePath -PrimaryPath ([string]$site.bpodPath) }
}

function Write-Step {
    param([string]$Message)
    Write-Host ("[{0}] {1}" -f $(if ($Apply) { "APPLY" } else { "PLAN" }), $Message)
}

function Get-AnimalCode {
    param([string]$Text)
    $m = [regex]::Match($Text, "ROS-\d{4}")
    if ($m.Success) { return $m.Value }
    return ""
}

function Get-ScanId {
    param([string]$Text)
    $m = [regex]::Match($Text, "scan([A-Za-z0-9]+)_sess")
    if ($m.Success) { return $m.Groups[1].Value }
    $m = [regex]::Match($Text, "scan([A-Za-z0-9]+)")
    if ($m.Success) { return $m.Groups[1].Value }
    return ""
}

function Resolve-SessionPath {
    param(
        [string]$ExplicitSessionPath,
        [string]$DataRoot,
        [string]$ScanId
    )

    if (![string]::IsNullOrWhiteSpace($ExplicitSessionPath)) {
        return $ExplicitSessionPath
    }

    if ([string]::IsNullOrWhiteSpace($ScanId)) {
        throw "Provide either -SessionPath or -ScanId."
    }
    if (!(Test-Path -LiteralPath $DataRoot -PathType Container)) {
        throw "DataRoot not found: $DataRoot"
    }

    $matches = @(Get-ChildItem -LiteralPath $DataRoot -Directory -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like "*_scan${ScanId}_sess${ScanId}"
    })
    if ($matches.Count -eq 0) {
        throw "No session folder matched scan id $ScanId under $DataRoot"
    }
    if ($matches.Count -gt 1) {
        $list = ($matches | Select-Object -ExpandProperty FullName) -join "`n  "
        throw "Multiple session folders matched scan id $ScanId under ${DataRoot}:`n  $list`nUse -SessionPath to choose one explicitly."
    }

    return $matches[0].FullName
}

function Normalize-AnimalCode {
    param([string]$AnimalCode)

    if ($AnimalCode -match "^\d{4}$") {
        return "ROS-$AnimalCode"
    }
    return $AnimalCode
}

function Get-ImagingReference {
    param([string]$Root)

    $files = @(Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like "*.tif" -or $_.Name -like "*.h5"
    })
    if ($files.Count -eq 0) { return $null }
    return ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
}

function Find-BpodAnimalFolder {
    param(
        [string]$Root,
        [string]$AnimalCode
    )

    if (!(Test-Path -LiteralPath $Root -PathType Container)) {
        throw "BPod root not accessible: $Root"
    }

    $dirs = @(Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match "ROS-\d{4}" -and $Matches[0] -eq $AnimalCode
    })
    if ($dirs.Count -eq 0) {
        throw "No BPod animal folder matched $AnimalCode under $Root"
    }

    return ($dirs | Sort-Object @{ Expression = {
        if ($_.Name -eq $AnimalCode) { 0 }
        elseif ($_.Name -like "*_$AnimalCode") { 1 }
        else { 2 }
    }}, Name | Select-Object -First 1)
}

function Select-BpodMat {
    param(
        [string]$AnimalFolder,
        [System.IO.FileInfo]$ImagingReference,
        [double]$MaxDiffMin
    )

    $sessionDirs = @(Get-ChildItem -LiteralPath $AnimalFolder -Recurse -Directory -Filter "Session Data" -ErrorAction SilentlyContinue)
    $mats = @()
    foreach ($dir in $sessionDirs) {
        $mats += @(Get-ChildItem -LiteralPath $dir.FullName -File -Filter "*.mat" -ErrorAction SilentlyContinue)
    }
    if ($mats.Count -eq 0) {
        throw "No BPod .mat files found under $AnimalFolder"
    }

    $sameDay = @($mats | Where-Object { $_.LastWriteTime.Date -eq $ImagingReference.LastWriteTime.Date })
    if ($sameDay.Count -eq 0) {
        $latest = $mats | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        throw "BPod .mat files exist but none on imaging date $($ImagingReference.LastWriteTime.ToString('yyyy-MM-dd')); latest is $($latest.FullName)"
    }

    $best = $sameDay |
        Sort-Object @{ Expression = { [math]::Abs(($_.LastWriteTime - $ImagingReference.LastWriteTime).TotalMinutes) } } |
        Select-Object -First 1

    $diff = [math]::Abs(($best.LastWriteTime - $ImagingReference.LastWriteTime).TotalMinutes)
    if ($diff -gt $MaxDiffMin) {
        throw ("Closest BPod .mat is {0:n1} min from imaging reference, limit {1:n1} min: {2}" -f $diff, $MaxDiffMin, $best.FullName)
    }

    return [pscustomobject]@{ File = $best; DiffMin = $diff }
}

function Get-BpodCompanion {
    param(
        [System.IO.FileInfo]$MatFile,
        [string]$Extension
    )

    $base = [System.IO.Path]::GetFileNameWithoutExtension($MatFile.Name)
    $matches = @(Get-ChildItem -LiteralPath $MatFile.DirectoryName -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like "$base*SessionSummary.$Extension"
    })
    if ($matches.Count -eq 0) { return $null }
    return ($matches | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
}

function Copy-WithScanPrefix {
    param(
        [System.IO.FileInfo]$File,
        [string]$ScanId,
        [string]$Dest
    )

    $target = Join-Path $Dest ("scan{0}_{1}" -f $ScanId, $File.Name)
    if ($Apply) {
        Copy-Item -LiteralPath $File.FullName -Destination $target -Force
    }
    Write-Step "Copy $($File.FullName) -> $target"
    return $target
}

function Write-CorrectionRecord {
    param(
        [string]$Path,
        [string]$OriginalAnimalCode,
        [string]$CorrectedAnimalCode,
        [string]$OriginalSessionPath,
        [string]$CorrectedSessionPath,
        [string]$ScanId,
        [string]$Reason
    )

    $target = Join-Path $Path "session_identity_correction.json"
    $obj = [ordered]@{
        correction_type = "wrong_scanimage_animal_basename"
        original_animal_code = $OriginalAnimalCode
        corrected_animal_code = $CorrectedAnimalCode
        original_session_path = $OriginalSessionPath
        corrected_session_path = $CorrectedSessionPath
        scan_id = $ScanId
        reason = $Reason
        note = "Folder and file names were corrected for upload, but raw ScanImage H5/TIFF metadata may still contain the original basename."
        corrected_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    }

    Write-Step "Write correction record $target"
    if ($Apply) {
        $obj | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $target -Encoding UTF8
    }
}

$SessionPath = Resolve-SessionPath -ExplicitSessionPath $SessionPath -DataRoot $DataRoot -ScanId $ScanId
$CorrectAnimalCode = Normalize-AnimalCode $CorrectAnimalCode

if (!(Test-Path -LiteralPath $SessionPath -PathType Container)) {
    throw "Session folder not found: $SessionPath"
}

if ($CorrectAnimalCode -notmatch "^ROS-\d{4}$") {
    throw "CorrectAnimalCode must look like ROS-####"
}

$sessionDir = Get-Item -LiteralPath $SessionPath
$currentAnimalCode = Get-AnimalCode $sessionDir.Name
$scanId = Get-ScanId $sessionDir.Name
if ([string]::IsNullOrWhiteSpace($currentAnimalCode)) {
    throw "Could not parse current animal code from session folder name: $($sessionDir.Name)"
}
if ([string]::IsNullOrWhiteSpace($scanId)) {
    throw "Could not parse scan id from session folder name: $($sessionDir.Name)"
}

$targetName = $sessionDir.Name -replace [regex]::Escape($currentAnimalCode), $CorrectAnimalCode
$targetPath = Join-Path $sessionDir.Parent.FullName $targetName

Write-Step "Current folder animal code: $currentAnimalCode"
Write-Step "Correct animal code       : $CorrectAnimalCode"
Write-Step "Scan id                   : $scanId"

if ($targetPath -ne $sessionDir.FullName) {
    if (Test-Path -LiteralPath $targetPath -PathType Container) {
        throw "Target session folder already exists: $targetPath"
    }
    Write-Step "Rename folder $($sessionDir.FullName) -> $targetPath"
    if ($Apply) {
        Rename-Item -LiteralPath $sessionDir.FullName -NewName $targetName
        $sessionDir = Get-Item -LiteralPath $targetPath
    }
}

$workPath = if ($Apply) { $targetPath } else { $sessionDir.FullName }
$copyDestPath = if ($targetPath -ne $sessionDir.FullName) { $targetPath } else { $workPath }
$imagingRef = Get-ImagingReference -Root $workPath
if ($null -eq $imagingRef) {
    throw "No imaging reference (*.tif/*.h5) found in $workPath"
}

Write-Step "Imaging reference: $($imagingRef.Name) at $($imagingRef.LastWriteTime)"

$imagingFilesToRename = @(Get-ChildItem -LiteralPath $workPath -File -ErrorAction SilentlyContinue | Where-Object {
    ($_.Name -like "*$currentAnimalCode*") -and ($_.Name -like "*.tif" -or $_.Name -like "*.h5")
})
foreach ($file in $imagingFilesToRename) {
    $newName = $file.Name -replace [regex]::Escape($currentAnimalCode), $CorrectAnimalCode
    if ($newName -ne $file.Name) {
        Write-Step "Rename file $($file.Name) -> $newName"
        if ($Apply) {
            Rename-Item -LiteralPath $file.FullName -NewName $newName -Force
        }
    }
}

$wrongAnimalExternalFiles = @()
if ($currentAnimalCode -ne $CorrectAnimalCode) {
    $wrongAnimalExternalFiles = @(Get-ChildItem -LiteralPath $workPath -File -ErrorAction SilentlyContinue | Where-Object {
        ($_.Name -like "*$currentAnimalCode*") -and
        ($_.Extension -match '^\.(mat|m|csv|txt)$') -and
        ($_.Name -notlike "*timestamps*")
    })
}
if ($wrongAnimalExternalFiles.Count -gt 0) {
    $backupDir = Join-Path $workPath ("wrong_animal_files_removed_{0}" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
    Write-Step "Move existing wrong-animal external files to $backupDir"
    if ($Apply) {
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    }
    foreach ($file in $wrongAnimalExternalFiles) {
        Write-Step "Move $($file.Name) -> $backupDir"
        if ($Apply) {
            Move-Item -LiteralPath $file.FullName -Destination (Join-Path $backupDir $file.Name) -Force
        }
    }
}

if ($Apply) {
    $imagingRef = Get-ImagingReference -Root $workPath
}

$bpodAnimalFolder = Find-BpodAnimalFolder -Root $BpodRoot -AnimalCode $CorrectAnimalCode
Write-Step "BPod animal folder: $($bpodAnimalFolder.FullName)"

$bpodMat = Select-BpodMat -AnimalFolder $bpodAnimalFolder.FullName -ImagingReference $imagingRef -MaxDiffMin $MaxBpodImagingDiffMin
Write-Step ("Selected BPod .mat: {0} (|dt|={1:n1} min)" -f $bpodMat.File.FullName, $bpodMat.DiffMin)

$bpodTxt = Get-BpodCompanion -MatFile $bpodMat.File -Extension "txt"
$bpodCsv = Get-BpodCompanion -MatFile $bpodMat.File -Extension "csv"
if ($null -eq $bpodTxt) { throw "No BPod SessionSummary .txt companion found for $($bpodMat.File.Name)" }
if ($null -eq $bpodCsv) { throw "No BPod SessionSummary .csv companion found for $($bpodMat.File.Name)" }

Copy-WithScanPrefix -File $bpodMat.File -ScanId $scanId -Dest $copyDestPath | Out-Null
Copy-WithScanPrefix -File $bpodTxt -ScanId $scanId -Dest $copyDestPath | Out-Null
Copy-WithScanPrefix -File $bpodCsv -ScanId $scanId -Dest $copyDestPath | Out-Null

$protocol = @(Get-ChildItem -LiteralPath $bpodMat.File.DirectoryName -File -Filter "*.m" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    Select-Object -First 1)
if ($protocol.Count -gt 0) {
    Copy-WithScanPrefix -File $protocol[0] -ScanId $scanId -Dest $copyDestPath | Out-Null
} else {
    Write-Step "No BPod protocol backup found to copy."
}

Write-CorrectionRecord -Path $copyDestPath `
    -OriginalAnimalCode $currentAnimalCode `
    -CorrectedAnimalCode $CorrectAnimalCode `
    -OriginalSessionPath $SessionPath `
    -CorrectedSessionPath $copyDestPath `
    -ScanId $scanId `
    -Reason $Reason

$verifyScript = Join-Path $PSScriptRoot "..\..\scripts\upload\verify_session_folder_for_upload.ps1"
if ($Apply) {
    Write-Step "Rewriting external_copy_status.json through verifier."
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verifyScript -SessionPath $workPath -UpdateStatus
} else {
    Write-Step "Dry run only. Re-run with -Apply to rename/copy files and rewrite external_copy_status.json."
}
