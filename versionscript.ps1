param(
    [string]$Path,
    [switch]$DoDownload,
    [switch]$SendToTeams,
    [switch]$Debug,
    [string]$ConfigPath,
    [string]$ReportPath,
    [switch]$CheckAdvisories
)

$ErrorActionPreference = 'Stop'
$SavedProgressPreference = $ProgressPreference
$ProgressPreference = 'SilentlyContinue'
foreach ($Script in @(
    'Get-ScriptSettings.ps1', 'Write-LogEntry.ps1', 'Get-AppVersion.ps1',
    'Read-AppInfoXMLFile.ps1', 'Invoke-VersionCheck.ps1', 'New-VersionCard.ps1',
    'Invoke-DownloadUnknownVersion.ps1', 'Get-VersionCheckAdvisories.ps1'
)) {
    . (Join-Path $PSScriptRoot $Script)
}

$Global:LogFileName = 'VersionCheck.log'
$Global:VersionErrors = @()
$StartedTranscript = $false
$Rows = [Collections.Generic.List[object]]::new()
$Run = [ordered]@{
    SchemaVersion = 1
    StartedUtc = [DateTime]::UtcNow.ToString('o')
    FinishedUtc = $null
    Succeeded = $null
    DownloadEnabled = [bool]$DoDownload
    TeamsStatus = if ($SendToTeams) { 'Pending' } else { 'NotRequested' }
    Error = $null
    Applications = @()
}
$Failed = $false
$AdvisoryCache = @{}

function Write-RunLog {
    param([string]$Severity, [string]$Message)
    try {
        Write-LogEntry -Severity $Severity -Value $Message | Out-Null
    } catch {
        # Logging is additive: never turn a valid package into a failed run.
        Write-Verbose 'The CMTrace log could not be written.'
    }
}

function Get-ReportUri {
    param([string]$Value)
    $Uri = $null
    if ([uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$Uri) -and $Uri.Scheme -in @('http','https','ftp')) {
        $Safe = [UriBuilder]::new($Uri)
        $Safe.UserName = ''
        $Safe.Password = ''
        $Safe.Query = ''
        $Safe.Fragment = ''
        $Safe.Uri.AbsoluteUri
    }
}

function ConvertTo-VersionCheckFileReport {
    param($PackageFiles)
    foreach ($PackageFile in $PackageFiles) {
        [pscustomobject][ordered]@{
            FileName = $PackageFile.FileName
            Uri = Get-ReportUri $PackageFile.Uri
            Sha256 = $PackageFile.Sha256
            ExpectedSha256 = $PackageFile.ExpectedSha256
            Verified = $PackageFile.Verified
            MalwareScan = $PackageFile.MalwareScan
        }
    }
}

