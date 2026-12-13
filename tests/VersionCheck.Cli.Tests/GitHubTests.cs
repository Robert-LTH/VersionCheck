using System.Net;
using System.Text;
using System.Text.Json;

namespace VersionCheck.Cli;

internal static class GitHubTests
{
    internal static async Task RunAsync()
    {
        const string assetUrl = "https://github.com/acme/app/releases/download/v02.3.4/app-x64.msi";
        var sha256 = new string('a', 64);
        var fixture = MakeRelease("v02.3.4", ("app-x64.msi", assetUrl, $"sha256:{sha256.ToUpperInvariant()}"), ("app-x86.msi", assetUrl, null));
        using var handler = new GitHubFixtureHandler(request =>
        {
            Check(request.RequestUri!.AbsoluteUri == "https://api.github.com/repos/acme/app/releases/latest", "Use the GitHub latest-release REST endpoint.");
            Check(request.Headers.Accept.Any(x => x.MediaType == "application/vnd.github+json"), "Send GitHub media type.");
            Check(request.Headers.UserAgent.Count > 0, "Send a user agent.");
            return MakeResponse(HttpStatusCode.OK, fixture);
        });
        using var http = new HttpClient(handler, disposeHandler: false);
        var source = new GitHubVersionSource(http);
        var result = await source.ResolveAsync(Spec(), CancellationToken.None);
        Check(result.Status == LookupStatus.Found && result.Candidate is not null, "Find an exact GitHub installer.");
        Check(result.Candidate?.DisplayVersion == "02.3.4" && result.Candidate.ComparableVersion == new Version(2, 3, 4), "Preserve leading zeroes for display.");
        Check(result.Candidate?.Installer == new InstallerCandidate("app-x64.msi", assetUrl, sha256), "Extract URL and SHA-256 from the same asset.");
        Check(result.Candidate?.SourceUrl == "https://github.com/acme/app/releases/tag/v02.3.4", "Provenance should point to the selected release.");
        Check(handler.Count == 1, "Resolve all metadata in one request.");
        using var movedHandler = new GitHubFixtureHandler(request =>
        {
            if (request.RequestUri!.AbsolutePath == "/repositories/385065/releases/latest")
                return MakeResponse(HttpStatusCode.OK, fixture);
            var moved = new HttpResponseMessage(HttpStatusCode.MovedPermanently);
            moved.Headers.Location = new Uri("https://api.github.com/repositories/385065/releases/latest");
            return moved;
        });
        using var movedHttp = new HttpClient(movedHandler, disposeHandler: false);
        var movedResult = await new GitHubVersionSource(movedHttp).ResolveAsync(Spec(), default);
        Check(movedResult.Candidate?.Installer?.Sha256 == sha256 && movedHandler.Count == 2,
            "A moved repository must resolve through its numeric GitHub ID.");

        using var externalHandler = new GitHubFixtureHandler(_ =>
        {
            var moved = new HttpResponseMessage(HttpStatusCode.MovedPermanently);
            moved.Headers.Location = new Uri("https://example.test/repositories/385065/releases/latest");
            return moved;
        });
        using var externalHttp = new HttpClient(externalHandler, disposeHandler: false);
        var external = await new GitHubVersionSource(externalHttp).ResolveAsync(Spec(), default);
        Check(external.Diagnostic == "github.invalid_release_redirect" && externalHandler.Count == 1,
            "Do not follow a GitHub API redirect to another host.");

        var missingHash = await source.ResolveAsync(Spec("x86\\.msi$"), CancellationToken.None);
        Check(missingHash.Status == LookupStatus.Found && missingHash.Candidate?.Installer?.Sha256 is null, "Missing digest remains optional.");
        Check((await source.ResolveAsync(Spec("\\.msi$"), CancellationToken.None)).Status == LookupStatus.Ambiguous, "Never pick an ambiguous asset.");
        Check((await source.ResolveAsync(Spec("^none$"), CancellationToken.None)).Status == LookupStatus.NotFound, "No asset match returns NotFound.");
        Check((await source.ResolveAsync(Spec("["), CancellationToken.None)).Status == LookupStatus.InvalidConfiguration, "Invalid asset regex is a configuration error.");
        Check((await source.ResolveAsync(Spec(tagPattern: "(v)(.*)"), CancellationToken.None)).Status == LookupStatus.InvalidConfiguration, "Tag patterns require one capture.");

        var customTag = MakeRelease("release-7.5-windows", ("app-x64.msi", assetUrl, null));
        var custom = await ResolveFixture(customTag, Spec(tagPattern: "^release-([0-9.]+)-windows$"));
        Check(custom.Status == LookupStatus.Found && custom.Candidate?.DisplayVersion == "7.5", "Extract a numeric tag with a custom pattern.");
        var ignored = await ResolveFixture(customTag, Spec(tagPattern: "^release-([0-9.]+)-windows$", ignoreVersion: "1.0; 7.5, 9.0"));
        Check(ignored.Status == LookupStatus.Ignored, "Support ignored versions with multiple delimiters.");
        Check((await ResolveFixture(customTag, Spec())).Status == LookupStatus.Unsupported, "Reject tags that cannot be compared.");
        var onePart = await ResolveFixture(MakeRelease("v3", ("app-x64.msi", assetUrl, null)), Spec());
        Check(onePart.Status == LookupStatus.Found && onePart.Candidate?.DisplayVersion == "3.0", "Normalize one-part versions.");
        Check((await ResolveFixture(MakeRelease("3.4", ("app-x64.msi", assetUrl, "sha256:invalid")), Spec())).Status == LookupStatus.TemporaryFailure, "Do not silently discard malformed SHA-256.");
        Check((await ResolveFixture(MakeRelease("3.4", ("app-x64.msi", "http://example.test/a.msi", null)), Spec())).Status == LookupStatus.TemporaryFailure, "Reject non-HTTPS assets.");
        Check((await ResolveFixture("{", Spec())).Status == LookupStatus.TemporaryFailure, "Malformed JSON is a safe temporary failure.");

        Check((await ResolveFixture("server text", Spec(), HttpStatusCode.NotFound)).Status == LookupStatus.NotFound, "404 classifies as NotFound.");
        Check((await ResolveFixture("server text", Spec(), HttpStatusCode.Forbidden)).Status == LookupStatus.Unsupported, "403 classifies as access denied.");
        var rateLimited = await ResolveFixture("secret response", Spec(), HttpStatusCode.TooManyRequests);
        Check(rateLimited.Status == LookupStatus.TemporaryFailure && rateLimited.Diagnostic == "github.rate_limited", "429 classifies without disclosing response.");
    }

