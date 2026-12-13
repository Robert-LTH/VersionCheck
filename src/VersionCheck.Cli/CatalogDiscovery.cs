using System.Text.Json;
using Microsoft.Extensions.Logging.Abstractions;

namespace VersionCheck.Cli;

public static partial class Program
{
    private static async Task<int> DiscoverCatalogAsync(string[] args)
    {
        if (!TryParseCatalog(args, out var directory, out var format, out var fixture))
        {
            Console.Error.WriteLine(Usage);
            return 2;
        }

        using var stop = new CancellationTokenSource();
        ConsoleCancelEventHandler handler = (_, e) => { e.Cancel = true; stop.Cancel(); };
        Console.CancelKeyPress += handler;
        try
        {
            var root = Path.GetFullPath(directory!);
            var options = new EnumerationOptions
            {
                RecurseSubdirectories = true,
                IgnoreInaccessible = false,
                AttributesToSkip = FileAttributes.ReparsePoint,
                MatchCasing = MatchCasing.CaseInsensitive,
                MaxRecursionDepth = 32
            };
            var paths = Directory.EnumerateFiles(root, "AppInfo.xml", options)
                .OrderBy(path => path, StringComparer.Ordinal).ToArray();
            if (paths.Length == 0)
            {
                Console.Error.WriteLine("No AppInfo.xml definitions found.");
                return 2;
            }

            using var http = CreateHttpClient(fixture);
            var discovery = VersionDiscoveryFor(http, NullLogger<VersionDiscovery>.Instance);
            var exitCode = 0;
            foreach (var path in paths)
            {
                stop.Token.ThrowIfCancellationRequested();
                DiscoveryReport report;
                var app = Path.GetFileName(Path.GetDirectoryName(path)) ?? "unknown";
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
                timeout.CancelAfter(TimeSpan.FromSeconds(60));
                try
                {
                    report = await discovery.DiscoverAsync(AppDefinitionReader.Read(path), timeout.Token);
                }
                catch (OperationCanceledException) when (!stop.IsCancellationRequested)
                {
                    report = FailedApp(app, LookupStatus.TemporaryFailure, "discovery", "discovery-timeout");
                }
                catch (Exception e) when (e is IOException or InvalidDataException or UnauthorizedAccessException
                    or System.Xml.XmlException or ArgumentException)
                {
                    report = FailedApp(app, LookupStatus.InvalidConfiguration, "configuration", "invalid-app-definition");
                }

                // Preserve both the legacy application name and the relative definition path.
                var definition = Path.GetRelativePath(root, path).Replace(Path.DirectorySeparatorChar, '/');
                if (format == "jsonl")
                {
                    Console.WriteLine(JsonSerializer.Serialize(new
                    {
                        report.SchemaVersion, Definition = definition, report.Application, report.Status,
                        report.Candidate, report.Attempts
                    }, ReportJson));
                }
                else
                {
                    var route = string.Join(", ", report.Attempts.Select(a =>
                        $"{SingleLine(a.Source)}={a.Status}" +
                        (a.Diagnostic is null ? "" : $" ({SingleLine(a.Diagnostic)})")));
                    Console.WriteLine($"{SingleLine(definition)}: {SingleLine(report.Candidate?.DisplayVersion ?? "no version")} | {report.Status} | {route}");
                }

                exitCode = Math.Max(exitCode, report.Status switch
                {
                    LookupStatus.Found or LookupStatus.Ignored => 0,
                    LookupStatus.InvalidConfiguration => 2,
                    _ => 1
                });
            }
            return stop.IsCancellationRequested ? 130 : exitCode;
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            return 130;
        }
        catch (Exception e) when (e is IOException or InvalidDataException or UnauthorizedAccessException or ArgumentException)
        {
            Console.Error.WriteLine("The catalog folder or offline fixture could not be read.");
            return 2;
        }
        finally
        {
            Console.CancelKeyPress -= handler;
        }
    }

    private static string SingleLine(string value) =>
        new(value.Select(c => char.IsControl(c) || c is '\u2028' or '\u2029' ? ' ' : c).ToArray());

    private static DiscoveryReport FailedApp(string app, LookupStatus status, string source, string diagnostic) =>
        new(1, app, status, null, [new LookupAttempt(source, status, diagnostic)]);

    private static bool TryParseCatalog(string[] args, out string? directory, out string? format, out string? fixture)
    {
        directory = format = fixture = null;
        if (args.Length < 3 || args.Length % 2 == 0) return false;
        for (var i = 1; i < args.Length; i += 2)
        {
            var value = args[i + 1];
            if (string.IsNullOrWhiteSpace(value) || value.StartsWith("--", StringComparison.Ordinal)) return false;
            switch (args[i])
            {
                case "--apps" when directory is null: directory = value; break;
                case "--format" when format is null && value is "text" or "jsonl": format = value; break;
                case "--github-fixture" when fixture is null: fixture = value; break;
                default: return false;
            }
        }
        return directory is not null;
    }
}
