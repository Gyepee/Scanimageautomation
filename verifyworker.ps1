param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$ScanId,

    [switch]$UpdateStatus,
    [switch]$AlertDiscord,
    [string]$DataRoot = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($DataRoot)) {
    . (Join-Path $PSScriptRoot "scripts\common\site_config.ps1")
    $DataRoot = [string](Get-ScanImageSiteConfig).dataRoot
}

if (!(Test-Path -LiteralPath $DataRoot -PathType Container)) {
    throw "DataRoot not found: $DataRoot"
}

$matches = @(Get-ChildItem -LiteralPath $DataRoot -Directory -ErrorAction Stop | Where-Object {
    $_.Name -like "*_scan${ScanId}_sess${ScanId}"
})

if ($matches.Count -eq 0) {
    throw "No session folder matched scan id $ScanId under $DataRoot"
}
if ($matches.Count -gt 1) {
    $list = ($matches | Select-Object -ExpandProperty FullName) -join "`n  "
    throw "Multiple session folders matched scan id $ScanId under ${DataRoot}:`n  $list"
}

$verifyScript = Join-Path $PSScriptRoot "scripts\upload\verify_session_folder_for_upload.ps1"
$argsForVerifier = @(
    "-NoProfile",
    "-ExecutionPolicy", "Bypass",
    "-File", $verifyScript,
    "-SessionPath", $matches[0].FullName
)
if ($UpdateStatus) {
    $argsForVerifier += "-UpdateStatus"
}
if ($AlertDiscord) {
    $argsForVerifier += "-AlertDiscord"
}

& powershell.exe @argsForVerifier
