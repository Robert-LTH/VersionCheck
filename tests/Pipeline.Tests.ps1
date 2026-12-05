$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
$Fixture = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$null = New-Item -ItemType Directory -Path $Fixture
$PreviousWebhook = $env:VERSIONCHECK_TEAMS_WEBHOOK_URI

function Assert-Equal($Actual, $Expected, $Reason) {
    if ($Actual -ne $Expected) {
        throw "$Reason (expected '$Expected', got '$Actual')."
    }
}

try {
    foreach ($File in @('versionscript.ps1', 'Get-ScriptSettings.ps1', 'New-VersionCard.ps1', 'Get-VersionCheckAdvisories.ps1')) {
        Copy-Item -LiteralPath (Join-Path $Root $File) -Destination $Fixture
    }
    function Write-FixtureFile($Name, $Content) {
        Set-Content -LiteralPath (Join-Path $Fixture $Name) -Value $Content -Encoding UTF8
    }
    Write-FixtureFile 'Write-LogEntry.ps1' @'
function Write-LogEntry {
    param($Severity, $Value)
    Add-Content -LiteralPath (Join-Path $PSScriptRoot 'capture.log') -Value "$Severity $Value"
}
'@
    Write-FixtureFile 'Get-AppVersion.ps1' '# Discovery is mocked below.'
    Write-FixtureFile 'Read-AppInfoXMLFile.ps1' @'
function Read-AppInfoXMLFile {
    param($FullName)
    $Parent = Split-Path $FullName -Parent
    [pscustomobject]@{ XML = [xml](Get-Content -LiteralPath $FullName -Raw); Name = Split-Path $Parent -Leaf; Path = $Parent }
}
'@
    Write-FixtureFile 'Invoke-VersionCheck.ps1' @'
function Invoke-VersionCheck {
    param($InputObject)
    if ($InputObject.Name -eq 'Bad') { throw 'Synthetic failure with example secret.' }
    $InputObject | Add-Member KnownVersion ([pscustomobject]@{ Object = [version]'1.0'; String = '1.0' })
    $InputObject | Add-Member UnknownVersion ([pscustomobject]@{ Object = [version]'2.0'; String = '2.0' })
    $InputObject
}
'@
    Write-FixtureFile 'Invoke-DownloadUnknownVersion.ps1' @'
function Invoke-DownloadUnknownVersion {
    param($InputObject, $Settings)
    $FixtureFile = [pscustomobject]@{
        FileName = 'installer.msi'
        Uri = 'https://downloads.example.test/installer.msi?secret=hidden#f'
        Sha256 = 'expected'
        ExpectedSha256 = 'expected'
        Verified = $true
        MalwareScan = [pscustomobject]@{ Provider = 'Microsoft Defender Antivirus'; Verdict = 'Clean'; Sha256 = 'expected' }
    }
    if ($InputObject.Name -eq 'Blocked') {
        $FixtureFile.MalwareScan.Verdict = 'RejectedOrScanError'
        $Exception = [InvalidOperationException]::new('Synthetic scanner failure with example secret.')
        $Exception.Data['VersionCheckMalwareScanFiles'] = @($FixtureFile)
        throw $Exception
    }
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'packaged.txt') -Value $InputObject.Name
    $InputObject | Add-Member PackageStatus 'Published'
    $InputObject | Add-Member PackagePath $InputObject.Path
    $InputObject | Add-Member PackageFiles @($FixtureFile)
    $InputObject
}
function Invoke-RestMethod {
    param($Method, $Uri, $ContentType, $Body, $ErrorAction)
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'packaged.txt'))) { throw 'Teams ran before packaging.' }
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'teams.json') -Value $Body
}
'@
    foreach ($App in @('Good', 'Bad', 'Blocked')) {
        New-Item -ItemType Directory -Path (Join-Path $Fixture "Applications/$App") -Force | Out-Null
        Write-FixtureFile "Applications/$App/Recipe.xml" '<application><work><version/><download/></work></application>'
    }
    Write-FixtureFile 'readonly.json' '{"ApplicationShare":"Applications","XMLFileName":"Recipe.xml","ReportPath":"readonly.report.json"}'
    Write-FixtureFile 'packaging.json' '{"ApplicationShare":"Applications","XMLFileName":"Recipe.xml","ReportPath":"override-me.json","PSADTSource":"./PSADT"}'

    $Runner = Join-Path $Fixture 'versionscript.ps1'
    $env:VERSIONCHECK_TEAMS_WEBHOOK_URI = ''
    $null = & $Runner -Path (Join-Path $Fixture 'Applications/Good/Recipe.xml') -ConfigPath (Join-Path $Fixture 'readonly.json')
    $ReadOnly = Get-Content -LiteralPath (Join-Path $Fixture 'readonly.report.json') -Raw | ConvertFrom-Json
    Assert-Equal $ReadOnly.Applications.Count 1 'Single app should run without Teams or PSADT configuration'
    Assert-Equal $ReadOnly.Applications[0].Status 'UpdateAvailable' 'Default mode should discover updates without packaging'
    Assert-Equal $ReadOnly.TeamsStatus 'NotRequested' 'Default mode should never send'

    $env:VERSIONCHECK_TEAMS_WEBHOOK_URI = 'https://example.test/pseudo-token'
    $Override = Join-Path $Fixture 'published.report.json'
    $null = & $Runner -ConfigPath (Join-Path $Fixture 'packaging.json') -ReportPath $Override -DoDownload -SendToTeams
    Assert-Equal $LASTEXITCODE 1 'An application failure should fail the run after processing the catalog'
    $Raw = Get-Content -LiteralPath $Override -Raw
    $Report = $Raw | ConvertFrom-Json
    Assert-Equal $Report.Applications.Count 3 'Report should show successes and failures'
    Assert-Equal $Report.Applications[0].Status 'Failed' 'Bad app should be visibly failed'
    Assert-Equal $Report.Applications[1].Status 'Failed' 'Rejected scan should appear as failed'
    Assert-Equal $Report.Applications[1].Error 'Required malware scan failed.' 'Report should show the failing scan phase'
    Assert-Equal $Report.Applications[1].Files[0].MalwareScan.Verdict 'RejectedOrScanError' 'Report should retain blocked scan details'
    Assert-Equal $Report.Applications[2].Status 'Published' 'Good app should still be packaged'
    Assert-Equal $Report.Applications[2].Files[0].MalwareScan.Verdict 'Clean' 'Report should retain a clean scan verdict'
    Assert-Equal $Report.Applications[1].Files[0].Uri 'https://downloads.example.test/installer.msi' 'Report should omit query and fragment'
    Assert-Equal ($Raw -match 'pseudo-token|example secret|secret=hidden') $false 'Report should not expose synthetic secrets'
    Assert-Equal $Report.TeamsStatus 'Sent' 'Teams should run after packaging when both flags are set'
    Assert-Equal $Report.Succeeded $false 'Report should record failed run status'
    $Log = Get-Content -LiteralPath (Join-Path $Fixture 'capture.log') -Raw
    Assert-Equal ($Log -match '3 App Bad: Failed Discovering versions failed\.') $true 'CMTrace log should identify the failed phase'
    Assert-Equal ($Log -match '1 App Good: Published') $true 'CMTrace log should identify packaging success'
    Assert-Equal ($Log -match '3 VersionCheck end: Failed') $true 'CMTrace log should contain final status'
    Assert-Equal ($Log -match 'pseudo-token|example secret|secret=hidden') $false 'Lifecycle log should not expose synthetic secrets'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $Fixture 'teams.json')) $true 'Teams result should be produced'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $Fixture 'override-me.json')) $false 'Explicit report path should override configured path'
    Assert-Equal ($null -eq $ReadOnly.Applications[0].PSObject.Properties['Advisories']) $true 'Advisory lookup must be opt-in'
    Add-Content -LiteralPath (Join-Path $Fixture 'Get-VersionCheckAdvisories.ps1') -Value @'
