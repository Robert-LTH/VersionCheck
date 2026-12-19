# Compares the real PowerShell discovery and the C# pilot against the same
# saved GitHub response for the existing AutoHotkey app. No installers are run.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CliDll,
    [string]$DotnetPath = 'dotnet'
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
$AppPath = Join-Path $Root 'Applications/AutoHotkey/AppInfo.xml'
$FixturePath = Join-Path $PSScriptRoot 'fixtures/github/autohotkey-release.json'
$CliDll = (Get-Item -LiteralPath $CliDll).FullName
$script:GitHubFixture = Get-Content -LiteralPath $FixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
$script:GitHubCalls = 0
$script:ExpectedGitHubEndpoint = 'https://api.github.com/repos/Lexikos/AutoHotkey_L/releases/latest'

function Write-LogEntry { param($Component, $FileName, $Severity, $Value) }
function Invoke-WebRequest { throw 'Unexpected HTTP request during the offline parity test.' }
function Invoke-RestMethod {
    [CmdletBinding()]
    param([string]$Method, [uri]$Uri, [hashtable]$Headers, [int]$TimeoutSec, [switch]$UseBasicParsing)
    if ($Method -ne 'GET' -or $Uri.AbsoluteUri -ine $script:ExpectedGitHubEndpoint) {
        throw 'Unexpected GitHub request during the offline parity test.'
    }
    $script:GitHubCalls++
    $script:GitHubFixture
}

. (Join-Path $Root 'Get-AppVersion.ps1')
. (Join-Path $Root 'Get-GHLatestRelease.ps1')
. (Join-Path $Root 'Invoke-VersionCheck.ps1')

function Assert-Same {
    param([string]$Field, $Actual, $Expected)
    if ($Actual -cne $Expected) {
        throw "Parity mismatch for ${Field}: expected '$Expected', got '$Actual'."
    }
}

function Assert-JsonProperties {
    param($Object, [string[]]$Names, [string]$Location)
    if ($null -eq $Object) { throw "Missing JSON object at '$Location'." }
    foreach ($Name in $Names) {
        if ($Name -cnotin @($Object.PSObject.Properties.Name)) {
            throw "Missing JSON field '$Location.$Name'."
        }
    }
}

function Assert-PilotParity {
    param($Expected, $Actual)

    Assert-JsonProperties $Actual @('schemaVersion', 'application', 'status', 'candidate', 'attempts') 'result'
    Assert-JsonProperties $Actual.candidate @('displayVersion', 'comparableVersion', 'installer', 'sourceUrl') 'candidate'
    Assert-JsonProperties $Actual.candidate.installer @('name', 'url', 'sha256') 'candidate.installer'
    if ($Actual.attempts -isnot [array] -or $Actual.attempts.Count -eq 0) {
        throw 'Expected a non-empty JSON attempts array.'
    }
    Assert-Same 'schemaVersion' $Actual.schemaVersion 1
    Assert-Same 'application' $Actual.application $Expected.application
    Assert-Same 'status' $Actual.status $Expected.status
    Assert-Same 'displayVersion' $Actual.candidate.displayVersion $Expected.candidate.displayVersion
    Assert-Same 'comparableVersion' $Actual.candidate.comparableVersion $Expected.candidate.comparableVersion
    Assert-Same 'release source URL' $Actual.candidate.sourceUrl $Expected.candidate.sourceUrl
    Assert-Same 'installer name' $Actual.candidate.installer.name $Expected.candidate.installer.name
    Assert-Same 'installer URL' $Actual.candidate.installer.url $Expected.candidate.installer.url
    $ActualDigest = [string]$Actual.candidate.installer.sha256
    if ($ActualDigest -cnotmatch '\A[0-9a-f]{64}\z') {
        throw 'Expected a normalized lower-case 64-character SHA-256.'
    }
    Assert-Same 'SHA-256' $ActualDigest $Expected.candidate.installer.sha256
    $Source = $null
    if (-not [uri]::TryCreate([string]$Actual.candidate.sourceUrl, [UriKind]::Absolute, [ref]$Source) -or $Source.Scheme -ne 'https') {
        throw 'Expected an HTTPS release source URL.'
    }
}

