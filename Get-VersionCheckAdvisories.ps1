function ConvertTo-CurlAdvisoryVersion {
    param([string]$Text)
    # The vendor's historical boundaries include two-component releases.
    # Do not silently drop Windows build numbers, prerelease or vendor suffixes.
    if ($Text -cnotmatch '\A(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8}))?\z' -or
        $Text -in @('0.0', '0.0.0')) { return }
    if ($Text.Split('.').Count -eq 2) { $Text += '.0' }
    [version]$Text
}

function Read-CurlAdvisoryFeed {
    # Fixed public endpoint. No application/version data or artifacts are sent.
    $Handler = [Net.Http.HttpClientHandler]::new()
    $Handler.AllowAutoRedirect = $false
    $Handler.UseCookies = $false
    $Handler.UseDefaultCredentials = $false
    $Client = [Net.Http.HttpClient]::new($Handler)
    $Client.DefaultRequestHeaders.UserAgent.ParseAdd('VersionCheck/1.0')
    $Client.DefaultRequestHeaders.Accept.ParseAdd('application/json')
    $Cts = [Threading.CancellationTokenSource]::new([timespan]::FromSeconds(10))
    $Response = $null
    $Stream = $null
    $Memory = [IO.MemoryStream]::new()
    $Limit = 2MB
    try {
        $Response = $Client.GetAsync('https://curl.se/docs/vuln.json',
            [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $Cts.Token).GetAwaiter().GetResult()
        if (-not $Response.IsSuccessStatusCode -or $Response.Content.Headers.ContentLength -gt $Limit) {
            throw 'Advisory feed rejected.'
        }
        $Stream = $Response.Content.ReadAsStreamAsync($Cts.Token).GetAwaiter().GetResult()
        $Buffer = [byte[]]::new(8192)
        while (($Count = $Stream.ReadAsync($Buffer, 0, $Buffer.Length, $Cts.Token).GetAwaiter().GetResult()) -gt 0) {
            if ($Memory.Length + $Count -gt $Limit) { throw 'Advisory feed too large.' }
            $Memory.Write($Buffer, 0, $Count)
        }
        [Text.UTF8Encoding]::new($false, $true).GetString($Memory.ToArray())
    } finally {
        if ($Stream) { $Stream.Dispose() }
        if ($Response) { $Response.Dispose() }
        $Memory.Dispose()
        $Cts.Dispose()
        $Client.Dispose()
    }
}

function ConvertFrom-CurlAdvisoryFeed {
    param([Parameter(Mandatory)][string]$Json)
    $Records = ConvertFrom-Json -InputObject $Json -AsHashtable -NoEnumerate -Depth 20 -ErrorAction Stop
    if ($Records -isnot [array] -or $Records.Count -eq 0 -or $Records.Count -gt 2000) {
        throw 'Invalid advisory feed.'
    }
    $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Record in $Records) {
        if ($Record -isnot [Collections.IDictionary] -or $Record.database_specific.package -cne 'curl' -or
            $Record.database_specific.affects -cnotin @('lib', 'tool', 'both')) { throw 'Unrecognized advisory product.' }
        if ($Record.withdrawn) { continue }
        $Ids = @($Record.aliases | Where-Object { $_ -is [string] -and $_ -cmatch '\ACVE-[0-9]{4}-[0-9]{4,12}\z' })
        if ($Ids.Count -ne 1 -or $Record.id -cne "CURL-$($Ids[0])" -or -not $Seen.Add($Ids[0])) {
            throw 'Unrecognized or duplicate advisory identity.'
        }
        $Modified = [datetimeoffset]::MinValue
        if ($Record.modified -is [datetime]) {
            $Modified = [datetimeoffset]::new($Record.modified)
        } elseif ($Record.modified -is [datetimeoffset]) {
            $Modified = $Record.modified
        } elseif (-not [datetimeoffset]::TryParse([string]$Record.modified, [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Modified)) {
            throw 'Invalid advisory date.'
        }
        $Intervals = [Collections.Generic.List[object]]::new()
        foreach ($Affected in @($Record.affected)) {
            $VersionRanges = @($Affected.ranges | Where-Object { $_.type -ceq 'SEMVER' })
            if ($VersionRanges.Count -eq 0) { throw 'Advisory has no supported version intervals.' }
            foreach ($Range in $VersionRanges) {
                $Start = $null
                $StartText = $null
                $Prior = $null
                if (@($Range.events).Count -eq 0) { throw 'Empty advisory range.' }
                foreach ($Event in @($Range.events)) {
                    if ($Event -isnot [Collections.IDictionary] -or $Event.Count -ne 1) { throw 'Invalid advisory range event.' }
                    $Kind = @($Event.Keys)[0]
                    $Text = $Event[$Kind]
                    if ($Text -isnot [string]) { throw 'Invalid advisory boundary.' }
                    if ($Kind -ceq 'introduced') {
                        if ($null -ne $Start) { throw 'Overlapping advisory range.' }
                        $Start = if ($Text -ceq '0') { [version]'0.0.0' } else { ConvertTo-CurlAdvisoryVersion $Text }
                        if ($null -eq $Start -or ($null -ne $Prior -and $Start -lt $Prior)) { throw 'Invalid range start.' }
                        $StartText = $Text
                        continue
                    }
                    $End = ConvertTo-CurlAdvisoryVersion $Text
                    if ($Kind -cnotin @('fixed', 'last_affected', 'limit') -or $null -eq $Start -or
                        $null -eq $End -or $End -lt $Start) {
                        throw 'Invalid range end.'
                    }
                    $Intervals.Add([pscustomobject]@{
                        Start = $Start; End = $End; StartText = $StartText
                        EndText = $Text; EndKind = $Kind
                    })
                    $Prior = $End
                    $Start = $null
                }
                if ($null -ne $Start) {
                    $Intervals.Add([pscustomobject]@{
                        Start = $Start; End = $null; StartText = $StartText; EndText = $null; EndKind = 'open'
                    })
                }
            }
        }
        if ($Intervals.Count -eq 0) { throw 'No supported versions for advisory.' }
        [pscustomobject]@{
            Cve = $Ids[0]
            Url = "https://curl.se/docs/$($Ids[0]).html"
            Component = $Record.database_specific.affects
            SourceModifiedUtc = $Modified.UtcDateTime.ToString('o')
            Intervals = $Intervals.ToArray()
        }
    }
}

function Test-CurlAdvisoryInterval {
    param([version]$Version, $Range)
    ($null -ne $Version -and $Version -ge $Range.Start -and (
        $null -eq $Range.End -or $Version -lt $Range.End -or
        ($Range.EndKind -ceq 'last_affected' -and $Version -eq $Range.End)))
}

function Get-VersionCheckAdvisories {
    param(
        [xml]$Definition,
        [string]$KnownVersion,
        [string]$CandidateVersion,
        [Parameter(Mandatory)][hashtable]$Cache
    )
    $Result = [ordered]@{
        Provider = $null; Product = $null; Source = $null; RetrievedUtc = $null
        MatchConfidence = $null; Diagnostic = $null; Coverage = 'Unknown'
        KnownStatus = 'Unknown'; CandidateStatus = 'Unknown'; Findings = @()
    }
    if ($null -eq $Definition) { $Result.Diagnostic = 'DefinitionUnavailable'; return [pscustomobject]$Result }
    $Mappings = $Definition.SelectNodes('/application/advisory')
    if ($Mappings.Count -ne 1) {
        $Result.Diagnostic = if ($Mappings.Count -eq 0) { 'UnmappedProduct' } else { 'AmbiguousMapping' }
        return [pscustomobject]$Result
    }
    $Provider = $Mappings[0].GetAttribute('provider')
    $Product = $Mappings[0].GetAttribute('product')
    if ($Provider -cne 'curl' -or $Product -cnotin @('curl/curl', 'curl/libcurl')) {
        $Result.Diagnostic = 'UnsupportedMapping'
        return [pscustomobject]$Result
    }
    $Result.Provider = 'curl'
    $Result.Product = $Product
    $Result.Source = 'https://curl.se/docs/vuln.json'
    $Result.MatchConfidence = 'ExplicitUpstreamProduct'
    $Known = ConvertTo-CurlAdvisoryVersion $KnownVersion
    $Candidate = ConvertTo-CurlAdvisoryVersion $CandidateVersion
    if ($null -eq $Known -and $null -eq $Candidate) {
        $Result.Diagnostic = 'UnsupportedOrMissingVersions'
        return [pscustomobject]$Result
    }
    if (-not $Cache.ContainsKey('curl')) {
        try {
            $Json = Read-CurlAdvisoryFeed
            $Parsed = @(ConvertFrom-CurlAdvisoryFeed $Json)
            if ($Parsed.Count -eq 0) { throw 'No active advisories.' }
            $Cache['curl'] = @{ Advisories = $Parsed; RetrievedUtc = [datetime]::UtcNow.ToString('o') }
        } catch {
            # No exception text or response payload in reports and no retries per app.
            $Cache['curl'] = @{ Advisories = $null; RetrievedUtc = $null }
        }
    }
    $Feed = $Cache['curl']
    if (-not $Feed.Advisories) {
        $Result.Diagnostic = 'ProviderUnavailableOrInvalid'
        return [pscustomobject]$Result
    }
    $Result.RetrievedUtc = $Feed.RetrievedUtc
    $Result.Coverage = if ($null -eq $Known -or $null -eq $Candidate) { 'Partial' } else { 'Queried' }
    if ($null -eq $Known -or $null -eq $Candidate) { $Result.Diagnostic = 'UnsupportedOrMissingVersion' }
    if ($null -ne $Known) { $Result.KnownStatus = 'NoMatchingAdvisory' }
    if ($null -ne $Candidate) { $Result.CandidateStatus = 'NoMatchingAdvisory' }
    $Findings = [Collections.Generic.List[object]]::new()
    foreach ($Advisory in $Feed.Advisories) {
        if ($Product -ceq 'curl/libcurl' -and $Advisory.Component -ceq 'tool') { continue }
        $KnownHits = @($Advisory.Intervals | Where-Object { Test-CurlAdvisoryInterval $Known $_ })
        $NewHits = @($Advisory.Intervals | Where-Object { Test-CurlAdvisoryInterval $Candidate $_ })
        if (-not ($KnownHits.Count -or $NewHits.Count)) { continue }
        if ($KnownHits.Count) { $Result.KnownStatus = 'Affected' }
        if ($NewHits.Count) { $Result.CandidateStatus = 'Affected' }
        $Fixes = @()
        if ($null -ne $Candidate -and -not $NewHits.Count -and $KnownHits.Count) {
            $Fixes = @($KnownHits | Where-Object { $_.EndKind -ceq 'fixed' -and $Candidate -ge $_.End } |
                ForEach-Object EndText | Sort-Object -Unique)
        }
        $Findings.Add([pscustomobject][ordered]@{
            Cve = $Advisory.Cve
            AdvisoryUrl = $Advisory.Url
            Component = $Advisory.Component
            SourceModifiedUtc = $Advisory.SourceModifiedUtc
            KnownStatus = if ($KnownHits.Count) { 'Affected' } elseif ($null -eq $Known) { 'Unknown' } else { 'NotAffectedAccordingToSource' }
            CandidateStatus = if ($NewHits.Count) { 'Affected' } elseif ($null -eq $Candidate) { 'Unknown' } elseif ($Fixes.Count) { 'FixedAccordingToSource' } else { 'NotAffectedAccordingToSource' }
            FixedVersions = $Fixes
            Ranges = @($Advisory.Intervals | ForEach-Object {
                [pscustomobject]@{ Introduced = $_.StartText; End = $_.EndText; EndKind = $_.EndKind }
            })
        })
    }
    $Result.Findings = @($Findings.ToArray() | Sort-Object Cve)
    [pscustomobject]$Result
}
