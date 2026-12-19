param([switch]$NoAlert)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$baselinePath = Join-Path $PSScriptRoot 'security-baseline.json'
$stateDir = Join-Path $repoRoot 'state\security'
$statePath = Join-Path $stateDir 'last-alert.sha256'

if (!(Test-Path -LiteralPath $baselinePath -PathType Leaf)) { throw "Security baseline is missing: $baselinePath" }
$baseline = Get-Content -LiteralPath $baselinePath -Raw -Encoding UTF8 | ConvertFrom-Json
$problems = [System.Collections.Generic.List[string]]::new()
foreach ($entry in $baseline.files.PSObject.Properties) {
    $path = Join-Path $repoRoot $entry.Name
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) {
        $problems.Add("MISSING: $($entry.Name)")
        continue
    }
    $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne [string]$entry.Value) { $problems.Add("CHANGED: $($entry.Name)") }
}

if ($problems.Count -eq 0) {
    Write-Host 'Security constitution integrity check passed.'
    exit 0
}

$message = "[$env:COMPUTERNAME] ScanImage security constitution integrity alert`n" + ($problems -join "`n")
$fingerprintBytes = [Text.Encoding]::UTF8.GetBytes($message)
$sha256 = [Security.Cryptography.SHA256]::Create()
try {
    $fingerprint = ([BitConverter]::ToString($sha256.ComputeHash($fingerprintBytes)) -replace '-', '').ToLowerInvariant()
} finally {
    $sha256.Dispose()
}
$previous = if (Test-Path -LiteralPath $statePath) { (Get-Content -LiteralPath $statePath -Raw).Trim() } else { '' }

if (!$NoAlert -and $fingerprint -ne $previous) {
    $webhook = [Environment]::GetEnvironmentVariable('SCANIMAGE_SECURITY_WEBHOOK_URL', 'User')
    if ([string]::IsNullOrWhiteSpace($webhook)) { $webhook = $env:SCANIMAGE_SECURITY_WEBHOOK_URL }
    if (![string]::IsNullOrWhiteSpace($webhook)) {
        $sender = Join-Path $repoRoot 'scripts\discord\Send-DiscordAlert.ps1'
        . $sender
        Invoke-DiscordWebhook -WebhookUrl $webhook -Title 'Security constitution tamper detected' -Message $message -Username 'ScanImage Security Bot'
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
        Set-Content -LiteralPath $statePath -Value $fingerprint -Encoding ascii
    } else {
        Write-Warning 'SCANIMAGE_SECURITY_WEBHOOK_URL is not configured; alert was not sent.'
    }
}

$problems | ForEach-Object { Write-Error $_ -ErrorAction Continue }
exit 2
