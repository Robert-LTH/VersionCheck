$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Get-AppVersion.ps1"

function Assert-Test($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}
function Write-LogEntry { param($Severity, $Component, $Value) }
function Invoke-FindInWebContent {
    param($AppXmlInfo)
    $script:FallbackCalls++
    '7.8.9'
}

# Exercise the real calling code against an isolated test module with the same public cmdlet shape.
$MockModule = New-Module -Name 'Microsoft.WinGet.Client' -ScriptBlock {
    $script:Mode = 'Numeric'
    function Set-VersionCheckMockMode { param([string]$Mode) $script:Mode = $Mode }
    function Find-WinGetPackage {
        [CmdletBinding()]
        param([string]$Id, [string]$Source, [string]$MatchOption)
        if ($Source -ne 'msstore' -or $MatchOption -ne 'EqualsCaseInsensitive' -or $Id -ne '9NBLGGH4NNS1') {
            throw 'Unexpected Store lookup parameters.'
        }
        switch ($script:Mode) {
            'Numeric' {
                [pscustomobject]@{ Id = $Id.ToLowerInvariant(); Version = '01.09.12.0'; InstalledVersion = '9.9.9.9'; AvailableVersions = @('Unknown', '10.0.0.0') }
            }
            'Unknown' {
                [pscustomobject]@{ Id = $Id; Version = 'Unknown'; InstalledVersion = '9.9.9.9'; AvailableVersions = @('Unknown') }
            }
            'WrongId' { [pscustomobject]@{ Id = '9OTHERSTOREID'; Version = '1.2.3.4' } }
            'Ambiguous' { 1..2 | ForEach-Object { [pscustomobject]@{ Id = $Id; Version = '1.2.3.4' } } }
            'Error' { throw 'Synthetic Store error.' }
        }
    }
    Export-ModuleMember -Function Find-WinGetPackage, Set-VersionCheckMockMode
}
Import-Module -ModuleInfo $MockModule -Force
$script:FallbackCalls = 0
try {
    $Spec = [xml]'<unknown type="msstore"><productId>9NBLGGH4NNS1</productId></unknown>'
    $Result = Get-AppVersion -AppXmlInfo $Spec.unknown
    Assert-Test ($Result.String -eq '01.09.12.0') 'Return the catalog default, not the installed or numerically largest listed version.'
    Assert-Test ($Result.Object -eq [version]'1.9.12.0') 'The default should be comparable without losing display formatting.'

    foreach ($Mode in @('Unknown', 'WrongId', 'Ambiguous', 'Error')) {
        Set-VersionCheckMockMode $Mode
        $Unknown = Get-AppVersion -AppXmlInfo $Spec.unknown
        Assert-Test ($Unknown.String -eq '0.0' -and $script:FallbackCalls -eq 0) "Invalid Store result ($Mode) must not be reported as a new version."
    }

    Set-VersionCheckMockMode Unknown
    $Fallback = [xml]'<unknown type="msstore"><productId>9NBLGGH4NNS1</productId><uri>https://example.test/versions</uri><patterns><pattern>version</pattern></patterns></unknown>'
    $Result = Get-AppVersion -AppXmlInfo $Fallback.unknown
    Assert-Test ($Result.String -eq '7.8.9' -and $script:FallbackCalls -eq 1) 'A separate configured vendor version page may be used as fallback.'
    Assert-Test ($null -eq (Get-MicrosoftStoreVersion -ProductId 'https://example.test/installer')) 'A URL cannot be used as a Store product ID.'
} finally { Remove-Module -ModuleInfo $MockModule -Force }

Write-Output 'Microsoft Store version source tests passed (mock WinGet module).'
