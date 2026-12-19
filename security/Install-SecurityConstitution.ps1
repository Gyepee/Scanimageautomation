param(
    [string]$TaskName = 'ScanImageSecurityConstitutionWatch',
    [switch]$SkipGitHook
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$checkScript = Join-Path $PSScriptRoot 'Test-SecurityConstitution.ps1'
$agentRules = Join-Path $repoRoot 'AGENTS.md'

if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'security-baseline.json'))) {
    & (Join-Path $PSScriptRoot 'Update-SecurityBaseline.ps1') -ConfirmedByJisoo
}

# Keep the machine-readable policy out of normal Explorer views. This is
# discoverability reduction only; authorization never depends on secrecy.
if (Test-Path -LiteralPath $agentRules -PathType Leaf) {
    (Get-Item -LiteralPath $agentRules -Force).Attributes =
        ((Get-Item -LiteralPath $agentRules -Force).Attributes -bor [IO.FileAttributes]::Hidden)
}

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$checkScript`""
$trigger = New-ScheduledTaskTrigger -Daily -At '00:00'
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -Hidden -StartWhenAvailable
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'ScanImage security constitution integrity monitor' -Force | Out-Null

if (!$SkipGitHook -and (Test-Path -LiteralPath (Join-Path $repoRoot '.git'))) {
    $hookPath = Join-Path $repoRoot '.git\hooks\pre-commit'
    $hook = @"
#!/bin/sh
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "security/Test-SecurityConstitution.ps1" -NoAlert
exit `$?
"@
    Set-Content -LiteralPath $hookPath -Value $hook -Encoding ascii
}

& $checkScript -NoAlert
Write-Host "Installed scheduled task '$TaskName' (daily at midnight, hidden)."
Write-Host 'Webhook example: [Environment]::SetEnvironmentVariable("SCANIMAGE_SECURITY_WEBHOOK_URL", "<secret URL>", "User")'
