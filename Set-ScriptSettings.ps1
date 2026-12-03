# Optional configuration helper for installations that still use the registry.
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$RegistryPath = 'Registry::HKEY_LOCAL_MACHINE\Software\VersionCheck',
    [string]$ApplicationShare,
    [string]$XMLFileName,
    [string]$PSADTSource
)

$Names = @('ApplicationShare', 'XMLFileName', 'PSADTSource')
$Provided = @($Names | Where-Object { $PSBoundParameters.ContainsKey($_) })
if (-not $Provided.Count) {
    throw 'Specify at least one of ApplicationShare, XMLFileName or PSADTSource. Teams uses VERSIONCHECK_TEAMS_WEBHOOK_URI.'
}
if ($PSCmdlet.ShouldProcess($RegistryPath, 'Set VersionCheck configuration')) {
    if (-not (Test-Path -LiteralPath $RegistryPath)) {
        New-Item -Path $RegistryPath -Force -ErrorAction Stop | Out-Null
    }
    foreach ($Name in $Provided) {
        Set-ItemProperty -LiteralPath $RegistryPath -Name $Name -Value $PSBoundParameters[$Name] -ErrorAction Stop
    }
}
