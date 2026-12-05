param(
    [Parameter(Mandatory)]
    [ValidateSet('PreInstall', 'Install', 'PostInstall', 'Uninstall')]
    [string]$Phase
)

$VCPlan = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'deployment.json') -Encoding UTF8 -Raw -ErrorAction Stop |
    ConvertFrom-Json -ErrorAction Stop
$VCInstaller = Join-Path $dirFiles $VCPlan.File
switch ($Phase) {
    'Install' {
        if (-not (Test-Path -LiteralPath $VCInstaller -PathType Leaf)) {
            throw "VersionCheck installer not found: '$VCInstaller'."
        }
        if ($VCPlan.Type -eq 'msi') {
            $VCParameters = @{ Action = 'Install'; Path = $VCInstaller }
            if ($VCPlan.Arguments) { $VCParameters.AddParameters = $VCPlan.Arguments }
            Execute-MSI @VCParameters
        } else {
            Execute-Process -Path $VCInstaller -Parameters $VCPlan.Arguments
        }
    }
    'Uninstall' {
        if ($VCPlan.Hooks.uninstall) {
            . (Join-Path $PSScriptRoot $VCPlan.Hooks.uninstall)
        } elseif ($VCPlan.Type -eq 'msi') {
            if (-not (Test-Path -LiteralPath $VCInstaller -PathType Leaf)) {
                throw "VersionCheck MSI not found: '$VCInstaller'."
            }
            Execute-MSI -Action Uninstall -Path $VCInstaller
        } else {
            throw 'No uninstall hook was configured for this EXE package.'
        }
    }
    default {
        $VCHookProperty = $VCPlan.Hooks.PSObject.Properties[$Phase]
        if ($VCHookProperty) { . (Join-Path $PSScriptRoot $VCHookProperty.Value) }
    }
}
