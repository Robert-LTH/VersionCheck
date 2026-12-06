$ErrorActionPreference = 'Stop'
$Root = Join-Path $PSScriptRoot '..'
$Definitions = @(Get-ChildItem -LiteralPath (Join-Path $Root Applications) -Recurse -Filter 'AppInfo.xml' -File)
if (-not $Definitions.Count) { throw 'No application definitions found.' }
foreach ($Definition in $Definitions) {
    $Settings = New-Object System.Xml.XmlReaderSettings
    $Settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $Reader = [System.Xml.XmlReader]::Create($Definition.FullName, $Settings)
    try {
        $Document = New-Object System.Xml.XmlDocument
        $Document.Load($Reader)
        if ($Document.DocumentElement.LocalName -ne 'application' -or
            -not $Document.SelectSingleNode('/application/work') -or
            -not $Document.SelectSingleNode('/application/version/known/pattern')) {
            throw "Incomplete app definition: $($Definition.FullName)"
        }
        foreach ($Download in $Document.SelectNodes('/application/download')) {
            if ($Download.GetAttribute('type') -notin @('', 'regex', 'direct', 'github', 'fosshub', 'sourceforge')) {
                throw "Unsupported download type in $($Definition.FullName)"
            }
            if ($Download.HasAttribute('sha256') -and $Download.GetAttribute('sha256').Trim() -notmatch '\A[0-9a-fA-F]{64}\z') {
                throw "Invalid SHA-256 in $($Definition.FullName)"
            }
        }
    } finally { $Reader.Dispose() }
}
Write-Output "Validated $($Definitions.Count) application definitions."

# Require an explicit WinGet decision for each tracked definition.
$RootPath = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('/', '\')
$Relevant = @(Get-ChildItem -LiteralPath $RootPath -Directory |
    Where-Object Name -in @('Applications', 'WinGet', 'examples') |
    ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Recurse -Filter 'AppInfo.xml' -File })
$Coverage = @(Get-Content -LiteralPath (Join-Path $RootPath 'WinGet/coverage.json') -Raw | ConvertFrom-Json)
$Rows = @{}
$Ids = @{}
foreach ($Entry in $Coverage) {
    if ($Rows.ContainsKey($Entry.app)) { throw "Duplicate WinGet coverage entry: $($Entry.app)" }
    $Rows[$Entry.app] = $Entry
    if ($Entry.status -notin @('mapped', 'not-enabled', 'example-only')) {
        throw "Unrecognised WinGet coverage status: $($Entry.app)"
    }
    if ($Entry.status -eq 'not-enabled' -and [string]::IsNullOrWhiteSpace($Entry.reason)) {
        throw "Missing WinGet coverage reason: $($Entry.app)"
    }
}
foreach ($Definition in $Relevant) {
    $Relative = $Definition.FullName.Substring($RootPath.Length + 1).Replace('\', '/')
    if (-not $Rows.ContainsKey($Relative)) { throw "WinGet coverage is missing: $Relative" }
    $Entry = $Rows[$Relative]
    $MappingPath = Join-Path $Definition.DirectoryName 'winget.json'
    if ($Entry.status -ne 'mapped') {
        if (Test-Path -LiteralPath $MappingPath) { throw "Unreviewed WinGet mapping: $Relative" }
        continue
    }
    $Mapping = Get-Content -LiteralPath $MappingPath -Raw | ConvertFrom-Json
    if ($Mapping.packageId -cne $Entry.packageId -or $Ids.ContainsKey($Mapping.packageId)) {
        throw "Missing or duplicate WinGet package ID: $Relative"
    }
    $Ids[$Mapping.packageId] = $true
    $SchemaSafeSettings = [System.Xml.XmlReaderSettings]::new()
    $SchemaSafeSettings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $MappedReader = [System.Xml.XmlReader]::Create($Definition.FullName, $SchemaSafeSettings)
    try {
        $MappedXml = [System.Xml.XmlDocument]::new()
        $MappedXml.Load($MappedReader)
        $Source = @($MappedXml.DocumentElement.ChildNodes | Where-Object LocalName -eq 'Version' |
            ForEach-Object { $_.SelectNodes('Sources/Source[@type="github"]') })
        if ($Source.Count -ne 1 -or
            "$($Source[0].owner)/$($Source[0].repository)" -cne $Mapping.installer.releaseRepo) {
            throw "WinGet release source does not match the mapping: $Relative"
        }
    } finally { $MappedReader.Dispose() }
}
if ($Rows.Count -ne $Relevant.Count) { throw 'WinGet coverage contains a stale entry.' }
Write-Output "Validated $($Rows.Count) WinGet coverage entries and $($Ids.Count) package mappings."
