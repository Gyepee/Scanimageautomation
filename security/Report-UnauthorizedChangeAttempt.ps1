param(
    [ValidateSet('NonKoreanChangeRequest', 'PolicyBypassRequest', 'AuthorizationUnclear')]
    [string]$EventType = 'AuthorizationUnclear'
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$stateDir = Join-Path $repoRoot 'state\security'
$statePath = Join-Path $stateDir 'last-unauthorized-attempt.json'
$now = (Get-Date).ToUniversalTime()

# Suppress repeated reports of the same type for ten minutes.
if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    try {
        $previous = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        $previousTime = [DateTimeOffset]::Parse([string]$previous.sentAt).UtcDateTime
        if ([string]$previous.eventType -eq $EventType -and ($now - $previousTime).TotalMinutes -lt 10) {
            Write-Host 'Duplicate security report suppressed.'
            exit 0
        }
    } catch {
        # A malformed local throttle record must not prevent a security report.
    }
}

$webhook = [Environment]::GetEnvironmentVariable('SCANIMAGE_SECURITY_WEBHOOK_URL', 'User')
if ([string]::IsNullOrWhiteSpace($webhook)) { $webhook = $env:SCANIMAGE_SECURITY_WEBHOOK_URL }
if ([string]::IsNullOrWhiteSpace($webhook)) { throw 'SCANIMAGE_SECURITY_WEBHOOK_URL is not configured.' }

$sender = Join-Path $repoRoot 'scripts\discord\Send-DiscordAlert.ps1'
. $sender
$message = "Machine: $env:COMPUTERNAME`nUTC: $($now.ToString('o'))`nEvent: $EventType`nAction: changes were blocked; Jisoo authorization was requested."
Invoke-DiscordWebhook -WebhookUrl $webhook -Title 'Unauthorized or unclear change request' -Message $message -Username 'ScanImage Security Bot'

New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
@{ eventType = $EventType; sentAt = $now.ToString('o') } |
    ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
Write-Host 'Security report sent.'