$RunPhase = 'Reading settings (check the configuration path and JSON format)'
try {
    Write-RunLog -Severity 1 -Message 'VersionCheck begin'
    $Settings = Get-ScriptSettings -ConfigPath $ConfigPath
    if (-not $ReportPath) { $ReportPath = $Settings.ReportPath }
    if (-not $PSBoundParameters.ContainsKey('CheckAdvisories')) {
        $CheckAdvisories = [bool]$Settings.CheckAdvisories
    }
    $RunPhase = 'Validating settings'
    if (-not $Path -and -not $Settings.ApplicationShare) {
        $Run.Error = 'Specify -Path or configure ApplicationShare.'
        throw 'Missing application source.'
    }
    if ($DoDownload -and -not $Settings.PSADTSource) {
        $Run.Error = 'PSADTSource is required for -DoDownload.'
        throw 'Missing PSADTSource.'
    }
    if ($SendToTeams) {
        $Webhook = $null
        if (-not [uri]::TryCreate([string]$Settings.TeamsWebhookUri, [UriKind]::Absolute, [ref]$Webhook) -or $Webhook.Scheme -ne 'https') {
            $Run.Error = 'An HTTPS Teams webhook is required for -SendToTeams. Set VERSIONCHECK_TEAMS_WEBHOOK_URI.'
            throw 'Missing or invalid Teams webhook.'
        }
    }

    $RunPhase = 'Starting the debug transcript'
    if ($Debug) {
        $Logs = Join-Path $PSScriptRoot 'Logs'
        New-Item -ItemType Directory -Path $Logs -Force | Out-Null
        Start-Transcript -Path (Join-Path $Logs 'Transcript.log') -Force | Out-Null
        $StartedTranscript = $true
    }

    $RunPhase = 'Finding app definitions'
    if ($Path) {
        $Item = Get-Item -LiteralPath $Path
        if ($Item.PSIsContainer -or $Item.Extension -ne '.xml') { throw '-Path must point to an app definition XML file.' }
        $Files = @($Item)
    } else {
        $Files = @(Get-ChildItem -LiteralPath $Settings.ApplicationShare -Filter $Settings.XMLFileName -File -Recurse -Depth 1 | Sort-Object FullName)
    }

    foreach ($File in $Files) {
        $Row = [ordered]@{
            Name = $File.Directory.Name
            DefinitionPath = $File.FullName
            KnownVersion = $null
            LatestVersion = $null
            Status = 'Pending'
            PackagePath = $null
            Files = @()
            Error = $null
        }
        $AdvisoryDefinition = $null
        $AdvisoryCandidate = $null
        $Phase = 'Reading the app definition'
        try {
            $App = Read-AppInfoXMLFile -FullName $File.FullName
            if ($null -ne $App) { $AdvisoryDefinition = $App.XML }
            if ($null -eq $App -or $null -eq $App.XML.application.work) { throw 'App definition could not be read or has no work element.' }
            $Work = $App.XML.application.work
            if ($null -eq $Work.Item('versioncheck') -and $null -eq $Work.Item('version')) {
                $Row.Status = 'Disabled'
            } else {
                $Phase = 'Discovering versions'
                $App = Invoke-VersionCheck -InputObject $App
                if ($null -eq $App) { throw 'No version-check result was returned.' }
                $Row.KnownVersion = $App.KnownVersion.String
                $Row.LatestVersion = $App.UnknownVersion.String
                if ($App.VersionStatus -ne 'Ignored' -and -not $App.DiscoveryError -and $null -ne $App.UnknownVersion.Object) {
                    $AdvisoryCandidate = $Row.LatestVersion
                }
                if ($App.VersionStatus -eq 'Ignored') {
                    $Row.Status = 'Ignored'
                } elseif ($App.DiscoveryError -or $null -eq $App.UnknownVersion.Object -or $Row.LatestVersion -eq '0.0') {
                    throw 'Could not determine the latest version.'
                } elseif ($null -ne $App.KnownVersion.Object -and $App.KnownVersion.Object -ge $App.UnknownVersion.Object) {
                    $Row.Status = 'UpToDate'
                } elseif ($DoDownload -and $null -ne $Work.Item('download')) {
                    $Phase = 'Building the package'
                    $App = Invoke-DownloadUnknownVersion -InputObject $App -Settings $Settings
                    if ($null -eq $App -or $App.PackageStatus -notin @('Published', 'AlreadyPublished')) {
                        throw 'No successful packaging result was returned.'
                    }
                    $Row.Status = $App.PackageStatus
                    $Row.PackagePath = $App.PackagePath
                    $Row.Files = @(ConvertTo-VersionCheckFileReport $App.PackageFiles)
                } else {
                    $Row.Status = 'UpdateAvailable'
                }
                if (-not $DoDownload -and -not $SendToTeams -and $Row.Status -eq 'UpdateAvailable') {
                    Write-Output $App
                }
            }
        } catch {
            $Row.Status = 'Failed'
            $ScanFiles = $_.Exception.Data['VersionCheckMalwareScanFiles']
            if ($ScanFiles) {
                $Phase = 'Required malware scan'
                $Row.Files = @(ConvertTo-VersionCheckFileReport $ScanFiles)
            }
            # Errors returned by web clients can embed credentials and signed URLs.
            # The report identifies the failed phase without copying provider errors.
            $Row.Error = "$Phase failed."
            $Failed = $true
            Write-Warning "$($Row.Name): $($Row.Error)"
        }
        if ($CheckAdvisories) {
            try {
                $Row.Advisories = Get-VersionCheckAdvisories -Definition $AdvisoryDefinition -Cache $AdvisoryCache `
                    -KnownVersion $Row.KnownVersion -CandidateVersion $AdvisoryCandidate
            } catch {
                # An optional report lookup must never alter packaging or log provider payloads.
                $Row.Advisories = [pscustomobject]@{
                    Coverage = 'Unknown'; KnownStatus = 'Unknown'; CandidateStatus = 'Unknown'
                    Diagnostic = 'AdvisoryEvaluationFailed'; Findings = @()
                }
            }
        }
        $Rows.Add([pscustomobject]$Row)
        $Severity = if ($Row.Status -eq 'Failed') { '3' } else { '1' }
        $AppName = ($Row.Name -replace '[\r\n]', ' ')
        Write-RunLog -Severity $Severity -Message (('App {0}: {1} {2}' -f $AppName, $Row.Status, $Row.Error).TrimEnd())
    }

    if ($SendToTeams) {
        $RunPhase = 'Preparing the Teams notification'
        $VersionFacts = @(
            foreach ($Row in $Rows) {
                if ($Row.Status -in @('Published', 'AlreadyPublished', 'UpdateAvailable')) {
                    @{ name = $Row.Name; value = "$($Row.LatestVersion) ($($Row.Status))" }
                }
            }
        )
        $ErrorFacts = @(
            foreach ($Row in $Rows) {
                if ($Row.Status -eq 'Failed') { @{ name = $Row.Name; value = $Row.Error } }
            }
        )
        $Versions = @{ activityTitle = 'VersionCheck results'; facts = @(@{ name = 'Application'; value = 'Version and status' }) + $VersionFacts }
        $Errors = if ($ErrorFacts.Count) { @{ activityTitle = 'VersionCheck failures'; facts = $ErrorFacts } }
        try {
            $Body = New-VersionCard -Versions $Versions -SeenErrors $Errors
            Invoke-RestMethod -Method Post -Uri $Webhook -ContentType 'application/json; charset=utf-8' -Body $Body -ErrorAction Stop | Out-Null
            $Run.TeamsStatus = 'Sent'
            Write-RunLog -Severity 1 -Message 'Teams notification sent.'
        } catch {
            $Run.TeamsStatus = 'Failed'
            $Failed = $true
            Write-Warning 'Could not send the Teams notification.'
            Write-RunLog -Severity 3 -Message 'Could not send the Teams notification.'
        }
    }
} catch {
    if (-not $Run.Error) { $Run.Error = "$RunPhase failed." }
    Write-Warning $Run.Error
    Write-RunLog -Severity 3 -Message $Run.Error
    $Failed = $true
} finally {
    if ($StartedTranscript) {
        try { Stop-Transcript | Out-Null } catch { Write-Verbose 'Could not stop the debug transcript.' }
    }
    $ProgressPreference = $SavedProgressPreference
    if ($Run.TeamsStatus -eq 'Pending') { $Run.TeamsStatus = 'Skipped' }
    $Run.Succeeded = -not $Failed
    $Run.FinishedUtc = [DateTime]::UtcNow.ToString('o')
    $Run.Applications = $Rows.ToArray()
    if ($ReportPath) {
        try {
            $ReportFullName = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportPath)
            [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($ReportFullName)) | Out-Null
            [IO.File]::WriteAllText($ReportFullName, ($Run | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
        } catch {
            Write-Warning 'Could not write the VersionCheck JSON report.'
            Write-RunLog -Severity 3 -Message 'Could not write the VersionCheck JSON report.'
            $Failed = $true
        }
    }
    $Status = if ($Failed) { 'Failed' } else { 'Succeeded' }
    $Severity = if ($Failed) { '3' } else { '1' }
    Write-RunLog -Severity $Severity -Message ('VersionCheck end: {0}. Applications: {1}. Teams: {2}.' -f $Status, $Rows.Count, $Run.TeamsStatus)
}
if ($Failed) { exit 1 }
