function Resolve-CopySourcePath {
    param([string]$PrimaryPath, [string]$FallbackHost = 'MINI2P2AUX')

    if ($PrimaryPath -notmatch '^\\\\172\.21\.241\.(?:4|8)\\(.+)$') {
        return $PrimaryPath
    }
    $fallbackPath = "\\$FallbackHost\$($Matches[1])"
    if (Test-Path -LiteralPath $PrimaryPath -PathType Container -ErrorAction SilentlyContinue) {
        return $PrimaryPath
    }
    return $fallbackPath
}
