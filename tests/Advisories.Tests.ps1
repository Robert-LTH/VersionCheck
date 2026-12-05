$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../Get-VersionCheckAdvisories.ps1')
$script:Json = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures/advisories/curl-ranges.json') -Raw
$script:Fetches = 0
function Read-CurlAdvisoryFeed {
    $script:Fetches++
    if ($script:Fail) { throw 'Synthetic failure with example secret.' }
    $script:Json
}
function Assert-Equal($Actual, $Expected, $Reason) {
    if ($Actual -cne $Expected) { throw "$Reason (expected '$Expected', got '$Actual')." }
}
$Curl = [xml]'<application><advisory provider="curl" product="curl/curl"/></application>'
$Lib = [xml]'<application><advisory provider="curl" product="curl/libcurl"/></application>'
$Wrong = [xml]'<application name="curl"><advisory provider="curl" product="curl/curl-impersonate"/></application>'
$Unmapped = [xml]'<application name="curl"/>'
$Ambiguous = [xml]'<application><advisory provider="curl" product="curl/curl"/><advisory provider="curl" product="curl/libcurl"/></application>'
$Cache = @{}
Assert-Equal (Get-VersionCheckAdvisories $Wrong 8.3.0 8.4.0 $Cache).Diagnostic 'UnsupportedMapping' 'Similar names must not match'
Assert-Equal (Get-VersionCheckAdvisories $Unmapped 8.3.0 8.4.0 $Cache).Diagnostic 'UnmappedProduct' 'Absent mapping must stay unknown'
Assert-Equal (Get-VersionCheckAdvisories $Ambiguous 8.3.0 8.4.0 $Cache).Diagnostic 'AmbiguousMapping' 'Duplicate mappings are ambiguous'
Assert-Equal $script:Fetches 0 'Unmapped products must not make requests'
$Result = Get-VersionCheckAdvisories $Curl 8.3.0 8.4.0 $Cache
$Finding = $Result.Findings | Where-Object Cve -ceq 'CVE-2023-38545'
Assert-Equal $Result.KnownStatus 'Affected' 'Known upstream version should be affected'
Assert-Equal $Result.CandidateStatus 'NoMatchingAdvisory' 'No match is not a safety assertion'
Assert-Equal $Finding.CandidateStatus 'FixedAccordingToSource' 'Vendor fixed boundary is excluded'
Assert-Equal $Finding.FixedVersions[0] '8.4.0' 'Explicit vendor fix version'
Assert-Equal $Finding.SourceModifiedUtc '2023-10-11T08:00:00.0000000Z' 'Do not shift source timestamps'
Assert-Equal $Finding.AdvisoryUrl 'https://curl.se/docs/CVE-2023-38545.html' 'Link only to the vendor advisory'
$Regression = Get-VersionCheckAdvisories $Curl 8.3.0 8.5.2 $Cache
Assert-Equal ($Regression.Findings | Where-Object Cve -eq 'CVE-2099-90001').CandidateStatus 'Affected' 'Inclusive boundary in second affected interval'
Assert-Equal (Get-VersionCheckAdvisories $Curl 7.68.0 7.69.0 $Cache).KnownStatus 'NoMatchingAdvisory' 'Before introduction'
Assert-Equal (Get-VersionCheckAdvisories $Curl 7.68.0 7.69.0 $Cache).CandidateStatus 'Affected' 'Introduction is inclusive'
Assert-Equal (Get-VersionCheckAdvisories $Lib 8.3.0 8.5.2 $Cache).Findings.Count 1 'Libcurl does not inherit tool-only advisories'
$Suffix = Get-VersionCheckAdvisories $Curl '8.3.0-vendor' 8.4.0 $Cache
Assert-Equal $Suffix.KnownStatus 'Unknown' 'Do not normalize downstream suffixes'
Assert-Equal $Suffix.Coverage 'Partial' 'Report the usable side separately'
Assert-Equal $script:Fetches 1 'Share the feed between both versions and across apps during a run'
$script:Fail = $true
$FailureCache = @{}
$Failure = Get-VersionCheckAdvisories $Curl 8.3.0 8.4.0 $FailureCache
Assert-Equal $Failure.CandidateStatus 'Unknown' 'Fetch failure is not safe'
Assert-Equal $Failure.Diagnostic 'ProviderUnavailableOrInvalid' 'Provider errors have stable diagnostic'
Assert-Equal (($Failure | ConvertTo-Json) -match 'example secret') $false 'Never echo failure payload'
$null = Get-VersionCheckAdvisories $Curl 8.3.0 8.4.0 $FailureCache
Assert-Equal $script:Fetches 2 'Cache failures as well as successes during this run'
$script:Fail = $false
$script:Json = '[]'
Assert-Equal (Get-VersionCheckAdvisories $Curl 8.3.0 8.4.0 @{}).KnownStatus 'Unknown' 'Empty feed is not a valid absence of findings'
'Advisory tests passed.'
