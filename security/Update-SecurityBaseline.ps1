param([switch]$ConfirmedByJisoo)

$ErrorActionPreference = 'Stop'
if (!$ConfirmedByJisoo) { throw 'Baseline updates require Jisoo confirmation and -ConfirmedByJisoo.' }
$repoRoot = Split-Path -Parent $PSScriptRoot
$config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'protected-paths.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$files = [ordered]@{}
foreach ($relative in $config.protectedFiles) {
    $path = Join-Path $repoRoot ([string]$relative)
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Protected file is missing: $relative" }
    $files[[string]$relative] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}
$baseline = [ordered]@{ version = 1; generatedAt = (Get-Date).ToUniversalTime().ToString('o'); files = $files }
$baseline | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'security-baseline.json') -Encoding UTF8
Write-Host 'Security baseline updated. Review the diff and commit it for auditability.'
