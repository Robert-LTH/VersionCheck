using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace VersionCheck.Cli;

public sealed class GitHubVersionSource(HttpClient http) : IVersionSource
{
    private static readonly TimeSpan RegexTimeout = TimeSpan.FromSeconds(2);
    private const int MaxResponseBytes = 4 * 1024 * 1024;
    public string Kind => "github";

    public async Task<LookupResult> ResolveAsync(VersionSourceSpec spec, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var owner = GetSetting(spec, "owner").Trim();
        var repository = GetSetting(spec, "repository").Trim();
        var filter = GetSetting(spec, "filter");
        var tagPattern = GetSetting(spec, "tagPattern");
        if (!IsValidOwner(owner) || !IsValidRepository(repository) || filter.Length == 0)
            return new(LookupStatus.InvalidConfiguration, Diagnostic: "github.invalid_settings");

        Regex assetRegex;
        Regex? tagRegex = null;
        try
        {
            assetRegex = new(filter, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, RegexTimeout);
            if (tagPattern.Length != 0)
            {
                tagRegex = new(tagPattern, RegexOptions.CultureInvariant, RegexTimeout);
                if (tagRegex.GetGroupNumbers().Length != 2)
                    return new(LookupStatus.InvalidConfiguration, Diagnostic: "github.invalid_tag_pattern");
            }
        }
        catch (ArgumentException)
        {
            return new(LookupStatus.InvalidConfiguration, Diagnostic: "github.invalid_regex");
        }

        var endpoint = new Uri($"https://api.github.com/repos/{owner}/{repository}/releases/latest");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        try
        {
            using var first = await FetchLatestAsync(endpoint, timeout.Token);
            if ((int)first.StatusCode is 301 or 302 or 307 or 308)
            {
                if (!TryResolveRepositoryRedirect(endpoint, first.Headers.Location, out var redirected))
                    return new(LookupStatus.TemporaryFailure, Diagnostic: "github.invalid_release_redirect");

                using var second = await FetchLatestAsync(redirected!, timeout.Token);
                return await ReadResponseAsync(second, owner, repository, assetRegex, tagRegex,
                    GetSetting(spec, "ignoreVersion"), timeout.Token);
            }
            return await ReadResponseAsync(first, owner, repository, assetRegex, tagRegex,
                GetSetting(spec, "ignoreVersion"), timeout.Token);

        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.timeout");
        }
        catch (HttpRequestException)
        {
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.network_or_response_size");
        }
        catch (IOException)
        {
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.response_read_failure");
        }
        catch (JsonException)
        {
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.invalid_response");
        }
        catch (RegexMatchTimeoutException)
        {
            return new(LookupStatus.InvalidConfiguration, Diagnostic: "github.regex_timeout");
        }
    }

