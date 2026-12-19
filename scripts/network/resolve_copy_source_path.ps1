. (Join-Path $PSScriptRoot "..\common\site_config.ps1")

# Returns PrimaryPath when it is reachable or is not on the auxiliary PC.
# A share addressed by one of the auxiliary PC's IPs (current or legacy, from
# the site config) falls back to the same share by host name when the IP path
# is unreachable.
function Resolve-CopySourcePath {
    param([string]$PrimaryPath, [string]$FallbackHost = "")

    $site = Get-ScanImageSiteConfig
    if ([string]::IsNullOrWhiteSpace($FallbackHost)) { $FallbackHost = [string]$site.mini2pAuxHostName }
    $auxIps = @([string]$site.mini2pAuxIp) + @($site.mini2pAuxLegacyIps | Where-Object { $_ } | ForEach-Object { [string]$_ })

    if ($PrimaryPath -notmatch '^\\\\([^\\]+)\\(.+)$') {
        return $PrimaryPath
    }
    if ($Matches[1] -notin $auxIps) {
        return $PrimaryPath
    }
    $fallbackPath = "\\$FallbackHost\$($Matches[2])"
    # Test-Path raises IOException for an unreachable share even with
    # SilentlyContinue; treat any error as unreachable.
    $reachable = try { Test-Path -LiteralPath $PrimaryPath -PathType Container -ErrorAction Stop } catch { $false }
    if ($reachable) {
        return $PrimaryPath
    }
    return $fallbackPath
}