    private static VersionSourceSpec Spec(string filter = "x64\\.msi$", string? tagPattern = null, string? ignoreVersion = null)
    {
        var settings = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["owner"] = "acme",
            ["repository"] = "app",
            ["filter"] = filter,
        };
        if (tagPattern is not null) settings["tagPattern"] = tagPattern;
        if (ignoreVersion is not null) settings["ignoreVersion"] = ignoreVersion;
        return new VersionSourceSpec("github", settings);
    }

    private static async Task<LookupResult> ResolveFixture(string json, VersionSourceSpec spec, HttpStatusCode code = HttpStatusCode.OK)
    {
        using var handler = new GitHubFixtureHandler(_ => MakeResponse(code, json));
        using var http = new HttpClient(handler, disposeHandler: false);
        return await new GitHubVersionSource(http).ResolveAsync(spec, CancellationToken.None);
    }

    private static string MakeRelease(string tag, params (string Name, string Url, string? Digest)[] assets) =>
        JsonSerializer.Serialize(new
        {
            tag_name = tag,
            assets = assets.Select(asset => new { name = asset.Name, browser_download_url = asset.Url, digest = asset.Digest })
        });

    private static HttpResponseMessage MakeResponse(HttpStatusCode status, string json) =>
        new(status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    private sealed class GitHubFixtureHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        public int Count { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            Count++;
            return Task.FromResult(respond(request));
        }
    }
}
