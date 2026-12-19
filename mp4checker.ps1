param(
    [switch]$Once,
    [switch]$AlertDiscord
)

$ErrorActionPreference = "Stop"

$worker = Join-Path $PSScriptRoot "workers\TrackingRepairWorker\mp4checker.ps1"
$argsForWorker = @(
    "-NoProfile",
    "-ExecutionPolicy", "Bypass",
    "-File", $worker
)
if ($Once) {
    $argsForWorker += "-Once"
}
if ($AlertDiscord) {
    $argsForWorker += "-AlertDiscord"
}

& powershell.exe @argsForWorker