function Read-CurlAdvisoryFeed { throw 'Synthetic failure with example secret.' }
'@
    Write-FixtureFile 'Applications/Good/Recipe.xml' '<application><work><version/><download/></work><advisory provider="curl" product="curl/curl"/></application>'
    Write-FixtureFile 'security.json' '{"ApplicationShare":"Applications","XMLFileName":"Recipe.xml","CheckAdvisories":true,"PSADTSource":"./PSADT"}'
    $AdvisoryReportPath = Join-Path $Fixture 'security.report.json'
    $null = & $Runner -Path (Join-Path $Fixture 'Applications/Good/Recipe.xml') -ConfigPath (Join-Path $Fixture 'security.json') -ReportPath $AdvisoryReportPath -DoDownload
    $AdvisoryRaw = Get-Content -LiteralPath $AdvisoryReportPath -Raw
    $AdvisoryReport = $AdvisoryRaw | ConvertFrom-Json
    Assert-Equal $AdvisoryReport.Succeeded $true 'Optional provider failure must not block packaging'
    Assert-Equal $AdvisoryReport.Applications[0].Status 'Published' 'Packaging is unaffected'
    Assert-Equal $AdvisoryReport.Applications[0].Advisories.Diagnostic 'ProviderUnavailableOrInvalid' 'Provider failure reaches report'
    Assert-Equal ($AdvisoryRaw -match 'example secret') $false 'Report omits advisory exception details'
    Write-FixtureFile 'invalid.json' '{"ApplicationShare": secret-synthetic-value }'
    $Invalid = Join-Path $Fixture 'invalid.report.json'
    $null = & $Runner -ConfigPath (Join-Path $Fixture 'invalid.json') -ReportPath $Invalid
    Assert-Equal $LASTEXITCODE 1 'Malformed settings should fail the run'
    $InvalidRaw = Get-Content -LiteralPath $Invalid -Raw
    Assert-Equal ($InvalidRaw -match 'Reading settings') $true 'Malformed settings should identify the failed phase'
    Assert-Equal ($InvalidRaw -match 'secret-synthetic-value') $false 'Malformed settings should not include raw parser data in the report'
    Write-Output 'Pipeline tests passed.'
} finally {
    $env:VERSIONCHECK_TEAMS_WEBHOOK_URI = $PreviousWebhook
    Remove-Item -LiteralPath $Fixture -Recurse -Force
}
