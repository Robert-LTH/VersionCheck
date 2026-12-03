function Get-GHReleaseMetadata {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9-]*\z')][string]$Owner,
        [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9_.-]+\z')][string]$Repository,
        [hashtable]$Cache
    )
    if ($Repository -in '.', '..') { throw 'A GitHub repository name cannot be a relative path.' }
    $Key = "$Owner/$Repository"
    if ($null -ne $Cache -and $Cache.ContainsKey($Key)) { return $Cache[$Key] }

    $Headers = @{ 'User-Agent' = 'VersionCheck'; 'Accept' = 'application/vnd.github+json' }
    $Release = Invoke-RestMethod -ErrorAction Stop -Method Get -UseBasicParsing -Uri "https://api.github.com/repos/$Key/releases/latest" -Headers $Headers -TimeoutSec 30
    if ([string]::IsNullOrWhiteSpace($Release.tag_name)) { throw "GitHub did not return a release tag for '$Key'." }
    if ($null -ne $Cache) { $Cache[$Key] = $Release }
    return $Release
}

function Get-GHReleaseAsset {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Owner,
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$Filter,
        [hashtable]$Cache
    )
    $Release = Get-GHReleaseMetadata -Owner $Owner -Repository $Repository -Cache $Cache
    $AssetFilter = [regex]::new($Filter, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromSeconds(2))
    $Assets = @($Release.assets | Where-Object { $AssetFilter.IsMatch([string]$_.name) })
    if ($Assets.Count -ne 1) {
        throw "Expected one GitHub asset in '$Owner/$Repository' release '$($Release.tag_name)' matching '$Filter'; found $($Assets.Count)."
    }
    $Asset = $Assets[0]
    $Uri = $null
    if (-not [uri]::TryCreate($Asset.browser_download_url, [UriKind]::Absolute, [ref]$Uri) -or $Uri.Scheme -ne 'https' -or -not $Uri.Host) {
        throw "GitHub release asset '$($Asset.name)' is missing a valid HTTPS download URL."
    }
    $Sha256 = $null
    if ($Asset.digest -match '^sha256:') {
        if ($Asset.digest -notmatch '\Asha256:([a-fA-F0-9]{64})\z') {
            throw "GitHub returned an invalid SHA-256 digest for asset '$($Asset.name)'."
        }
        $Sha256 = $Matches[1]
    }
    [pscustomobject]@{
        Version = [string]$Release.tag_name
        Name    = [string]$Asset.name
        Uri     = $Uri.AbsoluteUri
        Sha256  = $Sha256
    }
}

# Keep the original URL-derived version behavior for existing callers.
function Global:Get-GHLatestRelease {
    param([string]$Owner, [string]$Repository, [string]$Filter, [switch]$DownloadUri)
    $Asset = Get-GHReleaseAsset -Owner $Owner -Repository $Repository -Filter $Filter
    if ($DownloadUri) { $Asset.Uri }
    else { $Asset.Uri | Get-FirstRegexGroupValue -Pattern '([0-9\.]{2,})' }
}

function Get-GHVersionFromRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Xml.XmlElement]$VersionConfig,
        [System.Xml.XmlElement[]]$DownloadConfig,
        [hashtable]$Cache
    )
    $Owner = [string]$VersionConfig.owner
    $Repository = [string]$VersionConfig.repository
    if (-not $Owner -and -not $Repository) {
        $Download = $DownloadConfig | Where-Object { $_.GetAttribute('type') -eq 'github' } | Select-Object -First 1
        if ($Download) {
            $Owner = [string]$Download.owner
            $Repository = [string]$Download.repository
        }
    }
    if (-not $Owner -or -not $Repository) {
        throw 'GitHub version discovery needs owner and repository on <unknown> or a GitHub <download> entry.'
    }

    $Release = Get-GHReleaseMetadata -Owner $Owner -Repository $Repository -Cache $Cache
    $VersionText = $Release.tag_name -replace '^v(?=[0-9])', ''
    if ($VersionConfig.tagPattern) {
        $Pattern = [string]$VersionConfig.tagPattern
        $TagMatch = [regex]::Match($Release.tag_name, $Pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant, [TimeSpan]::FromSeconds(2))
        if (-not $TagMatch.Success -or $TagMatch.Groups.Count -ne 2) {
            throw "GitHub release '$($Release.tag_name)' did not match a tagPattern with exactly one capture group."
        }
        $VersionText = $TagMatch.Groups[1].Value
    }
    if ($VersionText -match '\A[0-9]+\z') { $VersionText += '.0' }

    $Version = $null
    if ($VersionText -notmatch '\A[0-9]+(?:\.[0-9]+){1,3}\z' -or -not [version]::TryParse($VersionText, [ref]$Version)) {
        throw "GitHub release tag '$($Release.tag_name)' cannot be compared as a numeric version; configure tagPattern."
    }
    [pscustomobject]@{
        Object = $Version
        String = $VersionText
        Ignored = $VersionText -in $VersionConfig.ignoreversion
    }
}