function Read-SingleCliReport {
    param([string]$Stdout)
    $Document = [System.Text.Json.JsonDocument]::Parse($Stdout)
    try {
        if ($Document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
            throw 'The CLI must emit one JSON object on stdout.'
        }
        ConvertFrom-Json -InputObject $Stdout -ErrorAction Stop
    } finally { $Document.Dispose() }
}

function Assert-StructuredCliLogs {
    param([string]$Stderr, [string]$ExpectedStatus)
    $Records = @(($Stderr -split '\r?\n') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    Assert-Same 'number of stderr log records' $Records.Count 3
    $Ids = @(1002, 1001, 1003)
    for ($Index = 0; $Index -lt $Records.Count; $Index++) {
        $Document = [System.Text.Json.JsonDocument]::Parse([string]$Records[$Index])
        try {
            $Log = $Document.RootElement
            Assert-Same 'structured log EventId' $Log.GetProperty('EventId').GetInt32() $Ids[$Index]
            Assert-Same 'structured log level' $Log.GetProperty('LogLevel').GetString() 'Information'
            $Timestamp = $Log.GetProperty('Timestamp').GetString()
            if ($Timestamp -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z\z') {
                throw 'Expected a UTC timestamp on each stderr log record.'
            }
            $State = $Log.GetProperty('State')
            if ($Index -eq 0) {
                Assert-Same 'structured log fixture mode' $State.GetProperty('FixtureMode').GetBoolean() $true
            } else {
                Assert-Same 'structured log lookup status' $State.GetProperty('LookupStatus').GetString() $ExpectedStatus
            }
        } finally { $Document.Dispose() }
    }
}

function Invoke-PilotCli {
    param([string]$SavedResponse, [string[]]$DiscoveryArgs = @('discover', '--app', $AppPath))
    $Info = [Diagnostics.ProcessStartInfo]::new()
    $Info.FileName = $DotnetPath
    $Info.UseShellExecute = $false
    $Info.RedirectStandardOutput = $true
    $Info.RedirectStandardError = $true
    foreach ($Argument in @($CliDll) + $DiscoveryArgs + @('--github-fixture', $SavedResponse)) {
        $Info.ArgumentList.Add($Argument)
    }
    # The fixture path should require no HTTP. A closed local proxy also makes
    # accidental network access fail, rather than producing a misleading pass.
    foreach ($Proxy in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY')) {
        $Info.Environment[$Proxy] = 'http://127.0.0.1:1'
    }
    foreach ($Proxy in @('http_proxy', 'https_proxy', 'all_proxy', 'NO_PROXY', 'no_proxy')) {
        if (-not $IsWindows -or $Proxy -eq 'NO_PROXY') { $Info.Environment.Remove($Proxy) | Out-Null }
    }
    $Info.Environment['DOTNET_CLI_TELEMETRY_OPTOUT'] = '1'
    $Process = [Diagnostics.Process]::Start($Info)
    try {
        $StdoutTask = $Process.StandardOutput.ReadToEndAsync()
        $StderrTask = $Process.StandardError.ReadToEndAsync()
        if (-not $Process.WaitForExit(30000)) {
            $Process.Kill()
            throw 'The offline discovery CLI exceeded 30 seconds.'
        }
        [pscustomobject]@{
            ExitCode = $Process.ExitCode
            Stdout = $StdoutTask.GetAwaiter().GetResult()
            Stderr = $StderrTask.GetAwaiter().GetResult()
        }
    } finally {
        $Process.Dispose()
    }
}

$AppDirectory = Split-Path $AppPath -Parent
$AppInput = [pscustomobject]@{
    Name = Split-Path $AppDirectory -Leaf
    Path = $AppDirectory
    XML = [xml](Get-Content -LiteralPath $AppPath -Raw -Encoding UTF8)
}
$Version = Invoke-VersionCheck -InputObject $AppInput
if ($Version.DiscoveryError -or -not $Version.UnknownVersion.Object) {
    throw "PowerShell did not discover AutoHotkey from the fixture: $($Version.DiscoveryError)"
}
$Download = $AppInput.XML.application.SelectSingleNode('download[@type="github"]')
$Asset = Get-GHReleaseAsset -Owner $Download.owner -Repository $Download.repository -Filter $Download.filter -Cache $Version.GitHubReleaseCache
Assert-Same 'PowerShell GitHub requests' $script:GitHubCalls 1
$Expected = [pscustomobject]@{
    application = $AppInput.Name
    status = 'found'
    candidate = [pscustomobject]@{
        displayVersion = $Version.UnknownVersion.String
        comparableVersion = $Version.UnknownVersion.Object.ToString()
        sourceUrl = [string]$script:GitHubFixture.html_url
        installer = [pscustomobject]@{
            name = $Asset.Name
            url = $Asset.Uri
            sha256 = $Asset.Sha256.ToLowerInvariant()
        }
    }
}
Assert-Same 'fixture display version' $Expected.candidate.displayVersion '1.1.37.02'
Assert-Same 'fixture comparable version' $Expected.candidate.comparableVersion '1.1.37.2'
Assert-Same 'fixture installer' $Expected.candidate.installer.name 'AutoHotkey_1.1.37.02_setup.exe'

$Cli = Invoke-PilotCli -SavedResponse $FixturePath
if ($Cli.ExitCode -ne 0) { throw "Offline C# discovery exited $($Cli.ExitCode). $($Cli.Stderr)" }
$Result = Read-SingleCliReport -Stdout $Cli.Stdout
Assert-StructuredCliLogs -Stderr $Cli.Stderr -ExpectedStatus 'Found'
Assert-PilotParity -Expected $Expected -Actual $Result

# Run the real directory entry point with the same fixture as PowerShell.
# An invalid first definition must not stop two valid definitions later in the scan.
$Catalog = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    foreach ($Folder in @('00-bad', 'AutoHotkey', 'Nested/AutoHotkey')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $Catalog $Folder) -Force
    }
    Set-Content -LiteralPath (Join-Path $Catalog '00-bad/AppInfo.xml') -Value '<broken>'
    foreach ($Folder in @('AutoHotkey', 'Nested/AutoHotkey')) {
        Copy-Item -LiteralPath $AppPath -Destination (Join-Path $Catalog "$Folder/AppInfo.xml")
    }

    $Batch = Invoke-PilotCli -SavedResponse $FixturePath -DiscoveryArgs @('discover', '--apps', $Catalog, '--format', 'jsonl')
    Assert-Same 'batch exit for invalid definition' $Batch.ExitCode 2
    Assert-Same 'batch stderr' $Batch.Stderr ''
    $Records = @(($Batch.Stdout -split '\r?\n') | Where-Object { $_ } | ForEach-Object { Read-SingleCliReport $_ })
    Assert-Same 'batch JSON Lines count' $Records.Count 3
    Assert-Same 'invalid definition identifier' $Records[0].definition '00-bad/AppInfo.xml'
    Assert-Same 'invalid definition status' $Records[0].status 'invalidConfiguration'
    Assert-Same 'invalid definition diagnostic' $Records[0].attempts[0].diagnostic 'invalid-app-definition'
    Assert-Same 'valid definition path' $Records[1].definition 'AutoHotkey/AppInfo.xml'
    Assert-Same 'nested definition path' $Records[2].definition 'Nested/AutoHotkey/AppInfo.xml'
    Assert-PilotParity -Expected $Expected -Actual $Records[1]
    Assert-PilotParity -Expected $Expected -Actual $Records[2]

    $Text = Invoke-PilotCli -SavedResponse $FixturePath -DiscoveryArgs @('discover', '--apps', $Catalog)
    Assert-Same 'text batch exit for invalid definition' $Text.ExitCode 2
    $Lines = @(($Text.Stdout -split '\r?\n') | Where-Object { $_ })
    Assert-Same 'text line count' $Lines.Count 3
    if ($Lines[0] -notlike '*invalid-app-definition*' -or
        $Lines[1] -cne 'AutoHotkey/AppInfo.xml: 1.1.37.02 | Found | github=Found') {
        throw 'Expected an actionable single line per application.'
    }

    Remove-Item -LiteralPath (Join-Path $Catalog '00-bad/AppInfo.xml')
    $Good = Invoke-PilotCli -SavedResponse $FixturePath -DiscoveryArgs @('discover', '--apps', $Catalog)
    Assert-Same 'successful batch exit code' $Good.ExitCode 0
    $Empty = Invoke-PilotCli -SavedResponse $FixturePath -DiscoveryArgs @('discover', '--apps', (Join-Path $Catalog '00-bad'))
    Assert-Same 'empty catalog exit code' $Empty.ExitCode 2
    Assert-Same 'empty catalog stdout' $Empty.Stdout ''
} finally {
    Remove-Item -LiteralPath $Catalog -Recurse -Force -ErrorAction SilentlyContinue
}

