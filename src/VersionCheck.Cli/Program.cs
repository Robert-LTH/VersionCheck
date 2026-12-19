using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Extensions.Logging;

namespace VersionCheck.Cli;

public static partial class Program
{
    private static readonly JsonSerializerOptions ReportJson = new(JsonSerializerDefaults.Web)
    {
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) }
    };

    private const string Usage = "Usage: VersionCheck.Cli discover --app <AppInfo.xml> [--github-fixture <release.json>]\n       VersionCheck.Cli discover --apps <directory> [--format text|jsonl] [--github-fixture <release.json>]";

    public static async Task<int> Main(string[] args)
    {
        if (args is ["--help"] or ["-h"])
        {
            Console.WriteLine(Usage);
            return 0;
        }

        if (args.Length > 0 && args[0] == "discover" &&
            args.Skip(1).Where((_, index) => index % 2 == 0).Contains("--apps"))
            return await DiscoverCatalogAsync(args);

        // Standard JSON logging on stderr. stdout is a single versioned report.
        using var loggerFactory = LoggerFactory.Create(builder => builder
            .SetMinimumLevel(LogLevel.Information)
            .AddJsonConsole(options =>
            {
                options.TimestampFormat = "yyyy-MM-ddTHH:mm:ss.fffZ";
                options.UseUtcTimestamp = true;
            })
            .AddConsole(options => { options.FormatterName = "json"; options.LogToStandardErrorThreshold = LogLevel.Trace; }));
        var log = loggerFactory.CreateLogger("VersionCheck.Cli");
        if (!TryParse(args, out var appPath, out var githubFixture))
        {
            log.LogError(new EventId(1000, "InvalidArguments"), "{Usage}", Usage);
            Write(new DiscoveryReport(1, "", LookupStatus.InvalidConfiguration, null,
                [new LookupAttempt("configuration", LookupStatus.InvalidConfiguration, "invalid-arguments")]));
            return 2;
        }

        using var stop = new CancellationTokenSource();
        ConsoleCancelEventHandler handler = (_, e) => { e.Cancel = true; stop.Cancel(); };
        Console.CancelKeyPress += handler;
        using var overallTimeout = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
        overallTimeout.CancelAfter(TimeSpan.FromSeconds(60));

        try
        {
            var definition = AppDefinitionReader.Read(appPath!);
            using var http = CreateHttpClient(githubFixture);

            var discovery = VersionDiscoveryFor(http, loggerFactory.CreateLogger<VersionDiscovery>());
            log.LogInformation(new EventId(1002, "DiscoveryStarted"),
                "Starting version discovery with {SourceCount} source(s); fixture mode {FixtureMode}",
                definition.Sources.Count, githubFixture is not null);
            var report = await discovery.DiscoverAsync(definition, overallTimeout.Token);
            log.LogInformation(new EventId(1003, "DiscoveryCompleted"),
                "Version discovery finished with {LookupStatus} after {AttemptCount} attempt(s)",
                report.Status, report.Attempts.Count);
            Write(report);
            return report.Status switch
            {
                LookupStatus.Found or LookupStatus.Ignored => 0,
                LookupStatus.InvalidConfiguration => 2,
                _ => 1
            };
        }
        catch (OperationCanceledException)
        {
            var diagnostic = stop.IsCancellationRequested ? "cancelled" : "discovery-timeout";
            log.LogWarning(new EventId(1004, "DiscoveryInterrupted"), "Version discovery stopped: {Reason}", diagnostic);
            Write(new DiscoveryReport(1, "", LookupStatus.TemporaryFailure, null,
                [new LookupAttempt("discovery", LookupStatus.TemporaryFailure, diagnostic)]));
            return stop.IsCancellationRequested ? 130 : 1;
        }
        catch (Exception e) when (e is IOException or InvalidDataException or UnauthorizedAccessException or System.Xml.XmlException or ArgumentException)
        {
            // Diagnostics may contain pathnames, URLs or document content; do not dump raw exceptions.
            log.LogError(new EventId(1005, "InvalidConfiguration"), "The app definition or offline fixture could not be read");
            Write(new DiscoveryReport(1, "", LookupStatus.InvalidConfiguration, null,
                [new LookupAttempt("configuration", LookupStatus.InvalidConfiguration, "invalid-app-definition-or-fixture")]));
            return 2;
        }
        finally
        {
            Console.CancelKeyPress -= handler;
        }
    }

    private static VersionDiscovery VersionDiscoveryFor(HttpClient http, ILogger<VersionDiscovery> logger) =>
        new([new GitHubVersionSource(http), new WebRegexVersionSource(http)], logger);

    private static HttpClient CreateHttpClient(string? githubFixture) => new(githubFixture is null
        ? new SocketsHttpHandler
        {
            AutomaticDecompression = DecompressionMethods.None,
            AllowAutoRedirect = false,
            MaxResponseDrainSize = 0,
            MaxResponseHeadersLength = 16,
            UseCookies = false
        }
        : new GitHubFixtureHandler(githubFixture))
    {
        Timeout = Timeout.InfiniteTimeSpan
    };

    private static void Write(DiscoveryReport report) =>
        Console.WriteLine(JsonSerializer.Serialize(report, ReportJson));

    private static bool TryParse(string[] args, out string? app, out string? fixture)
    {
        app = fixture = null;
        if (args.Length < 3 || args.Length % 2 == 0 || args[0] != "discover") return false;
        for (var i = 1; i < args.Length; i += 2)
        {
            if (string.IsNullOrWhiteSpace(args[i + 1]) || args[i + 1].StartsWith("--", StringComparison.Ordinal))
                return false;
            switch (args[i])
            {
                case "--app" when app is null: app = args[i + 1]; break;
                case "--github-fixture" when fixture is null: fixture = args[i + 1]; break;
                default: return false;
            }
        }
        return app is not null;
    }
}

