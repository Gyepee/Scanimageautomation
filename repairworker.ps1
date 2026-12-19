param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$ScanId,

    [Parameter(Mandatory = $true, Position = 1)]
    [string]$CorrectAnimalCode,

    [switch]$Apply,
    [string]$DataRoot = "F:\Data\jisooj",
    [string]$BpodRoot = "\\MINI2P2AUX\Bpod Local"
)

$ErrorActionPreference = "Stop"

$worker = Join-Path $PSScriptRoot "workers\RepairWorker\repair_wrong_animal_session.ps1"

$argsForWorker = @(
    "-NoProfile",
    "-ExecutionPolicy", "Bypass",
    "-File", $worker,
    "-ScanId", $ScanId,
    "-CorrectAnimalCode", $CorrectAnimalCode,
    "-DataRoot", $DataRoot,
    "-BpodRoot", $BpodRoot
)
if ($Apply) {
    $argsForWorker += "-Apply"
}

& powershell.exe @argsForWorker
