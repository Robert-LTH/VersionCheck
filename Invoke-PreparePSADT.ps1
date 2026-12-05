function Global:Invoke-PreparePSADT {
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][string]$PSADTSource
    )

    $SourceScript = Join-Path $PSADTSource 'Deploy-Application.ps1'
    if (-not (Test-Path -LiteralPath $SourceScript -PathType Leaf)) {
        throw 'PSADTSource must contain Deploy-Application.ps1 (PSADT v3).'
    }
    if (-not (Test-Path -LiteralPath $Destination)) {
        Write-LogEntry -Component $MyInvocation.MyCommand -Severity 1 -Value "Creating folder '$Destination'"
        $null = New-Item -Path $Destination -ItemType Directory -ErrorAction Stop
    }
    Get-ChildItem -LiteralPath $PSADTSource -ErrorAction Stop |
        Where-Object Name -ne 'Thumbs.db' |
        Copy-Item -Destination $Destination -Recurse -Exclude 'Thumbs.db' -ErrorAction Stop
}

function Global:Invoke-CompletePSADTDeployment {
    param(
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][System.Xml.XmlElement]$Deployment,
        [Parameter(Mandatory)][string]$ApplicationPath
    )

    $InstallerNodes = @($Deployment.SelectNodes('installer'))
    if ($InstallerNodes.Count -ne 1) { throw 'Deployment must declare exactly one installer.' }
    $Installer = $InstallerNodes[0]
    $Type = $Installer.GetAttribute('type').ToLowerInvariant()
    $Name = $Installer.GetAttribute('file')
    $Pattern = $Installer.GetAttribute('pattern')
    $Arguments = $Installer.GetAttribute('arguments')
    if ($Type -notin @('exe', 'msi')) { throw 'Deployment installer type must be exe or msi.' }
    if ([bool]$Name -eq [bool]$Pattern) { throw 'Specify an installer file or pattern, not both.' }
    if ("$Name$Pattern" -match '[/\\:]|^\.{1,2}$') { throw 'The installer selector must be relative to the Files directory.' }
    if ($Type -eq 'exe' -and [string]::IsNullOrWhiteSpace($Arguments)) {
        throw 'An EXE deployment must declare silent installer arguments.'
    }

    $Files = Join-Path $Destination 'Files'
    $InstallerMatches = @(Get-ChildItem -LiteralPath $Files -File -ErrorAction Stop | Where-Object {
        if ($Name) { $_.Name -ieq $Name } else { $_.Name -like $Pattern }
    })
    if ($InstallerMatches.Count -ne 1) { throw "Installer selector '$Name$Pattern' matched $($InstallerMatches.Count) files; expected one." }
    if ($InstallerMatches[0].Extension -ine ".$Type") { throw "Installer '$($InstallerMatches[0].Name)' does not match type '$Type'." }

    $ScriptPath = Join-Path $Destination 'Deploy-Application.ps1'
    $ScriptText = Get-Content -LiteralPath $ScriptPath -Raw -ErrorAction Stop
    $RuntimePath = Join-Path $Destination 'VersionCheckDeployment'
    if (Test-Path -LiteralPath $RuntimePath) { throw "Reserved PSADT folder already exists: '$RuntimePath'." }

    $Injections = @{
        '## <Perform Pre-Installation tasks here>' = '. (Join-Path $PSScriptRoot ''VersionCheckDeployment/Invoke-Deployment.ps1'') -Phase PreInstall'
        '## <Perform Installation tasks here>' = '. (Join-Path $PSScriptRoot ''VersionCheckDeployment/Invoke-Deployment.ps1'') -Phase Install'
        '## <Perform Post-Installation tasks here>' = '. (Join-Path $PSScriptRoot ''VersionCheckDeployment/Invoke-Deployment.ps1'') -Phase PostInstall'
        '# <Perform Uninstallation tasks here>' = '. (Join-Path $PSScriptRoot ''VersionCheckDeployment/Invoke-Deployment.ps1'') -Phase Uninstall'
    }
    foreach ($Marker in $Injections.Keys) {
        $Regex = '(?m)^([\t ]*)(#+[\t ]*)' + [regex]::Escape(($Marker -replace '^#+\s*','')) + '[\t ]*\r?$'
        $MarkerMatches = [regex]::Matches($ScriptText, $Regex)
        if ($MarkerMatches.Count -ne 1) { throw "Unsupported PSADT v3 template: expected one '$Marker' marker." }
        $Line = $MarkerMatches[0]
        $Insert = $Line.Groups[1].Value + $Injections[$Marker] + "`r`n"
        $ScriptText = $ScriptText.Insert($Line.Index, $Insert)
    }

    $ZeroConfig = '(?im)^([\t ]*)(#+[\t ]*Handle Zero-Config MSI (?:Installations|Uninstallations)[\t ]*\r?)$'
    if ([regex]::Matches($ScriptText, $ZeroConfig).Count -ne 2) {
        throw 'Unsupported PSADT v3 template: expected both Zero-Config MSI markers.'
    }
    $ScriptText = [regex]::Replace($ScriptText, $ZeroConfig, '$1$useDefaultMsi = $false' + "`r`n" + '$1$2')

    $null = New-Item -ItemType Directory -Path $RuntimePath -ErrorAction Stop
    $Manifest = [ordered]@{
        File = $InstallerMatches[0].Name
        Type = $Type
        Arguments = $Arguments
        Hooks = @{}
    }
    foreach ($Phase in @('preInstall', 'postInstall', 'uninstall')) {
        $Nodes = @($Deployment.SelectNodes($Phase))
        if ($Nodes.Count -gt 1) { throw "Only one '$Phase' script may be specified." }
        if ($Nodes.Count -eq 0) { continue }

        $RelativePath = $Nodes[0].GetAttribute('script')
        if ([string]::IsNullOrWhiteSpace($RelativePath) -or [IO.Path]::IsPathRooted($RelativePath) -or $RelativePath -match ':') {
            throw "Hook '$Phase' must be a relative PS1 path."
        }
        $Parts = $RelativePath -split '[/\\]'
        if ($Parts -contains '..' -or $Parts -contains '.' -or $Parts -contains '' -or [IO.Path]::GetExtension($RelativePath) -ine '.ps1') {
            throw "Hook '$Phase' must be a PS1 file beneath the app definition."
        }

        $HookPath = $ApplicationPath
        foreach ($Part in $Parts) {
            $HookPath = Join-Path $HookPath $Part
            $HookItem = Get-Item -LiteralPath $HookPath -ErrorAction Stop
            if ($HookItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Hook '$Phase' cannot traverse a link."
            }
        }
        if ($HookItem.PSIsContainer) { throw "Hook '$Phase' is not a file." }
        $LocalHook = "$Phase.ps1"
        Copy-Item -LiteralPath $HookItem.FullName -Destination (Join-Path $RuntimePath $LocalHook) -ErrorAction Stop
        $Manifest.Hooks[$Phase] = $LocalHook
    }

    $null = Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Templates/Invoke-Deployment.ps1') -Destination $RuntimePath -ErrorAction Stop
    $Manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $RuntimePath 'deployment.json') -Encoding UTF8 -ErrorAction Stop
    # Windows PowerShell v3-era packages need a BOM to read non-ASCII text correctly.
    [IO.File]::WriteAllText($ScriptPath, $ScriptText, [Text.UTF8Encoding]::new($true))
}