internal sealed class GitHubFixtureHandler : HttpMessageHandler
{
    private const int BytesLimit = 1024 * 1024;
    private readonly byte[] body;
    private readonly string expectedPath;

    public GitHubFixtureHandler(string path)
    {
        using var stream = File.OpenRead(path);
        if (stream.Length is < 2 or > BytesLimit) throw new InvalidDataException("Invalid fixture size.");
        body = new byte[(int)stream.Length];
        stream.ReadExactly(body);
        if (stream.ReadByte() != -1) throw new InvalidDataException("The fixture changed while it was read.");
        try
        {
            using var document = JsonDocument.Parse(body);
            if (document.RootElement.ValueKind != JsonValueKind.Object ||
                !document.RootElement.TryGetProperty("url", out var value) || value.ValueKind != JsonValueKind.String ||
                !Uri.TryCreate(value.GetString(), UriKind.Absolute, out var release) ||
                release.Scheme != "https" || release.Host != "api.github.com" || release.UserInfo.Length != 0 ||
                release.Query.Length != 0 || release.Fragment.Length != 0)
                throw new InvalidDataException("The fixture does not identify a GitHub release.");
            var segments = release.AbsolutePath.Split('/');
            if (segments.Length != 6 || segments[1] != "repos" || segments[4] != "releases" ||
                segments[2].Length == 0 || segments[3].Length == 0 ||
                !segments[5].All(char.IsAsciiDigit) || segments[5].Length == 0)
                throw new InvalidDataException("The fixture does not identify a GitHub release.");
            expectedPath = $"/repos/{segments[2]}/{segments[3]}/releases/latest";
        }
        catch (JsonException)
        {
            throw new InvalidDataException("The fixture could not be read as JSON.");
        }
    }

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var uri = request.RequestUri;
        if (request.Method != HttpMethod.Get || uri is null || uri.Scheme != "https" ||
            uri.Host != "api.github.com" || !uri.AbsolutePath.Equals(expectedPath, StringComparison.OrdinalIgnoreCase))
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
        var response = new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(body) };
        response.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        return Task.FromResult(response);
    }
}
