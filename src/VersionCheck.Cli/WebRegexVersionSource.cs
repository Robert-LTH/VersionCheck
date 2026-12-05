using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace VersionCheck.Cli;

internal sealed class WebRegexVersionSource(HttpClient http) : IVersionSource
{
    private const int BodyLimit = 1024 * 1024;
    public string Kind => "web-regex";

    public async Task<LookupResult> ResolveAsync(VersionSourceSpec spec, CancellationToken ct)
    {
        if (spec.Settings.TryGetValue("patternCount", out var count) && count != "1")
            return new LookupResult(LookupStatus.Unsupported, Diagnostic: "multi-step-web-lookup-not-in-pilot");
        if ((spec.Settings.TryGetValue("formatPattern", out var formatPattern) && !string.IsNullOrWhiteSpace(formatPattern)) ||
            (spec.Settings.TryGetValue("formatString", out var formatString) && !string.IsNullOrWhiteSpace(formatString)))
            return new LookupResult(LookupStatus.Unsupported, Diagnostic: "legacy-web-version-format-not-in-pilot");
        if (!spec.Settings.TryGetValue("uri", out var input) ||
            !Uri.TryCreate(input, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") ||
            !string.IsNullOrEmpty(uri.UserInfo) || !spec.Settings.TryGetValue("pattern", out var pattern) ||
            string.IsNullOrWhiteSpace(pattern) || pattern.Length > 4096)
            return new LookupResult(LookupStatus.InvalidConfiguration, Diagnostic: "invalid-web-source-settings");

        Regex regex;
        try { regex = new Regex(pattern, RegexOptions.CultureInvariant, TimeSpan.FromMilliseconds(500)); }
        catch (ArgumentException) { return new LookupResult(LookupStatus.InvalidConfiguration, Diagnostic: "invalid-version-pattern"); }

        using var request = new HttpRequestMessage(HttpMethod.Get, uri);
        request.Headers.UserAgent.ParseAdd("VersionCheck/1.0");
        using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        if (response.StatusCode == HttpStatusCode.NotFound)
            return new LookupResult(LookupStatus.NotFound, Diagnostic: "version-page-not-found");
        if (!response.IsSuccessStatusCode)
            return new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: "version-page-unavailable");
        if (response.Content.Headers.ContentLength > BodyLimit)
            return new LookupResult(LookupStatus.Unsupported, Diagnostic: "version-page-too-large");

        using var body = new MemoryStream();
        await using var stream = await response.Content.ReadAsStreamAsync(ct);
        var buffer = new byte[8192];
        while (true)
        {
            int read = await stream.ReadAsync(buffer.AsMemory(0, Math.Min(buffer.Length, BodyLimit + 1 - (int)body.Length)), ct);
            if (read == 0) break;
            body.Write(buffer, 0, read);
            if (body.Length > BodyLimit)
                return new LookupResult(LookupStatus.Unsupported, Diagnostic: "version-page-too-large");
        }

        Match match;
        try { match = regex.Match(Encoding.UTF8.GetString(body.GetBuffer(), 0, (int)body.Length)); }
        catch (RegexMatchTimeoutException) { return new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: "version-pattern-timeout"); }
        if (!match.Success)
            return new LookupResult(LookupStatus.NotFound, Diagnostic: "version-pattern-did-not-match");
        var raw = match.Groups[^1].Value.Trim();
        if (spec.Settings.TryGetValue("ignoreVersion", out var ignored) &&
            ignored.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                .Contains(raw, StringComparer.OrdinalIgnoreCase))
            return new LookupResult(LookupStatus.Ignored, Diagnostic: "configured-ignored-version");

        // Legacy recipes use System.Version and add a minor component for a bare integer.
        var numeric = raw.Contains('.') ? raw : $"{raw}.0";
        if (!Version.TryParse(numeric, out var version))
            return new LookupResult(LookupStatus.Unsupported, Diagnostic: "version-not-comparable");
        var link = new UriBuilder(uri) { Query = "", Fragment = "" }.Uri.AbsoluteUri;
        return new LookupResult(LookupStatus.Found, new ReleaseCandidate(raw, version, null, link));
    }
}
