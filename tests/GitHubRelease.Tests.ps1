$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Invoke-VersionCheck.ps1"

function Assert-Test($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Throws([scriptblock]$Action, [string]$Expected) {
    try { & $Action | Out-Null }
    catch {
        if ($_.Exception.Message -like "*$Expected*") { return }
        throw
    }
    throw "Expected an exception mentioning '$Expected'."
}

function Write-LogEntry { param($Component, $FileName, $Severity, $Value) }
function Get-AppVersion {
    param($AppXmlInfo, $Format, $Path, [switch]$IncludeIgnored)
    if ($Path) { return [pscustomobject]@{ Object = [version]'1.0'; String = '1.0' } }
    $script:LegacyLookups++
    if ($IncludeIgnored -and $AppXmlInfo.ignoreversion -eq '7.2') {
        return [pscustomobject]@{ Object = $null; String = '7.2'; Ignored = $true }
    }
    [pscustomobject]@{ Object = [version]'7.2'; String = '7.2' }
}

function Invoke-RestMethod {
    param($Method, [switch]$UseBasicParsing, $Uri, $Headers, $TimeoutSec)
    $script:ApiCalls++
    if ($Uri -notlike 'https://api.github.com/repos/*/releases/latest') { throw "Unexpected URL: $Uri" }
    return $script:Release
}

$Global:VersionErrors = @()
$script:ApiCalls = 0
$script:LegacyLookups = 0
$script:Release = [pscustomobject]@{
    tag_name = 'v02.3.4'
    assets = @(
        [pscustomobject]@{ name = 'app-x64.msi'; browser_download_url = 'https://github.com/acme/app/releases/download/v02.3.4/app-x64.msi'; digest = "sha256:$('a' * 64)" }
        [pscustomobject]@{ name = 'app-x86.msi'; browser_download_url = 'https://github.com/acme/app/releases/download/v02.3.4/app-x86.msi'; digest = $null }
    )
}
$App = [pscustomobject]@{
    Name = 'Sample'
    Path = 'unused'
    XML = [xml]@'
<application>
  <version><unknown type="github"/><known/></version>
  <download type="github"><owner>acme</owner><repository>app</repository><filter>x64\.msi$</filter></download>
  <download type="github"><owner>acme</owner><repository>app</repository><filter>x86\.msi$</filter></download>
</application>
'@
}

$Result = Invoke-VersionCheck -InputObject $App
Assert-Test ($Result.UnknownVersion.String -eq '02.3.4') 'Preserve leading zeroes while parsing GitHub tag.'
Assert-Test ($Result.UnknownVersion.Object -eq [version]'2.3.4') 'Return a numeric comparable version.'
Assert-Test ($script:LegacyLookups -eq 0) 'GitHub discovery must not also scrape the legacy version.'
$X64 = Get-GHReleaseAsset -Owner ACME -Repository APP -Filter 'x64\.msi$' -Cache $Result.GitHubReleaseCache
$X86 = Get-GHReleaseAsset -Owner acme -Repository app -Filter 'x86\.msi$' -Cache $Result.GitHubReleaseCache
Assert-Test ($X64.Sha256 -ceq ('a' * 64)) 'Read a publisher-provided SHA-256.'
Assert-Test ($X64.Uri.EndsWith('/app-x64.msi')) 'Return the selected HTTPS URL.'
Assert-Test ($null -eq $X86.Sha256) 'Missing SHA-256 remains optional.'
Assert-Test ($script:ApiCalls -eq 1) 'Share one release snapshot across version discovery and all its downloads.'
$CachedRelease = $script:Release
$script:Release = [pscustomobject]@{ tag_name = 'v3.0.0'; assets = @() }
$FromPreviousRelease = Get-GHReleaseAsset -Owner acme -Repository app -Filter 'x86\.msi$' -Cache $Result.GitHubReleaseCache
Assert-Test ($script:ApiCalls -eq 1 -and $FromPreviousRelease.Version -eq 'v02.3.4') 'Do not change release between discovery and download.'
$script:Release = $CachedRelease

Assert-Throws { Get-GHReleaseAsset -Owner acme -Repository app -Filter '\.msi$' -Cache $Result.GitHubReleaseCache } 'found 2'
Assert-Throws { Get-GHReleaseAsset -Owner acme -Repository app -Filter 'missing$' -Cache $Result.GitHubReleaseCache } 'found 0'
$script:Release.assets[0].digest = 'sha256:invalid'
Assert-Throws { Get-GHReleaseAsset -Owner acme -Repository app -Filter 'x64' -Cache $Result.GitHubReleaseCache } 'invalid SHA-256'
$script:Release.assets[0].browser_download_url = 'http://example.test/installer.msi'
Assert-Throws { Get-GHReleaseAsset -Owner acme -Repository app -Filter 'x64' -Cache $Result.GitHubReleaseCache } 'valid HTTPS download'

$script:Release.tag_name = 'release-2.4.0-windows'
$Config = $App.XML.application.version.unknown
$Pattern = $App.XML.CreateElement('tagPattern')
$Pattern.InnerText = '^release-([0-9.]+)-windows$'
$null = $Config.AppendChild($Pattern)
$Ignore = $App.XML.CreateElement('ignoreversion')
$Ignore.InnerText = '2.4.0'
$null = $Config.AppendChild($Ignore)
$Result = $App | Invoke-VersionCheck
Assert-Test ($Result.UnknownVersion.String -eq '2.4.0' -and $Result.VersionStatus -eq 'Ignored') 'Support extracting and ignoring a custom GitHub tag version.'

$null = $Config.RemoveChild($Pattern)
$Result = $App | Invoke-VersionCheck
Assert-Test ($Result.DiscoveryError -like '*configure tagPattern*') 'Unsupported GitHub versions must report a useful error.'

$Config.RemoveAttribute('type')
$Result = $App | Invoke-VersionCheck
Assert-Test ($Result.UnknownVersion.String -eq '7.2' -and $script:LegacyLookups -eq 1) 'Legacy application definitions retain their version strategy.'
$Ignore.InnerText = '7.2'
$Result = Invoke-VersionCheck -InputObject $App
Assert-Test ($Result.VersionStatus -eq 'Ignored' -and -not $Result.DiscoveryError) 'Legacy ignored versions receive an explicit status.'
# Verify the real legacy parser preserves its original default for direct callers.
. "$PSScriptRoot/../Get-AppVersion.ps1"
function Invoke-FindInWebContent { param($AppXmlInfo) '7.2' }
$LegacyConfig = ([xml]'<unknown><ignoreversion>7.2</ignoreversion></unknown>').DocumentElement
Assert-Test ($null -eq (Get-AppVersion -AppXmlInfo $LegacyConfig)) 'Direct legacy callers still get no ignored result.'
$Ignored = Get-AppVersion -AppXmlInfo $LegacyConfig -IncludeIgnored
Assert-Test ($Ignored.Ignored -and $Ignored.String -eq '7.2') 'The legacy parser exposes an ignored result only when requested.'
Write-Output 'GitHub release tests passed.'
