$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Invoke-PreparePSADT.ps1"

function Write-LogEntry { param($Component,$Severity,$Value) }
function Execute-Process {
    param($Path,$Parameters)
    $script:Calls.Add([pscustomobject]@{ Type = 'EXE'; Action = 'Install'; Path = $Path; Arguments = $Parameters })
}
function Execute-MSI {
    param($Action,$Path,$AddParameters)
    $script:Calls.Add([pscustomobject]@{ Type = 'MSI'; Action = $Action; Path = $Path; Arguments = $AddParameters })
}
function Assert-Test($Condition,$Message) {
    if (-not $Condition) { throw $Message }
}

$Base = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$null = New-Item -ItemType Directory -Path $Base
try {
    $Source = Join-Path $Base 'Source'
    $AppRoot = Join-Path $Base 'App'
    $null = New-Item -ItemType Directory -Path $Source,$AppRoot
    $SourceScript = Join-Path $Source 'Deploy-Application.ps1'
    # Exercise the marker format of the checked-in PSADT v3 package.
    Copy-Item -LiteralPath "$PSScriptRoot/../Applications/7-Zip/Deploy-Application.ps1" -Destination $SourceScript
    $HookDir = Join-Path $AppRoot 'Hooks'
    $null = New-Item -ItemType Directory -Path $HookDir
    "Set-Content -LiteralPath (Join-Path `$dirFiles 'post-marker') -Value 'post'" |
        Set-Content -LiteralPath (Join-Path $HookDir 'Post.ps1')
    '[void]0' | Set-Content -LiteralPath (Join-Path $HookDir 'Remove.ps1')

    function New-TestStage($Name,[string[]]$InstallerNames) {
        $Stage = Join-Path $Base $Name
        Invoke-PreparePSADT -Destination $Stage -PSADTSource $Source
        $null = New-Item -ItemType Directory -Path (Join-Path $Stage 'Files')
        foreach ($InstallerName in $InstallerNames) {
            'test' | Set-Content -LiteralPath (Join-Path (Join-Path $Stage 'Files') $InstallerName)
        }
        $Stage
    }

    $Stage = New-TestStage 'exe' 'setup x64.exe'
    $OriginalHash = (Get-FileHash -LiteralPath $SourceScript).Hash
    Assert-Test ((Get-FileHash -LiteralPath (Join-Path $Stage 'Deploy-Application.ps1')).Hash -eq $OriginalHash) 'A non-opted-in v3 script must be copied unchanged.'

    $Deployment = ([xml]'<deployment><installer type="exe" pattern="setup*.exe" arguments="/S /D=&quot;C:\Program Files&quot;"/><postInstall script="Hooks/Post.ps1"/><uninstall script="Hooks/Remove.ps1"/></deployment>').DocumentElement
    Invoke-CompletePSADTDeployment -Destination $Stage -Deployment $Deployment -ApplicationPath $AppRoot
    $StagedScript = Join-Path $Stage 'Deploy-Application.ps1'
    Assert-Test ((Get-Content -LiteralPath $StagedScript -Raw) -match 'Invoke-Deployment.ps1') 'Generated script must call the common helper.'
    Assert-Test (([regex]::Matches((Get-Content -LiteralPath $StagedScript -Raw), '\$useDefaultMsi = \$false')).Count -eq 2) 'Disable default auto MSI installation and uninstallation.'
    $Tokens = $null
    $ParseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($StagedScript, [ref]$Tokens, [ref]$ParseErrors)
    Assert-Test ($ParseErrors.Count -eq 0) ('Generated deployment script must parse: ' + ($ParseErrors -join '; '))
    $CommonScript = Join-Path $Stage 'VersionCheckDeployment/Invoke-Deployment.ps1'
    $dirFiles = Join-Path $Stage 'Files'
    $script:Calls = [Collections.Generic.List[object]]::new()
    . $CommonScript -Phase Install
    . $CommonScript -Phase PostInstall
    . $CommonScript -Phase Uninstall
    Assert-Test ($script:Calls.Count -eq 1) 'The EXE installer should run exactly once.'
    Assert-Test ($script:Calls[0].Path -eq (Join-Path $dirFiles 'setup x64.exe')) 'The manifest must select the exact filename, including spaces.'
    Assert-Test ($script:Calls[0].Arguments -eq '/S /D="C:\Program Files"') 'Silent arguments must round trip unchanged.'
    Assert-Test (Test-Path -LiteralPath (Join-Path $dirFiles 'post-marker')) 'Post-install hook should have access to the PSADT variables.'

    $Stage = New-TestStage 'msi' 'test.msi'
    $Deployment = ([xml]'<deployment><installer type="msi" file="test.msi" arguments="ALLUSERS=1"/></deployment>').DocumentElement
    Invoke-CompletePSADTDeployment -Destination $Stage -Deployment $Deployment -ApplicationPath $AppRoot
    $CommonScript = Join-Path $Stage 'VersionCheckDeployment/Invoke-Deployment.ps1'
    $dirFiles = Join-Path $Stage 'Files'
    $script:Calls.Clear()
    . $CommonScript -Phase Install
    . $CommonScript -Phase Uninstall
    Assert-Test ($script:Calls.Count -eq 2 -and $script:Calls[0].Action -eq 'Install' -and $script:Calls[1].Action -eq 'Uninstall') 'An MSI should install and uninstall using PSADT.'
    Assert-Test ($script:Calls[0].Arguments -eq 'ALLUSERS=1') 'MSI properties must be added to the toolkit default parameters.'

    foreach ($Case in @(
        @{ Name = 'no-match'; Files = @('notes.txt'); Xml = '<deployment><installer type="exe" pattern="setup*.exe" arguments="/S"/></deployment>'; Error = 'matched 0 files' }
        @{ Name = 'ambiguous'; Files = @('setup1.exe','setup2.exe'); Xml = '<deployment><installer type="exe" pattern="setup*.exe" arguments="/S"/></deployment>'; Error = 'matched 2 files' }
        @{ Name = 'traversal'; Files = @('setup.exe'); Xml = '<deployment><installer type="exe" file="setup.exe" arguments="/S"/><postInstall script="../outside.ps1"/></deployment>'; Error = 'beneath the app definition' }
    )) {
        $Stage = New-TestStage $Case.Name $Case.Files
        $Failure = $null
        try {
            Invoke-CompletePSADTDeployment -Destination $Stage -Deployment ([xml]$Case.Xml).DocumentElement -ApplicationPath $AppRoot
        } catch { $Failure = $_ }
        Assert-Test ($Failure -and $Failure.Exception.Message -match $Case.Error) "Expected rejection for $($Case.Name), got: $Failure"
    }

    Write-Output 'PSADT template tests passed.'
}
finally {
    Remove-Item -LiteralPath $Base -Recurse -Force
}
