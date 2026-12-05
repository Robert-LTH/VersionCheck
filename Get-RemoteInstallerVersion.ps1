function Get-RemoteInstallerVersion {
    param([Parameter(Mandatory)][System.Xml.XmlElement]$AppXmlInfo)

    $Type = $AppXmlInfo.GetAttribute('type')
    $Format = if ($Type -eq 'remote-msi') { 'msi' } else { 'exe' }
    $Uri = [string]$AppXmlInfo.installerUri
    if ([string]::IsNullOrWhiteSpace($Uri)) {
        Write-LogEntry -Severity 2 -Value 'Remote version: installerUri is missing.' | Out-Null
        return
    }

    $Probe = $env:VERSIONCHECK_REMOTE_VERSION_DLL
    if (-not $Probe) {
        $Probe = Join-Path $PSScriptRoot 'src/VersionCheck.RemoteVersion/bin/Release/net10.0/VersionCheck.RemoteVersion.dll'
    }
    $Dotnet = Get-Command dotnet -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $Dotnet -or -not (Test-Path -LiteralPath $Probe -PathType Leaf)) {
        Write-LogEntry -Severity 2 -Value 'Remote version: build or configure the .NET probe first.' | Out-Null
        return
    }

    $ProbeArgs = @($Probe, $Format, $Uri)
    $Preference = $AppXmlInfo.GetAttribute('prefer')
    if ($Preference) { $ProbeArgs += @('--prefer', $Preference) }
    $SafeStatus = 'Unavailable'
    try {
        $PSNativeCommandUseErrorActionPreference = $false
        $Output = & $Dotnet.Source @ProbeArgs 2>$null
        if ($Output) {
            $Response = $Output | ConvertFrom-Json -ErrorAction Stop
            if ($Response.status -match '\A[A-Za-z]{1,48}\z') { $SafeStatus = $Response.status }
            $Bytes = [int]$Response.bytesRead
            if ($Bytes -ge 0) {
                Write-LogEntry -Severity 1 -Value "Remote version: $SafeStatus; $Bytes bytes read." | Out-Null
            }
            if ($LASTEXITCODE -eq 0 -and $SafeStatus -eq 'Found' -and $Response.version -is [string]) {
                return $Response.version
            }
        }
    } catch { }
    Write-LogEntry -Severity 2 -Value "Remote version unavailable ($SafeStatus); no full-file fallback." | Out-Null
}
