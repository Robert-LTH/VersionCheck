function Get-ScriptSettings {
    param(
        [string]$RegistryPath = 'Registry::HKEY_LOCAL_MACHINE\Software\VersionCheck',
        [string]$ConfigPath
    )

    $Settings = [ordered]@{
        ApplicationShare = $null
        XMLFileName = $null
        PSADTSource = $null
        TeamsWebhookUri = $null
        ReportPath = $null
        CheckAdvisories = $false
        MalwareScanProvider = 'None'
        MalwareScanTimeoutSeconds = 120
    }

    if ($ConfigPath) {
        $ConfigFile = Get-Item -LiteralPath $ConfigPath -ErrorAction Stop
        if ($ConfigFile.PSIsContainer) { throw 'ConfigPath must point to a JSON file.' }
        $Raw = Get-Content -LiteralPath $ConfigFile.FullName -Raw -Encoding UTF8 -ErrorAction Stop
        if ($Raw -notmatch '^\s*\{') { throw 'The settings JSON must contain a single object.' }
        try {
            $Config = ConvertFrom-Json -InputObject $Raw -ErrorAction Stop
        } catch {
            throw 'Settings JSON could not be parsed.'
        }
        foreach ($Property in $Config.PSObject.Properties) {
            if ($Property.Name -eq 'CheckAdvisories') {
                if ($Property.Value -isnot [bool]) { throw 'CheckAdvisories must be a Boolean.' }
                $Settings.CheckAdvisories = $Property.Value
                continue
            }
            if ($Property.Name -eq 'MalwareScanProvider') {
                if ($Property.Value -isnot [string] -or $Property.Value -notin @('None', 'Defender')) {
                    throw 'MalwareScanProvider must be None or Defender.'
                }
                $Settings.MalwareScanProvider = $Property.Value
                continue
            }
            if ($Property.Name -eq 'MalwareScanTimeoutSeconds') {
                if (($Property.Value -isnot [int] -and $Property.Value -isnot [long]) -or
                    $Property.Value -lt 1 -or $Property.Value -gt 3600) {
                    throw 'MalwareScanTimeoutSeconds must be an integer from 1 to 3600.'
                }
                $Settings.MalwareScanTimeoutSeconds = [int]$Property.Value
                continue
            }
            if ($Property.Name -notin @('ApplicationShare', 'XMLFileName', 'PSADTSource', 'ReportPath')) {
                throw "Unsupported setting '$($Property.Name)'. Supply Teams credentials through VERSIONCHECK_TEAMS_WEBHOOK_URI."
            }
            if ($null -ne $Property.Value -and $Property.Value -isnot [string]) {
                throw "Setting '$($Property.Name)' must be a string."
            }
            if (-not [string]::IsNullOrWhiteSpace($Property.Value)) {
                if ($Property.Name -in @('ApplicationShare', 'PSADTSource', 'ReportPath') -and -not [IO.Path]::IsPathRooted($Property.Value)) {
                    $Settings[$Property.Name] = Join-Path $ConfigFile.DirectoryName $Property.Value
                } else {
                    $Settings[$Property.Name] = $Property.Value
                }
            }
        }
    }

    # A JSON configuration is portable and must not silently inherit machine-specific values.
    if (-not $ConfigPath -and $RegistryPath -and (Get-PSProvider -PSProvider Registry -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $RegistryPath)) {
        $Legacy = Get-ItemProperty -LiteralPath $RegistryPath -ErrorAction Stop
        foreach ($Name in @('ApplicationShare', 'XMLFileName', 'PSADTSource', 'TeamsWebhookUri')) {
            if (-not $Settings[$Name] -and $Legacy.PSObject.Properties[$Name]) {
                $Settings[$Name] = $Legacy.PSObject.Properties[$Name].Value
            }
        }
    }

    if (-not $Settings.XMLFileName) { $Settings.XMLFileName = 'AppInfo.xml' }
    if ($env:VERSIONCHECK_TEAMS_WEBHOOK_URI) { $Settings.TeamsWebhookUri = $env:VERSIONCHECK_TEAMS_WEBHOOK_URI }
    [pscustomobject]$Settings
}
