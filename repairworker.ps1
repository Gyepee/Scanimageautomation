param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$ScanId,

    [Parameter(Mandatory = $true, Position = 1)]
    [string]$CorrectAnimalCode,

    [switch]$Apply,
    [string]$DataRoot = "",
    [string]$BpodRoot = ""
)

$ErrorActionPreference = "Stop"

$worker = Join-Path $PSScriptRoot "workers\RepairWorker\repair_wrong_animal_session.ps1"

# DataRoot and BpodRoot default to the site config inside the worker.
$argsForWorker = @(
    "-NoProfile",
    "-ExecutionPolicy", "Bypass",
    "-File", $worker,
    "-ScanId", $ScanId,
    "-CorrectAnimalCode", $CorrectAnimalCode
)
if ($DataRoot) { $argsForWorker += @("-DataRoot", $DataRoot) }
if ($BpodRoot) { $argsForWorker += @("-BpodRoot", $BpodRoot) }
if ($Apply) {
    $argsForWorker += "-Apply"
}

& powershell.exe @argsForWorker
