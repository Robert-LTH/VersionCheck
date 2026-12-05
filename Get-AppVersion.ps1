. "$PSScriptRoot\Get-FtpDirList.ps1"
. "$PSScriptRoot\Invoke-FindInWebContent.ps1"
. "$PSScriptRoot\Get-RemoteInstallerVersion.ps1"
. "$PSScriptRoot\Get-MicrosoftStoreVersion.ps1"
function Global:Get-AppVersion {
    param(
        [System.Xml.XmlElement]$AppXmlInfo,
        $Format,
        $Path,
        [switch]$IncludeIgnored
    )
    process {
        if ($Path) {
            #Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 1 -Value "Local path"
            try {
                $UnformattedString = Get-ChildItem -Directory -LiteralPath $Path | Where-Object Name -ne '.versioncheck-staging' | ForEach-Object {
                        $NameVersion = Get-FirstRegexGroupValue -Content $_.Name -Pattern $AppXmlInfo.pattern
                        $ParsedVersion = $null
                        if ($NameVersion -and [System.Version]::TryParse($NameVersion, [ref]$ParsedVersion)) { $NameVersion }
                    } | Sort-Object -Property @{ Expression = { [System.Version]::new($_) } } | Select-Object -Last 1
            } catch {
                $UnformattedString = '0.0'
            }
        }
        elseif ($AppXmlInfo -and $AppXmlInfo.GetAttribute('type') -eq 'msstore') {
            $ProductId = [string]$AppXmlInfo.productId
            if ($ProductId) {
                $UnformattedString = Get-MicrosoftStoreVersion -ProductId $ProductId
            } else {
                Write-LogEntry -Severity 2 -Value 'Microsoft Store: productId is missing.' | Out-Null
            }
            if (-not $UnformattedString -and $AppXmlInfo.Uri -and $AppXmlInfo.patterns.pattern) {
                $UnformattedString = Invoke-FindInWebContent -AppXmlInfo $AppXmlInfo
            }
        }
        elseif ($AppXmlInfo -and $AppXmlInfo.GetAttribute('type') -in @('remote-exe', 'remote-msi')) {
            $UnformattedString = Get-RemoteInstallerVersion -AppXmlInfo $AppXmlInfo
            if (-not $UnformattedString -and $AppXmlInfo.Uri -and $AppXmlInfo.patterns.pattern) {
                $UnformattedString = Invoke-FindInWebContent -AppXmlInfo $AppXmlInfo
            }
        }
        elseif ($AppXmlInfo.Uri -match '^ftp') {
            #Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 1 -Value "FTP path"
            try {
                #$UnformattedString = Get-FtpDirList -Uri $AppXmlInfo.Uri | Select-Object -ExpandProperty 'Name' | Select-String -Pattern ($AppXmlInfo.patterns.pattern | Select-Object -Last 1) | Sort-Object |Select-Object -Last 1
                $UnformattedString = Get-FtpDirList -Uri $AppXmlInfo.Uri | Where-Object { $_.Name -match $AppXmlInfo.patterns.pattern } | Sort-Object -Property Name | Select-Object -ExpandProperty Name -Last 1 #| Select-Object -ExpandProperty 'Name' | Select-String -Pattern ($AppXmlInfo.patterns.pattern | Select-Object -Last 1) | Sort-Object |Select-Object -Last 1
            } catch {
                Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 3 -Value "Failed to get directory list from ftp: $_"
            }
        }
        else {
            #Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 1 -Value "URI"
            $UnformattedString = Invoke-FindInWebContent -AppXmlInfo $AppXmlInfo
        }
        if ([string]::IsNullOrEmpty($UnformattedString)) {
            $UnformattedString = '0.0'
        }
        try {
            if ($Format) {
                if ($UnformattedString -ne '0.0') {
                    $Parameters = $UnformattedString | Select-String -Pattern ([System.Net.WebUtility]::UrlDecode($Format.Pattern)) | Select-Object -ExpandProperty Matches | ForEach-Object { $_.Groups[1..($_.Groups.Count)] }#| Select-Object -ExpandProperty Value #-Last $($_.Count-1)
                    if ($Parameters) {
                        try {
                            $StringOutput = $Format.string -f $Parameters
                        }
                        catch [System.FormatException] {
                            Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 3 -Value "Problem while formatting."
                        }
                        Write-Debug "$($format.string) -f '$Parameters' = '$StringOutput'"
                    } else {
                        Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 3 -Value "Problem while trying for format parameters."
                        try {
                            [System.Version]::new($UnformattedString) | Out-Null
                            $StringOutput = $UnformattedString
                        }
                        catch {
                            Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 3 -Value "Problem while trying trying to recover from formatting error."
                            $StringOutput = '0.0'
                        }
                    }
                }
            }
            else {
                $StringOutput = $UnformattedString
            }
            #Write-Debug "$StringOutput"
            if (-not [string]::IsNullOrEmpty($StringOutput)) {
                if ($StringOutput -in $AppXmlInfo.ignoreversion) {
                    if ($IncludeIgnored) {
                        [pscustomobject]@{ Object = $null; String = $StringOutput; Ignored = $true }
                    }
                    return
                }
                if ($StringOutput -notmatch '\.') {
                    $StringOutput = "{0}.0" -f $StringOutput
                }
                $VersionObject = New-Object -TypeName psobject
                $VersionObject  | Add-Member 'Object' ([System.Version]::new($StringOutput))
                $VersionObject  | Add-Member -NotePropertyName 'String' -NotePropertyValue $StringOutput
                $VersionObject
            }
        } catch {
            Write-LogEntry -Component $MyInvocation.MyCommand -FileName $Global:LogFileName -Severity 3 -Value "Problem while processing '$StringOutput': $_"
        } 
    }
}
