using Microsoft.Extensions.Logging.Abstractions;
using System.Net;
using System.Text;

namespace VersionCheck.Cli;

internal static class DiscoveryTests
{
    internal static async Task RunAsync()
    {
        await OrdersSourcesAndPreservesFailure();
        await RealWebSourceWorksAsFallback();
        await LegacyWebSourceFormatsVersion();
        await AdobeProfilesKeepReleaseTracksSeparate();
        await WebRedirectsStayOnConfiguredHost();
        await DoesNotTryFallbackForIgnoredVersions();
        await TimesOutAndTriesNextSource();
        Console.WriteLine("Version source orchestration tests passed.");
    }

    private static VersionDiscovery With(params IVersionSource[] providers) =>
        new(providers, NullLogger<VersionDiscovery>.Instance);

    private static VersionSourceSpec Spec(string name) => new(name, new Dictionary<string, string>());
    private static VersionRequest Request(params VersionSourceSpec[] sources) => new("Fixture", sources);
    private static LookupResult Found(string raw) =>
        new(LookupStatus.Found, new ReleaseCandidate(raw, Version.Parse(raw), null, "https://example.test/versions"));

    private static async Task OrdersSourcesAndPreservesFailure()
    {
        var early = new Dummy("one", LookupStatus.TemporaryFailure);
        var late = new Dummy("two", LookupStatus.NotFound);
        var report = await With(early, late).DiscoverAsync(Request(Spec("one"), Spec("missing"), Spec("two")), default);
        Check(report.Status == LookupStatus.TemporaryFailure, "A later miss hid an earlier failure.");
        Check(report.Attempts.Select(x => x.Source).SequenceEqual(["one", "missing", "two"]), "Source order changed.");
        Check(report.Attempts[1].Status == LookupStatus.Unsupported, "Unknown provider was not reported.");
    }

    private static async Task RealWebSourceWorksAsFallback()
    {
        using var http = new HttpClient(new PageHandler());
        var early = new Dummy("github", LookupStatus.NotFound);
        var web = new VersionSourceSpec("web-regex", new Dictionary<string, string>
        {
            ["uri"] = "https://example.test/versions?ticket=redact",
            ["pattern"] = "Version: ([0-9.]+)"
        });
        var report = await With(early, new WebRegexVersionSource(http)).DiscoverAsync(Request(Spec("github"), web), default);
        Check(report.Status == LookupStatus.Found && report.Candidate?.DisplayVersion == "01.2.3",
            "Fallback didn't return the original display version.");
        Check(report.Candidate?.ComparableVersion == new Version(1, 2, 3) &&
            report.Candidate?.SourceUrl == "https://example.test/versions", "Fallback version or provenance incorrect.");
        Check(report.Attempts.Select(x => x.Status).SequenceEqual([LookupStatus.NotFound, LookupStatus.Found]),
            "Fallback attempts not included.");
    }

    private static async Task LegacyWebSourceFormatsVersion()
    {
        using var http = new HttpClient(new PageHandler("Build: version-23_4_012"));
        var settings = new Dictionary<string, string>
        {
            ["uri"] = "https://example.test/versions",
            ["patternCount"] = "1",
            ["pattern"] = @"VERSION-([0-9_]+)",
            ["formatPattern"] = @"(\d+)_(\d+)_(\d+)",
            ["formatString"] = "{0}.{1}.{2}"
        };
        var web = new WebRegexVersionSource(http);
        var result = await web.ResolveAsync(new VersionSourceSpec(web.Kind, settings), default);
        Check(result.Status == LookupStatus.Found && result.Candidate?.DisplayVersion == "23.4.012" &&
            result.Candidate.ComparableVersion == new Version(23, 4, 12), "Legacy formatting did not match PowerShell.");
        settings["ignoreVersion"] = "23.4.012";
        result = await web.ResolveAsync(new VersionSourceSpec(web.Kind, settings), default);
        Check(result.Status == LookupStatus.Ignored, "Legacy ignore must run after formatting.");
        settings["formatString"] = "{4}";
        result = await web.ResolveAsync(new VersionSourceSpec(web.Kind, settings), default);
        Check(result.Status == LookupStatus.InvalidConfiguration, "Invalid format was not reported.");
    }

    private static async Task WebRedirectsStayOnConfiguredHost()
    {
        var settings = new Dictionary<string, string>
        {
            ["uri"] = "https://example.test/latest", ["pattern"] = "Version: ([0-9.]+)"
        };
        var spec = new VersionSourceSpec("web-regex", settings);
        using var allowed = new RedirectPageHandler(new Uri("/release?ticket=redact", UriKind.Relative));
        using var allowedHttp = new HttpClient(allowed);
        var released = await new WebRegexVersionSource(allowedHttp).ResolveAsync(spec, default);
        Check(released.Candidate?.SourceUrl == "https://example.test/release" && allowed.Calls == 2,
            "Same-host redirect failed or leaked the query into provenance.");

        using var blocked = new RedirectPageHandler(new Uri("https://elsewhere.test/release"));
        using var blockedHttp = new HttpClient(blocked);
        var rejected = await new WebRegexVersionSource(blockedHttp).ResolveAsync(spec, default);
        Check(rejected.Diagnostic == "version-page-redirect-not-allowed" && blocked.Calls == 1,
            "Unexpected cross-host redirect was followed.");

        using var insecure = new RedirectPageHandler(new Uri("http://example.test/release"));
        using var insecureHttp = new HttpClient(insecure);
        var downgrade = await new WebRegexVersionSource(insecureHttp).ResolveAsync(spec, default);
        Check(downgrade.Diagnostic == "version-page-redirect-not-allowed" && insecure.Calls == 1,
            "HTTPS downgrade was followed.");
    }

