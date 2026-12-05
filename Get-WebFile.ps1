function Global:Get-WebFile {
    param(
        [string]$Uri,
        [string]$Destination,
        $Format,
        [AllowEmptyString()]
        [string]$Sha256,
        [switch]$PassDetails,
        [switch]$NoClobber
    )
    begin {
        $Return = $false
        $VerifySha256 = $PSBoundParameters.ContainsKey('Sha256')
        try {
            Get-Item -Path $Destination -ErrorAction Stop | Out-Null
        } catch {
            throw "Get-WebFile: $_"
        }
    }
    process {
        $Return = $false
        $TempFileName = $null
        try {
            if ($VerifySha256) {
                $Sha256 = $Sha256.Trim()
                if ($Sha256 -notmatch '\A[0-9a-fA-F]{64}\z') {
                    throw 'Expected SHA-256 must contain exactly 64 hexadecimal characters.'
                }
            }
            $TempFileName = New-TemporaryFile
            $Uri = ([System.Net.WebUtility]::UrlDecode($Uri)) -replace '&amp;','&'
            #Write-LogEntry -Component $MyInvocation.MyCommand -Severity 1 -Value $TempFileName
            #Write-LogEntry -Component $MyInvocation.MyCommand -Severity 1 -Value ($TempFileName.GetType())
            #Write-LogEntry -Component $MyInvocation.MyCommand -Severity 1 -Value $Uri
            $SavedProgressPreference = $ProgressPreference
            $ProgressPreference = "SilentlyContinue"
            try {
                $Data = Invoke-WebRequest -ErrorAction Stop -Uri $Uri -UseBasicParsing -OutFile $TempFileName -PassThru
            } finally {
                $ProgressPreference = $SavedProgressPreference
            }
            if ($Data.StatusCode -eq 200) {
                if ($VerifySha256) {
                    $ActualSha256 = (Get-FileHash -LiteralPath $TempFileName.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
                    if ($ActualSha256 -ine $Sha256) {
                        throw "SHA-256 mismatch (expected $Sha256, got $ActualSha256)."
                    }
                }
                $Filename = Split-Path -Path $Uri -Leaf
                $BannedCharacters = '\?'
                if ($FileName -notmatch $BannedCharacters) {
                    #Write-LogEntry -Component $MyInvocation.MyCommand -Severity 1 -Value  "'$FileName' is clear for use"
                    $FileName = Split-Path -Path $Uri -Leaf
                    $Return = $true
                }
                elseif ($Filename -match $BannedCharacters) {
                    Write-LogEntry -Component $MyInvocation.MyCommand -Severity 2 -Value  "'$FileName' contains characters which are not allowed in filenames"
                    $Parameters = $FileName | Select-String -Pattern ([System.Net.WebUtility]::UrlDecode($Format.Pattern)) | Select-Object -ExpandProperty Matches | ForEach-Object { if ($_.Groups.Count -gt 1) { $_.Groups[1..($_.Groups.Count)] } else { $_.Groups } }#| Select-Object -ExpandProperty Value #-Last $($_.Count-1)
                    #Write-LogEntry -Component $MyInvocation.MyCommand -Severity 1 -Value "First parameter: $($Parameters)"
                    $Filename = $Format.string -f $Parameters.Value
                    if (-not ([string]::IsNullOrEmpty($Filename))) {
                        $Return = $true
                    }
                    else {
                        Write-LogEntry -Component $MyInvocation.MyCommand -Severity 3 -Value "'$FileName' No formatting done!"
                    }
                }
                if ([string]::IsNullOrEmpty(([IO.PATH]::GetExtension($Filename)))) {
                    # Guess that we have been redirected and use the last part of the uri
                    $ResponseUri = $Data.BaseResponse.ResponseUri
                    if (-not $ResponseUri) { $ResponseUri = $Data.BaseResponse.RequestMessage.RequestUri }
                    if ($ResponseUri) { $FileName = [IO.Path]::GetFileName($ResponseUri.LocalPath) }
                }
                if ($Return) {
                    if ([string]::IsNullOrWhiteSpace($FileName) -or $FileName -in '.', '..' -or
                        $FileName -match '[\\/:*?"<>|]' -or $FileName -match '[ .]$') {
                        throw 'The response did not resolve to a valid installer filename.'
                    }
                    $TargetFile = Join-Path $Destination $FileName
                    if ($NoClobber -and (Test-Path -LiteralPath $TargetFile)) {
                        throw "Duplicate installer filename '$FileName'."
                    }
                    if ($PassDetails -and -not $VerifySha256) {
                        $ActualSha256 = (Get-FileHash -LiteralPath $TempFileName.FullName -Algorithm SHA256 -ErrorAction Stop).Hash
                    }
                    Move-Item -LiteralPath $TempFileName.FullName -Destination $TargetFile -Force:(-not $NoClobber) -ErrorAction Stop
                    if ($PassDetails) {
                        $SafeUri = [uri]$Uri
                        $SafeUri = [UriBuilder]$SafeUri
                        $SafeUri.UserName = $SafeUri.Password = $SafeUri.Query = $SafeUri.Fragment = ''
                        $Return = [pscustomobject]@{
                            Filename = $FileName
                            Uri = $SafeUri.Uri.AbsoluteUri
                            Sha256 = $ActualSha256
                            ExpectedSha256 = if ($VerifySha256) { $Sha256 } else { $null }
                            Verified = $VerifySha256
                        }
                    }
                }
            }
            else {
                Write-LogEntry -Component $MyInvocation.MyCommand -Severity 3 -Value "Download returned HTTP status $($Data.StatusCode)."
            }
        } catch {
            $Return = $false
            $SafeError = "$_".Replace($Uri, "[download URI]")
            Write-LogEntry -Component $MyInvocation.MyCommand -Severity 3 -Value "Download failed: $SafeError"
        }
        finally {
            if ($TempFileName) {
                Remove-Item -LiteralPath $TempFileName.FullName -ErrorAction SilentlyContinue -Force
            }
        }
        Write-Output $Return
    }
}
