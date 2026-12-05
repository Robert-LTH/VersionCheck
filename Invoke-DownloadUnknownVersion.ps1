. "$PSScriptRoot\Get-RELatestReleaseUri.ps1"
. "$PSScriptRoot\Get-GHLatestRelease.ps1"
. "$PSScriptRoot\Get-FHLatestRelease.ps1"
. "$PSScriptRoot\Get-SFLatestReleaseUri.ps1"
. "$PSScriptRoot\Invoke-PreparePSADT.ps1"
. "$PSScriptRoot\Get-WebFile.ps1"
. "$PSScriptRoot\Invoke-PackageMalwareScan.ps1"

function Confirm-VersionCheckPackageScan {
    param($Files, [string]$FilesPath, $Settings)
    if (-not $Settings.MalwareScanProvider -or $Settings.MalwareScanProvider -eq 'None') { return }

    foreach ($File in $Files) {
        $ScanPath = Join-Path $FilesPath $File.Filename
        $Scan = Invoke-PackageMalwareScan -Path $ScanPath -Sha256 $File.Sha256 -Provider $Settings.MalwareScanProvider -TimeoutSeconds $Settings.MalwareScanTimeoutSeconds
        $File | Add-Member -NotePropertyName MalwareScan -NotePropertyValue $Scan -Force
        try {
            Write-LogEntry -Severity $(if ($Scan.Verdict -eq 'Clean') { 1 } else { 3 }) -Value "Malware scan: '$($File.Filename)' verdict '$($Scan.Verdict)'." | Out-Null
        } catch { Write-Verbose 'Could not log the malware scan verdict.' }
        if ($Scan.Verdict -ne 'Clean') {
            $Exception = [InvalidOperationException]::new('Required malware scan did not return a clean verdict.')
            $Exception.Data['VersionCheckMalwareScanFiles'] = @($Files)
            throw $Exception
        }
    }
}