    private async Task<HttpResponseMessage> FetchLatestAsync(Uri endpoint, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, endpoint);
        request.Headers.UserAgent.ParseAdd("VersionCheck/1.0");
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/vnd.github+json"));
        return await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
    }

    private static bool TryResolveRepositoryRedirect(Uri endpoint, Uri? location, out Uri? redirect)
    {
        redirect = null;
        if (location is null || !Uri.TryCreate(endpoint, location, out var target) ||
            target.Scheme != "https" || target.IdnHost != "api.github.com" || !target.IsDefaultPort ||
            target.UserInfo.Length != 0 || target.Query.Length != 0 || target.Fragment.Length != 0)
            return false;
        // GitHub redirects transferred repositories to their stable numeric ID.
        var parts = target.AbsolutePath.Split('/');
        if (parts.Length != 5 || parts[1] != "repositories" || parts[2].Length == 0 ||
            !parts[2].All(char.IsAsciiDigit) || parts[3] != "releases" || parts[4] != "latest")
            return false;
        redirect = target;
        return true;
    }

    private static async Task<LookupResult> ReadResponseAsync(HttpResponseMessage response, string owner,
        string repository, Regex assetRegex, Regex? tagRegex, string ignoreVersion, CancellationToken ct)
    {
        if (!response.IsSuccessStatusCode) return ClassifyHttpFailure(response);
        await response.Content.LoadIntoBufferAsync(MaxResponseBytes, ct);
        await using var body = await response.Content.ReadAsStreamAsync(ct);
        using var json = await JsonDocument.ParseAsync(body, cancellationToken: ct);
        return ReadRelease(json.RootElement, owner, repository, assetRegex, tagRegex, ignoreVersion);
    }

    private static LookupResult ReadRelease(JsonElement release, string owner, string repository,
        Regex assetRegex, Regex? tagRegex, string ignoreList)
    {
        var tag = ReadString(release, "tag_name");
        if (string.IsNullOrWhiteSpace(tag))
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.missing_release_tag");

        var displayVersion = tag;
        if (tagRegex is not null)
        {
            var match = tagRegex.Match(tag);
            var capture = match.Groups[tagRegex.GetGroupNumbers()[1]];
            if (!match.Success || !capture.Success)
                return new(LookupStatus.Unsupported, Diagnostic: "github.unmatched_release_tag");
            displayVersion = capture.Value;
        }
        else if (tag.Length > 1 && (tag[0] is 'v' or 'V') && char.IsAsciiDigit(tag[1]))
        {
            displayVersion = tag[1..];
        }

        if (displayVersion.Length != 0 && displayVersion.All(char.IsAsciiDigit))
            displayVersion += ".0";
        if (!displayVersion.All(c => char.IsAsciiDigit(c) || c == '.') ||
            !Version.TryParse(displayVersion, out var comparableVersion))
            return new(LookupStatus.Unsupported, Diagnostic: "github.non_numeric_release_tag");

        if (ignoreList.Split([';', ',', '\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Contains(displayVersion, StringComparer.OrdinalIgnoreCase))
            return new(LookupStatus.Ignored, Diagnostic: "github.ignored_release");

        if (!release.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array)
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.invalid_assets");

        JsonElement? selected = null;
        foreach (var asset in assets.EnumerateArray())
        {
            var name = ReadString(asset, "name");
            if (string.IsNullOrWhiteSpace(name) || !assetRegex.IsMatch(name))
                continue;
            if (selected is not null)
                return new(LookupStatus.Ambiguous, Diagnostic: "github.multiple_matching_assets");
            selected = asset;
        }
        if (selected is null)
            return new(LookupStatus.NotFound, Diagnostic: "github.no_matching_asset");

        var selectedAsset = selected.Value;
        var nameResult = ReadString(selectedAsset, "name")!;
        var url = ReadString(selectedAsset, "browser_download_url");
        if (!Uri.TryCreate(url, UriKind.Absolute, out var installerUri) ||
            installerUri.Scheme != Uri.UriSchemeHttps || installerUri.Host.Length == 0 ||
            installerUri.UserInfo.Length != 0 || installerUri.Fragment.Length != 0)
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.invalid_asset_url");

        string? sha256 = null;
        var digest = ReadString(selectedAsset, "digest");
        if (digest is not null && digest.StartsWith("sha256:", StringComparison.OrdinalIgnoreCase))
        {
            sha256 = digest["sha256:".Length..];
            if (sha256.Length != 64 || !sha256.All(char.IsAsciiHexDigit))
                return new(LookupStatus.TemporaryFailure, Diagnostic: "github.invalid_asset_digest");
            sha256 = sha256.ToLowerInvariant();
        }
        var releaseUrl = $"https://github.com/{owner}/{repository}/releases/tag/{Uri.EscapeDataString(tag)}";
        return new(LookupStatus.Found,
            new ReleaseCandidate(displayVersion, comparableVersion, new InstallerCandidate(nameResult, installerUri.AbsoluteUri, sha256), releaseUrl));
    }

    private static LookupResult ClassifyHttpFailure(HttpResponseMessage response)
    {
        if (response.StatusCode is HttpStatusCode.NotFound or HttpStatusCode.Gone)
            return new(LookupStatus.NotFound, Diagnostic: "github.release_not_found");

        if (response.StatusCode == HttpStatusCode.TooManyRequests ||
            response.Headers.RetryAfter is not null ||
            (response.StatusCode == HttpStatusCode.Forbidden &&
             response.Headers.TryGetValues("X-RateLimit-Remaining", out var values) && values.Contains("0")))
            return new(LookupStatus.TemporaryFailure, Diagnostic: "github.rate_limited");

        if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
            return new(LookupStatus.Unsupported, Diagnostic: "github.access_denied");

        return new(LookupStatus.TemporaryFailure, Diagnostic: "github.http_failure");
    }

    private static string GetSetting(VersionSourceSpec spec, string name) =>
        spec.Settings.TryGetValue(name, out var value) ? value : string.Empty;

    private static bool IsValidOwner(string owner) =>
        owner.Length is > 0 and <= 100 && char.IsAsciiLetterOrDigit(owner[0]) &&
        owner.All(c => char.IsAsciiLetterOrDigit(c) || c == '-');

    private static bool IsValidRepository(string repository) =>
        repository.Length is > 0 and <= 100 && repository is not ("." or "..") &&
        repository.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_' or '.');

    private static string? ReadString(JsonElement obj, string property) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(property, out var value) &&
        value.ValueKind == JsonValueKind.String ? value.GetString() : null;
}
