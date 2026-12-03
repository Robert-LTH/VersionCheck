$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Get-AppVersion.ps1"

function Write-LogEntry { param($Severity, $Component, $Value) }
function Get-RemoteInstallerVersion {
    param($AppXmlInfo)
    $script:ProbeCalls++
    if ($script:ProbeVersion) { $script:ProbeVersion }
}
function Invoke-FindInWebContent {
    param($AppXmlInfo)
    $script:FallbackCalls++
    '7.8.9'
}
function Assert-Test($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

$script:ProbeCalls = 0
$script:FallbackCalls = 0
$script:ProbeVersion = '1.2.3'
$Config = [xml]'<unknown type="remote-exe"><installerUri>https://example.test/installer.exe</installerUri></unknown>'
$Found = Get-AppVersion -AppXmlInfo $Config.unknown
Assert-Test ($Found.String -eq '1.2.3' -and $script:ProbeCalls -eq 1 -and $script:FallbackCalls -eq 0) 'Successful probe should not use the fallback.'

$script:ProbeVersion = $null
$Config = [xml]'<unknown type="remote-msi"><installerUri>https://example.test/installer.msi</installerUri></unknown>'
$Unknown = Get-AppVersion -AppXmlInfo $Config.unknown
Assert-Test ($Unknown.String -eq '0.0' -and $script:FallbackCalls -eq 0) 'An installer without a fallback page must stay unknown.'

$Config = [xml]'<unknown type="remote-msi"><installerUri>https://example.test/installer.msi</installerUri><uri>https://example.test/releases</uri><patterns><pattern>version</pattern></patterns></unknown>'
$Fallback = Get-AppVersion -AppXmlInfo $Config.unknown
Assert-Test ($Fallback.String -eq '7.8.9' -and $script:ProbeCalls -eq 3 -and $script:FallbackCalls -eq 1) 'A separate configured version page should be used.'

$Config = [xml]'<unknown><uri>https://example.test/releases</uri></unknown>'
$Legacy = Get-AppVersion -AppXmlInfo $Config.unknown
Assert-Test ($Legacy.String -eq '7.8.9' -and $script:ProbeCalls -eq 3 -and $script:FallbackCalls -eq 2) 'Legacy version discovery must be unchanged.'

Write-Output 'PowerShell remote version adapter tests passed.'
