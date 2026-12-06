[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('linux-x64', 'win-x64')]
    [string] $Runtime,

    [Parameter(Mandatory)]
    [string] $OutputDirectory
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$currentOS = if ($IsWindows) { 'win-x64' } elseif ($IsLinux) { 'linux-x64' } else { '' }
if ($Runtime -ne $currentOS -or [System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64') {
    throw "Run this build on a native $Runtime host."
}

function Invoke-Dotnet {
    & dotnet @args
    if ($LASTEXITCODE -ne 0) { throw "dotnet failed with exit code $LASTEXITCODE." }
}

$stage = Join-Path ([System.IO.Path]::GetTempPath()) ("versioncheck-release-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $stage, $OutputDirectory -Force | Out-Null
Push-Location $root
try {
    Invoke-Dotnet run --configuration Release --project tests/VersionCheck.Cli.Tests/VersionCheck.Cli.Tests.csproj
    Invoke-Dotnet run --configuration Release --project tests/VersionCheck.RemoteVersion.Tests/VersionCheck.RemoteVersion.Tests.csproj
    & ./tests/AppDefinitions.Tests.ps1
    & ./tests/Compare-DotnetPilot.ps1 -CliDll 'src/VersionCheck.Cli/bin/Release/net10.0/VersionCheck.Cli.dll'

    $projects = @{
        'cli' = 'VersionCheck.Cli'
        'remote-version' = 'VersionCheck.RemoteVersion'
    }
    $suffix = if ($IsWindows) { '.exe' } else { '' }
    foreach ($directory in $projects.Keys) {
        $app = $projects[$directory]
        $destination = Join-Path $stage $directory
        Invoke-Dotnet publish "src/$app/$app.csproj" --configuration Release --runtime $Runtime --self-contained true --output $destination
        $exe = Join-Path $destination "$app$suffix"
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Missing $app executable." }
        & $exe --help
        if ($LASTEXITCODE -ne 0) { throw "$app smoke test failed with exit code $LASTEXITCODE." }
    }

    $licence = Join-Path $root 'LICENSE'
    if (Test-Path -LiteralPath $licence -PathType Leaf) { Copy-Item -LiteralPath $licence -Destination $stage }
    $extension = if ($IsWindows) { 'zip' } else { 'tar.gz' }
    $archive = Join-Path $OutputDirectory "VersionCheck-$Runtime.$extension"
    $pending = Join-Path $stage "VersionCheck-$Runtime.$extension"
    $contents = Get-ChildItem -LiteralPath $stage | Select-Object -ExpandProperty FullName
    if ($IsWindows) {
        Compress-Archive -LiteralPath $contents -DestinationPath $pending
    } else {
        & tar -C $stage -czf $pending cli remote-version $(if (Test-Path -LiteralPath $licence -PathType Leaf) { 'LICENSE' })
        if ($LASTEXITCODE -ne 0) { throw "tar failed with exit code $LASTEXITCODE." }
    }
    Move-Item -LiteralPath $pending -Destination $archive -Force
    Get-Item -LiteralPath $archive
} finally {
    Pop-Location
    Remove-Item -LiteralPath $stage -Recurse -Force
}
