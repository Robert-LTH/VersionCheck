using System.Globalization;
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
        spec.Settings.TryGetValue("formatPattern", out var formatPattern);
        spec.Settings.TryGetValue("formatString", out var formatString);
        var hasFormat = !string.IsNullOrWhiteSpace(formatPattern) || !string.IsNullOrWhiteSpace(formatString);
        if (hasFormat && (string.IsNullOrWhiteSpace(formatPattern) || string.IsNullOrWhiteSpace(formatString) ||
                          formatPattern.Length > 4096 || formatString.Length > 512))
            return new LookupResult(LookupStatus.InvalidConfiguration, Diagnostic: "invalid-web-version-format");
        if (!spec.Settings.TryGetValue("uri", out var input) ||
            !Uri.TryCreate(input, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") ||
            !string.IsNullOrEmpty(uri.UserInfo) || !spec.Settings.TryGetValue("pattern", out var pattern) ||
            string.IsNullOrWhiteSpace(pattern) || pattern.Length > 4096)
            return new LookupResult(LookupStatus.InvalidConfiguration, Diagnostic: "invalid-web-source-settings");

        Regex regex;
        Regex? formatter;
        try
        {
            var options = RegexOptions.CultureInvariant;
            if (spec.Settings.ContainsKey("patternCount")) options |= RegexOptions.IgnoreCase;
            var timeout = TimeSpan.FromMilliseconds(500);
            regex = new Regex(pattern, options, timeout);
            formatter = hasFormat ? new Regex(formatPattern!, options | RegexOptions.IgnoreCase, timeout) : null;
        }
        catch (ArgumentException)
        {
            return new LookupResult(LookupStatus.InvalidConfiguration, Diagnostic: "invalid-version-pattern");
        }

        var page = await GetPageAsync(uri, ct);
        if (page.Response is null)
            return new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: page.Diagnostic);
        using var response = page.Response;
        if (response.StatusCode == HttpStatusCode.NotFound)
            return new LookupResult(LookupStatus.NotFound, Diagnostic: "version-page-not-found");
        if (!response.IsSuccessStatusCode)
            return new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: $"version-page-http-{(int)response.StatusCode}");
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
        if (formatter is not null)
        {
            try
            {
                var parts = formatter.Match(raw);
                if (parts.Success && parts.Groups.Count > 1)
                    raw = string.Format(CultureInfo.InvariantCulture, formatString!,
                        parts.Groups.Cast<Group>().Skip(1).Select(part => (object)part.Value).ToArray());
                else if (!Version.TryParse(raw, out _))
                    return new LookupResult(LookupStatus.NotFound, Diagnostic: "version-format-did-not-match");
            }
            catch (FormatException)
            {
                return new LookupResult(LookupStatus.InvalidConfiguration, Diagnostic: "invalid-web-version-format");
            }
            catch (RegexMatchTimeoutException)
            {
                return new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: "version-format-timeout");
            }
        }
        if (spec.Settings.TryGetValue("ignoreVersion", out var ignored) &&
            ignored.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                .Contains(raw, StringComparer.OrdinalIgnoreCase))
            return new LookupResult(LookupStatus.Ignored, Diagnostic: "configured-ignored-version");

        // Legacy recipes use System.Version and add a minor component for a bare integer.
        var numeric = raw.Contains('.') ? raw : $"{raw}.0";
        if (!Version.TryParse(numeric, out var version))
            return new LookupResult(LookupStatus.Unsupported, Diagnostic: "version-not-comparable");
        var link = new UriBuilder(page.Uri) { Query = "", Fragment = "" }.Uri.AbsoluteUri;
        return new LookupResult(LookupStatus.Found, new ReleaseCandidate(raw, version, null, link));
    }

    private async Task<(HttpResponseMessage? Response, Uri Uri, string? Diagnostic)> GetPageAsync(
        Uri uri, CancellationToken ct)
    {
        const int maxRedirects = 4;
        var current = uri;
        for (var hop = 0; ; hop++)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, current);
            request.Headers.UserAgent.ParseAdd("VersionCheck/1.0");
            var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
            if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308))
                return (response, current, null);

            using (response)
            {
                if (hop == maxRedirects) return (null, current, "version-page-redirect-limit");
                if (response.Headers.Location is not Uri location ||
                    !Uri.TryCreate(current, location, out var next))
                    return (null, current, "version-page-invalid-redirect");
                // Do not hand a configured lookup to an unrelated server or downgrade TLS.
                var sameOrigin = next.Scheme == current.Scheme && next.Port == current.Port &&
                                 next.Scheme is "http" or "https";
                var httpsUpgrade = current.Scheme == "http" && current.IsDefaultPort &&
                                   next.Scheme == "https" && next.IsDefaultPort;
                if ((!sameOrigin && !httpsUpgrade) ||
                    !string.Equals(next.IdnHost, uri.IdnHost, StringComparison.OrdinalIgnoreCase) ||
                    !string.IsNullOrEmpty(next.UserInfo))
                    return (null, current, "version-page-redirect-not-allowed");
                current = next;
            }
        }
    }
}
