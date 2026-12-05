function Find-VersionCheckMicrosoftStorePackage {
    param([Parameter(Mandatory)][string]$ProductId)

    $Find = Get-Command -Name 'Microsoft.WinGet.Client\Find-WinGetPackage' -ErrorAction SilentlyContinue
    if (-not $Find) {
        throw 'Microsoft.WinGet.Client is unavailable. Provision it and App Installer on the Windows agent.'
    }
    & $Find -Id $ProductId -Source 'msstore' -MatchOption EqualsCaseInsensitive -ErrorAction Stop
}

function Get-MicrosoftStoreVersion {
    param([Parameter(Mandatory)][string]$ProductId)

    $ProductId = $ProductId.Trim()
    if ($ProductId -notmatch '\A[A-Za-z0-9]{6,32}\z') {
        Write-LogEntry -Severity 2 -Value 'Microsoft Store: expected a Store product ID, not an app name or URL.' | Out-Null
        return
    }

    try {
        $Packages = @(Find-VersionCheckMicrosoftStorePackage -ProductId $ProductId |
            Where-Object { $_.Id -ieq $ProductId })
        if ($Packages.Count -ne 1) {
            Write-LogEntry -Severity 2 -Value "Microsoft Store: expected one catalog entry for '$ProductId'; found $($Packages.Count)." | Out-Null
            return
        }

        # Version is the catalog's DefaultInstallVersion, not a local installed version.
        $Reported = ([string]$Packages[0].Version).Trim()
        $Parsed = $null
        if ($Reported -notmatch '\A[0-9]+(?:\.[0-9]+){1,3}\z' -or
            -not [System.Version]::TryParse($Reported, [ref]$Parsed)) {
            Write-LogEntry -Severity 2 -Value "Microsoft Store: no comparable catalog version for '$ProductId'." | Out-Null
            return
        }

        return $Reported
    } catch {
        Write-LogEntry -Severity 2 -Value "Microsoft Store lookup failed for '$ProductId'. Check App Installer, Microsoft.WinGet.Client and access to 'msstore'." | Out-Null
    }
}
