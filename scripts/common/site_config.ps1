# Site-specific values (auxiliary PC address and name, network shares, data
# roots) live only in the local, git-ignored config\copy_sources_config.json.
# Scripts dot-source this file and call Get-ScanImageSiteConfig instead of
# carrying those values as defaults.

$script:SiteConfigDefaultPath = Join-Path $PSScriptRoot "..\..\config\copy_sources_config.json"
$script:SiteConfigCache = $null

function Get-ScanImageSiteConfig {
    param([string]$Path = $script:SiteConfigDefaultPath)

    if ($null -ne $script:SiteConfigCache -and $Path -eq $script:SiteConfigDefaultPath) {
        return $script:SiteConfigCache
    }
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Site config not found: $Path. Copy config\copy_sources_config.template.json to copy_sources_config.json and fill it in."
    }
    $cfg = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    foreach ($key in @("mini2pAuxIp", "mini2pAuxHostName", "trackingPath", "bpodPath", "dataRoot")) {
        if ([string]::IsNullOrWhiteSpace([string]$cfg.$key)) {
            throw "Site config $Path is missing '$key'."
        }
    }
    if ($Path -eq $script:SiteConfigDefaultPath) { $script:SiteConfigCache = $cfg }
    return $cfg
}