    private static async Task AdobeProfilesKeepReleaseTracksSeparate()
    {
        DirectoryInfo? root = new(AppContext.BaseDirectory);
        while (root is not null && !Directory.Exists(Path.Combine(root.FullName, "Applications")))
            root = root.Parent;
        if (root is null) throw new InvalidOperationException("Could not locate application fixtures.");

        var continuous = AppDefinitionReader.Read(Path.Combine(root.FullName, "Applications",
            "Adobe Acrobat Pro DC AutoUpdate", "AppInfo.xml"));
        using var continuousHttp = new HttpClient(new PageHandler("""
            <a href="continuous/mac.html"><span class="std std-ref">26.999.99999 Optional update (macOS-only)</span></a>
            <a href="continuous/next.html"><span class="std std-ref">26.003.22210 Planned update</span></a>
            <a href="classic/older.html"><span class="std std-ref">17.012.30262 Planned update</span></a>
            """));
        var latest = await new WebRegexVersionSource(continuousHttp).ResolveAsync(continuous.Sources.Single(), default);
        Check(latest.Candidate?.DisplayVersion == "26.003.22210", "Continuous must skip Mac-only entries.");

        foreach (var name in new[] { "Adobe Acrobat Reader 2017", "Adobe Acrobat Reader 2017 AutoUpdate" })
        {
            var classic = AppDefinitionReader.Read(Path.Combine(root.FullName, "Applications", name, "AppInfo.xml"));
            using var classicHttp = new HttpClient(new PageHandler("""
                Acrobat2017Upd1701230263.msp
                AcroRdr2017Upd1701230262_MUI.dmg
                AcroRdr2017Upd1701230262_MUI.msp
                """));
            var archived = await new WebRegexVersionSource(classicHttp).ResolveAsync(classic.Sources.Single(), default);
            Check(archived.Candidate?.DisplayVersion == "17.012.30262",
                "Classic 2017 must select the Windows Reader patch, not Acrobat or the Mac package.");
        }
    }

    private static async Task DoesNotTryFallbackForIgnoredVersions()
    {
        var later = new Dummy("later", LookupStatus.TemporaryFailure);
        var result = await With(new Dummy("ignored", LookupStatus.Ignored), later)
            .DiscoverAsync(Request(Spec("ignored"), Spec("later")), default);
        Check(result.Status == LookupStatus.Ignored && later.Calls == 0, "Ignored version was bypassed by fallback.");
    }

    private static async Task TimesOutAndTriesNextSource()
    {
        var discovery = new VersionDiscovery([new Slow(), new Returning()], NullLogger<VersionDiscovery>.Instance,
            TimeSpan.FromMilliseconds(20));
        var result = await discovery.DiscoverAsync(Request(Spec("slow"), Spec("returning")), default);
        Check(result.Status == LookupStatus.Found && result.Attempts[0].Diagnostic == "provider-timeout",
            "Timeout was not visible or blocked a configured fallback.");
    }

    private static void Check(bool truth, string reason)
    {
        if (!truth) throw new Exception(reason);
    }

    private sealed class Dummy(string kind, LookupStatus status) : IVersionSource
    {
        public string Kind => kind;
        public int Calls { get; private set; }

        public Task<LookupResult> ResolveAsync(VersionSourceSpec spec, CancellationToken ct)
        {
            Calls++;
            return Task.FromResult(new LookupResult(status));
        }
    }

    private sealed class Slow : IVersionSource
    {
        public string Kind => "slow";
        public async Task<LookupResult> ResolveAsync(VersionSourceSpec spec, CancellationToken ct)
        {
            await Task.Delay(TimeSpan.FromSeconds(10), ct);
            throw new Exception("Test expected to cancel this source.");
        }
    }

    private sealed class Returning : IVersionSource
    {
        public string Kind => "returning";
        public Task<LookupResult> ResolveAsync(VersionSourceSpec spec, CancellationToken ct) =>
            Task.FromResult(Found("1.2.3"));
    }

    private sealed class RedirectPageHandler(Uri location) : HttpMessageHandler
    {
        public int Calls { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Calls++;
            if (Calls == 1)
            {
                var response = new HttpResponseMessage(HttpStatusCode.Redirect);
                response.Headers.Location = location;
                return Task.FromResult(response);
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("Version: 1.2.3", Encoding.UTF8, "text/plain")
            });
        }
    }

    private sealed class PageHandler(string content = "Version: 01.2.3 available") : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(content, Encoding.UTF8, "text/plain")
            });
    }
}
