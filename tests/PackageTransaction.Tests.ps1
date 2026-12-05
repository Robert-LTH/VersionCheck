$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Get-AppVersion.ps1"
. "$PSScriptRoot/../Invoke-DownloadUnknownVersion.ps1"
function Write-LogEntry { param($Component, $FileName, $Severity, $Value) }
function Invoke-WebRequest {
    param($Uri, [switch]$UseBasicParsing, $OutFile, [switch]$PassThru)
    switch (([uri]$Uri).Segments[-1]) {
        'installer.msi' { [IO.File]::WriteAllText([string]$OutFile, 'installer') }
        'update.msp' {
            if ($script:FailSecond) { throw 'Simulated second download failure' }
            [IO.File]::WriteAllText([string]$OutFile, 'update')
        }
        default { throw 'Unexpected URL' }
    }
    [pscustomobject]@{ StatusCode = 200 }
}
function Assert-Test($Condition, $Message) { if (-not $Condition) { throw $Message } }

$Root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$AppPath = Join-Path $Root App
$Template = Join-Path $Root Template
$Existing = Join-Path $AppPath '1.0'
$Latest = Join-Path $AppPath '2.0'
$null = New-Item -ItemType Directory -Path $Existing, $Template -Force
try {
    Set-Content -LiteralPath (Join-Path $Template 'Deploy-Application.ps1') -Value '# placeholder PSADT harness'
    Set-Content -LiteralPath (Join-Path $Existing 'keep.txt') -Value 'previous package'
    $Seed = Join-Path $Root seed.txt
    [IO.File]::WriteAllText($Seed, 'installer')
    $Sha = (Get-FileHash -LiteralPath $Seed -Algorithm SHA256).Hash
    $App = [pscustomobject]@{
        Name = 'App'
        Path = $AppPath
        KnownVersion = @{ String = '1.0' }
        UnknownVersion = @{ String = '2.0' }
        XML = [xml](@"
<application>
<version><known><pattern>^([0-9.]+)</pattern></known></version>
<download type="direct" sha256="$Sha"><uri>https://example.test/installer.msi?token=redact-me</uri><format><pattern>^(installer.msi)</pattern><string>{0}</string></format></download>
<download type="direct"><uri>https://example.test/update.msp</uri></download>
</application>
"@)
    }
    $Settings = @{ PSADTSource = $Template }
    $script:FailSecond = $true
    $Failed = $false
    try { $null = Invoke-DownloadUnknownVersion $App -Settings $Settings } catch { $Failed = $_.Exception.Message -like 'Download or checksum verification failed*' }
    Assert-Test $Failed 'A second-download failure must fail the package.'
    Assert-Test (-not (Test-Path -LiteralPath $Latest)) 'A partial version must not be visible.'
    Assert-Test ((Get-Content -LiteralPath (Join-Path $Existing 'keep.txt')) -eq 'previous package') 'Existing package must survive.'
    $StageRoot = Join-Path $AppPath '.versioncheck-staging'
    Assert-Test (@(Get-ChildItem -LiteralPath $StageRoot -Force).Count -eq 0) 'Normal failures clean up their stage.'
    $null = New-Item -ItemType Directory -Path (Join-Path $StageRoot '99.0') -Force
    Assert-Test ((Get-AppVersion -Path $App.Path -AppXmlInfo $App.XML.application.version.known).String -eq '1.0') 'Interrupted stages must not affect discovery.'

    $script:FailSecond = $false
    $App.XML.application.download[0].SetAttribute('sha256', ('0' * 64))
    $Failed = $false
    try { $null = Invoke-DownloadUnknownVersion $App -Settings $Settings } catch { $Failed = $true }
    Assert-Test ($Failed -and -not (Test-Path -LiteralPath $Latest)) 'Wrong XML checksum prevents publication.'
    $App.XML.application.download[0].SetAttribute('sha256', $Sha)
    $Result = Invoke-DownloadUnknownVersion $App -Settings $Settings
    Assert-Test ($Result.PackageStatus -eq 'Published') 'The retry should publish.'
    Assert-Test ($Result.PackageFiles.Count -eq 2) 'Manifest must list both files.'
    Assert-Test ($Result.PackageFiles[0].Verified -and -not $Result.PackageFiles[1].Verified) 'Report must distinguish verified from calculated-only.'
    Assert-Test ($Result.PackageFiles[0].Uri -notlike '*redact-me*') 'Report must omit query values.'
    Assert-Test ((Invoke-DownloadUnknownVersion $App -Settings $Settings).PackageStatus -eq 'AlreadyPublished') 'Retry after success should be idempotent.'
    Assert-Test ((Get-AppVersion -Path $App.Path -AppXmlInfo $App.XML.application.version.known).String -eq '2.0') 'A completed package is discoverable.'

    Set-Content -LiteralPath (Join-Path (Join-Path $Latest Files) 'installer.msi') -Value 'changed after publish'
    $Failed = $false
    try { $null = Invoke-DownloadUnknownVersion $App -Settings $Settings } catch { $Failed = $_.Exception.Message -like 'Existing package file failed validation*' }
    Assert-Test $Failed 'An altered published package must not be silently accepted or overwritten.'
    Write-Output 'Package transaction tests passed.'
} finally {
    Remove-Item -LiteralPath $Root -Recurse -Force
}