# This is a deliberately different result, not a second expected baseline.
# Verify the assertion rejects an otherwise well-formed regression.
$Result.candidate.installer.sha256 = 'f' * 64
$Rejected = $false
try {
    Assert-PilotParity -Expected $Expected -Actual $Result
} catch {
    if ($_.Exception.Message -notlike 'Parity mismatch for SHA-256:*') { throw }
    $Rejected = $true
}
if (-not $Rejected) { throw 'The parity assertion accepted a mismatching digest.' }

# A real negative case: both engines must reject two matching installers.
$AmbiguousFixturePath = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString() + '.json')
try {
    $Duplicate = $script:GitHubFixture.assets[1] | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    $Duplicate.id = 103
    $Duplicate.name = 'AutoHotkey_1.1.37.03_setup.exe'
    $Duplicate.browser_download_url = 'https://github.com/Lexikos/AutoHotkey_L/releases/download/v1.1.37.02/AutoHotkey_1.1.37.03_setup.exe'
    $script:GitHubFixture.assets += $Duplicate
    $script:GitHubFixture | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $AmbiguousFixturePath -Encoding utf8NoBOM
    $Version = Invoke-VersionCheck -InputObject $AppInput
    $Rejected = $false
    try {
        $null = Get-GHReleaseAsset -Owner $Download.owner -Repository $Download.repository -Filter $Download.filter -Cache $Version.GitHubReleaseCache
    } catch {
        if ($_.Exception.Message -notlike '*Expected one GitHub asset*found 2.*') { throw }
        $Rejected = $true
    }
    if (-not $Rejected) { throw 'PowerShell selected an installer from two matching assets.' }
    Assert-Same 'PowerShell GitHub requests across both inputs' $script:GitHubCalls 2
    $Ambiguous = Invoke-PilotCli -SavedResponse $AmbiguousFixturePath
    Assert-Same 'ambiguous exit code' $Ambiguous.ExitCode 1
    $AmbiguousResult = Read-SingleCliReport -Stdout $Ambiguous.Stdout
    Assert-StructuredCliLogs -Stderr $Ambiguous.Stderr -ExpectedStatus 'Ambiguous'
    Assert-JsonProperties $AmbiguousResult @('schemaVersion', 'application', 'status', 'candidate', 'attempts') 'ambiguous result'
    Assert-Same 'ambiguous status' $AmbiguousResult.status 'ambiguous'
    Assert-Same 'ambiguous candidate' $AmbiguousResult.candidate $null
} finally {
    Remove-Item -LiteralPath $AmbiguousFixturePath -ErrorAction SilentlyContinue
}

Write-Output 'Offline PowerShell/.NET parity passed for AutoHotkey (matching release and ambiguous assets).'
