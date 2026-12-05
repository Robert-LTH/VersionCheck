$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Get-WebFile.ps1"

function Write-LogEntry { param($Component, $FileName, $Severity, $Value) }
function Invoke-WebRequest {
    param($Uri, [switch]$UseBasicParsing, $OutFile, [switch]$PassThru)
    $script:LastTemporaryFile = [string]$OutFile
    [IO.File]::WriteAllText($script:LastTemporaryFile, 'installer')
    [pscustomobject]@{ StatusCode = 200 }
}
function Assert-Test($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

$Folder = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$null = New-Item -ItemType Directory -Path $Folder
try {
    $Seed = Join-Path $Folder seed.txt
    [IO.File]::WriteAllText($Seed, 'installer')
    $Expected = (Get-FileHash -LiteralPath $Seed -Algorithm SHA256).Hash
    $Destination = Join-Path $Folder installer.msi
    $Params = @{ Uri = 'https://example.test/installer.msi'; Destination = $Folder }

    Assert-Test (Get-WebFile @Params -Sha256 $Expected.ToLowerInvariant()) 'A matching digest should succeed.'
    Assert-Test ([IO.File]::ReadAllText($Destination) -eq 'installer') 'The verified file should be published.'
    Assert-Test (-not (Test-Path -LiteralPath $script:LastTemporaryFile)) 'Success should not leak a temporary file.'

    [IO.File]::WriteAllText($Destination, 'pre-existing')
    Assert-Test ((Get-WebFile @Params -Sha256 ('0' * 64)) -eq $false) 'A mismatched digest should return false.'
    Assert-Test ([IO.File]::ReadAllText($Destination) -eq 'pre-existing') 'A mismatched file must not overwrite an existing file.'
    Assert-Test (-not (Test-Path -LiteralPath $script:LastTemporaryFile)) 'Mismatch should remove the temporary file.'
    Remove-Item -LiteralPath $Destination
    $script:LastTemporaryFile = $null
    Assert-Test ((Get-WebFile @Params -Sha256 '') -eq $false) 'An explicitly empty digest must not bypass verification.'
    Assert-Test ($null -eq $script:LastTemporaryFile) 'Invalid configuration should be rejected before requesting the file.'
    Assert-Test (-not (Test-Path -LiteralPath $Destination)) 'Invalid configuration must not publish the file.'
    Assert-Test (Get-WebFile @Params) 'A legacy download without a digest should still succeed.'

    . "$PSScriptRoot/../Invoke-DownloadUnknownVersion.ps1"
    $VersionFolder = Join-Path $Folder '2.0'
    $FilesFolder = Join-Path $VersionFolder 'Files'
    $null = New-Item -ItemType Directory -Path $FilesFolder -Force
    $VersionFile = Join-Path $FilesFolder 'installer.msi'
    [IO.File]::WriteAllText($VersionFile, 'existing package')
    $App = [pscustomobject]@{
        Name = 'Test app'
        Path = $Folder
        KnownVersion = @{ String = '1.0' }
        UnknownVersion = @{ String = '2.0' }
        XML = [xml]("<application><download sha256='{0}' type='direct'><uri>https://example.test/installer.msi</uri></download></application>" -f ('0' * 64))
    }
    $Result = Invoke-DownloadUnknownVersion $App
    Assert-Test ($null -eq $Result) 'An XML-configured mismatch should stop packaging.'
    Assert-Test ([IO.File]::ReadAllText($VersionFile) -eq 'existing package') 'Failure must preserve a pre-existing version folder.'

    $App.XML.application.download.SetAttribute('sha256', $Expected)
    $Result = Invoke-DownloadUnknownVersion $App
    Assert-Test ($null -ne $Result) 'A matching digest configured in XML should succeed.'
    Assert-Test ([IO.File]::ReadAllText($VersionFile) -eq 'installer') 'A verified download from XML should reach the package.'

    Write-Output 'Checksum tests passed.'
}
finally {
    Remove-Item -LiteralPath $Folder -Force -Recurse
}