function Global:Invoke-DownloadUnknownVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position=0, ValueFromPipeline)]
        $InputObject,
        [Parameter(Mandatory)]
        $Settings
    )
    process {
        $Version = [string]$InputObject.UnknownVersion.String
        if ($Version -notmatch '\A\d+(?:\.\d+){1,3}\z') {
            throw "Cannot use version '$Version' as a package directory."
        }
        $AppPath = (Get-Item -LiteralPath $InputObject.Path -ErrorAction Stop).FullName
        $Target = Join-Path $AppPath $Version
        $ManifestName = '.versioncheck-package.json'
        $ManifestPath = Join-Path $Target $ManifestName
        $Files = @()
        if (Test-Path -LiteralPath $Target) {
            if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
                throw "Package path already exists without a completion manifest: '$Target'. It was not overwritten."
            }
            $Manifest = Get-Content -LiteralPath $ManifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $Files = @($Manifest.Files)
            $TargetFiles = Join-Path $Target Files
            if ($Manifest.Version -ne $Version -or $Files.Count -eq 0) {
                throw "Existing package manifest is incomplete: '$Target'."
            }
            foreach ($File in $Files) {
                if (-not $File.Filename -or $File.Filename -match '[\\/]' -or $File.Sha256 -notmatch '\A[0-9a-fA-F]{64}\z') {
                    throw "Existing package manifest contains invalid file metadata: '$Target'."
                }
                $ExistingFile = Join-Path $TargetFiles $File.Filename
                if ((Get-FileHash -LiteralPath $ExistingFile -Algorithm SHA256 -ErrorAction Stop).Hash -ine $File.Sha256) {
                    throw "Existing package file failed validation: '$($File.Filename)'."
                }
            }
            Confirm-VersionCheckPackageScan -Files $Files -FilesPath $TargetFiles -Settings $Settings
            $Status = 'AlreadyPublished'
        } else {
            $Entries = @($InputObject.XML.application.SelectNodes('download'))
            if ($Entries.Count -eq 0) { throw 'No download entries are configured.' }

            # Keep staging on the target volume. A GUID staging child never looks like a version.
            $StageRoot = Join-Path $AppPath '.versioncheck-staging'
            $null = New-Item -ItemType Directory -Path $StageRoot -Force -ErrorAction Stop
            $Stage = Join-Path $StageRoot ([guid]::NewGuid().ToString('N'))
            $StageFiles = Join-Path $Stage Files
            $Deployment = $InputObject.XML.application.SelectSingleNode('deployment')
            $Cache = $InputObject.GitHubReleaseCache
            if ($null -eq $Cache) { $Cache = @{} }
            try {
                Invoke-PreparePSADT -Destination $Stage -PSADTSource $Settings.PSADTSource -ErrorAction Stop
                $null = New-Item -ItemType Directory -Path $StageFiles -Force -ErrorAction Stop
                $SupportPath = Join-Path $Stage SupportFiles
                $null = New-Item -ItemType Directory -Path $SupportPath -Force -ErrorAction Stop
                $Known = [string]$InputObject.KnownVersion.String
                if ($Known -match '\A\d+(?:\.\d+){1,3}\z') {
                    $Prior = Join-Path $AppPath $Known
                    if (Test-Path -LiteralPath $Prior -PathType Container) {
                        if ($null -eq $Deployment -and (Test-Path -LiteralPath (Join-Path $Prior 'Deploy-Application.ps1') -PathType Leaf)) {
                            Get-ChildItem -LiteralPath $Prior -Filter 'Deploy-Application-*.ps1' -File | ForEach-Object {
                                Copy-Item -LiteralPath $_.FullName -Destination $Stage -ErrorAction Stop
                            }
                        }
                        $PriorSupport = Join-Path $Prior SupportFiles
                        if (Test-Path -LiteralPath $PriorSupport -PathType Container) {
                            Get-ChildItem -LiteralPath $PriorSupport -Force | ForEach-Object {
                                Copy-Item -LiteralPath $_.FullName -Destination $SupportPath -Recurse -Force -ErrorAction Stop
                            }
                        }
                    }
                }
                foreach ($Entry in $Entries) {
                    $Digest = $null
                    $Type = $Entry.GetAttribute('type')
                    switch ($Type) {
                        'direct' { $Uri = $Entry.Uri }
                        'github' {
                            $Asset = Get-GHReleaseAsset -Owner $Entry.Owner -Repository $Entry.Repository -Filter $Entry.Filter -Cache $Cache
                            $Uri = $Asset.Uri
                            $Digest = $Asset.Sha256
                        }
                        'fosshub' { $Uri = Get-FHLatestRelease -SearchTerm $Entry.Project -Filter $Entry.Filter -DownloadUri }
                        'sourceforge' { $Uri = Get-SFLatestReleaseUri -Project $Entry.Project }
                        '' { $Uri = Get-RELatestReleaseUri -AppXmlInfo $Entry }
                        'regex' { $Uri = Get-RELatestReleaseUri -AppXmlInfo $Entry }
                        default { throw "Unsupported download type '$Type'." }
                    }
                    if (@($Uri).Count -ne 1 -or [string]::IsNullOrWhiteSpace([string]$Uri)) {
                        throw "Expected one download URI for '$($InputObject.Name)'."
                    }
                    $DownloadParameters = @{
                        Uri = [string]$Uri
                        Destination = $StageFiles
                        Format = $Entry.format
                        PassDetails = $true
                        NoClobber = $true
                    }
                    if ($Entry.HasAttribute('sha256')) { $DownloadParameters.Sha256 = $Entry.GetAttribute('sha256') }
                    elseif ($Digest) { $DownloadParameters.Sha256 = $Digest }
                    $FileResult = Get-WebFile @DownloadParameters
                    if (-not $FileResult) { throw "Download or checksum verification failed for '$($InputObject.Name)'." }
                    $Files += $FileResult
                }
                if ($null -ne $Deployment) {
                    Invoke-CompletePSADTDeployment -Destination $Stage -Deployment $Deployment -ApplicationPath $AppPath
                }
                Confirm-VersionCheckPackageScan -Files $Files -FilesPath $StageFiles -Settings $Settings
                $Manifest = [ordered]@{
                    SchemaVersion = 1
                    Application = $InputObject.Name
                    Version = $Version
                    Files = $Files
                }
                $Manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $Stage $ManifestName) -Encoding UTF8 -ErrorAction Stop
                # Directory.Move fails if an unrelated/concurrent run created the target.
                [IO.Directory]::Move($Stage, $Target)
                $Status = 'Published'
            } finally {
                if (Test-Path -LiteralPath $Stage) {
                    Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
        $InputObject | Add-Member -NotePropertyName PackageStatus -NotePropertyValue $Status -Force
        $InputObject | Add-Member -NotePropertyName PackagePath -NotePropertyValue $Target -Force
        $InputObject | Add-Member -NotePropertyName PackageFiles -NotePropertyValue $Files -Force
        Write-Output $InputObject
    }
}
