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
