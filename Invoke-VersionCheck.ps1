. "$PSScriptRoot/Get-GHLatestRelease.ps1"

function Global:Invoke-VersionCheck {
    param(
        [Parameter(Mandatory=$true,
                   Position=0,
                   ValueFromPipeline=$true,
                   ValueFromPipelineByPropertyName=$true)]
        $InputObject
    )
    process {
        Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 1 -Value "Checking version for '$($InputObject.Name)'"
        $VersionConfig = $InputObject.XML.application.version.unknown
        $Cache = @{}
        $DiscoveryError = $null
        $UnknownVersion = $null
        $VersionStatus = $null
        try {
            if ($VersionConfig -is [System.Xml.XmlElement] -and $VersionConfig.GetAttribute('type') -eq 'github') {
                $Downloads = @($InputObject.XML.application.SelectNodes('download'))
                $UnknownVersion = Get-GHVersionFromRelease -VersionConfig $VersionConfig -DownloadConfig $Downloads -Cache $Cache
            }
            else {
                $UnknownVersion = Get-AppVersion -AppXmlInfo $VersionConfig -Format $VersionConfig.format -IncludeIgnored
            }
        }
        catch {
            $DiscoveryError = "$($InputObject.Name) - Failed to read remote version: $($_.Exception.Message)"
        }

        $KnownVersion = Get-AppVersion -AppXmlInfo $InputObject.XML.application.version.known -Path $InputObject.Path
        if ($UnknownVersion.Ignored) { $VersionStatus = 'Ignored' }
        if (-not $DiscoveryError -and -not $VersionStatus -and $UnknownVersion.String -eq '0.0') {
            $DiscoveryError = "$($InputObject.Name) - Failed to read remote version."
        }
        if ($DiscoveryError) {
            Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 3 -Value $DiscoveryError
            $Global:VersionErrors += $DiscoveryError
        }

        $InputObject | Add-Member -NotePropertyMembers @{
            UnknownVersion     = $UnknownVersion
            KnownVersion       = $KnownVersion
            GitHubReleaseCache = $Cache
            DiscoveryError     = $DiscoveryError
            VersionStatus      = $VersionStatus
        } -Force
        if (-not $DiscoveryError -and -not $VersionStatus -and $UnknownVersion.Object -ne $KnownVersion.Object) {
            Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 1 -Value "'$($InputObject.Name)' - $($UnknownVersion.String) != $($KnownVersion.String)"
        }
        Write-Output $InputObject
    }
}
