using System.Globalization;
using System.Net;
using System.Text.Json;

namespace VersionCheck.RemoteVersion;

internal sealed record ProbeResult(
    string Status, string? Format, string? Version, string? FileVersion, string? ProductVersion,
    int BytesRead, int Requests, string? Detail);

internal static class Program
{
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);
    private const string Usage = "Usage: VersionCheck.RemoteVersion <exe|msi> <url> [--prefer file|product] [--max-bytes N] [--max-requests N] [--timeout-seconds N]";

    public static async Task<int> Main(string[] args)
    {
        if (args is ["--help"] or ["-h"])
        {
            Console.WriteLine(Usage);
            return 0;
        }

        string? format = null;
        HttpRangeReader? reader = null;
        ProbeResult Result(string status, string? detail = null) =>
            new(status, format, null, null, null, reader?.BytesRead ?? 0, reader?.Requests ?? 0, detail);

        try
        {
            if (args.Length < 2 || args.Length % 2 != 0 || args[0] is not ("exe" or "msi") ||
                !Uri.TryCreate(args[1], UriKind.Absolute, out var uri) ||
                uri.Scheme is not ("http" or "https") || !string.IsNullOrEmpty(uri.UserInfo))
                throw new ProbeException("InvalidArguments", Usage);

            format = args[0];
            var prefer = format == "msi" ? "product" : "file";
            var maxBytes = 262_144;
            var maxRequests = 128;
            var timeoutSeconds = 20;
            var seen = new HashSet<string>(StringComparer.Ordinal);
            for (var i = 2; i < args.Length; i += 2)
            {
                if (!seen.Add(args[i]))
                    throw new ProbeException("InvalidArguments", "Options must not be repeated.");
                switch (args[i])
                {
                    case "--prefer" when args[i + 1] == "product" || (format == "exe" && args[i + 1] == "file"):
                        prefer = args[i + 1];
                        break;
                    case "--max-bytes":
                        maxBytes = ParseLimit(args[i + 1], 4_194_304, "byte");
                        break;
                    case "--max-requests":
                        maxRequests = ParseLimit(args[i + 1], 512, "request");
                        break;
                    case "--timeout-seconds":
                        timeoutSeconds = ParseLimit(args[i + 1], 120, "timeout");
                        break;
                    default:
                        throw new ProbeException("InvalidArguments", Usage);
                }
            }

            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
            using var handler = new SocketsHttpHandler
            {
                AutomaticDecompression = DecompressionMethods.None,
                MaxResponseDrainSize = 0,
                MaxResponseHeadersLength = 16,
                AllowAutoRedirect = false,
                UseCookies = false
            };
            using var client = new HttpClient(handler) { Timeout = Timeout.InfiniteTimeSpan };
            reader = new HttpRangeReader(client, uri, maxBytes, maxRequests);
            var versions = format == "exe"
                ? await PeVersionReader.ReadAsync(reader, timeout.Token)
                : await MsiVersionReader.ReadAsync(reader, timeout.Token);
            var value = prefer == "product"
                ? versions.ProductVersion ?? versions.FileVersion
                : versions.FileVersion ?? versions.ProductVersion;
            return Write(new ProbeResult(value is null ? "VersionNotFound" : "Found", format, value,
                versions.FileVersion, versions.ProductVersion, reader.BytesRead, reader.Requests, null));
        }
        catch (ProbeException e) { return Write(Result(e.Status, e.Message)); }
        catch (InvalidDataException e) { return Write(Result("MalformedFile", e.Message)); }
        catch (NotSupportedException e) { return Write(Result("UnsupportedLayout", e.Message)); }
        catch (OperationCanceledException) { return Write(Result("TimedOut", "The operation exceeded its time limit.")); }
        catch (HttpRequestException) { return Write(Result("HttpError", "The server could not be reached or the response failed.")); }
        catch (IOException) { return Write(Result("IoError", "The response body could not be read.")); }
        catch (OverflowException) { return Write(Result("MalformedFile", "File metadata exceeded the supported numeric range.")); }
    }

    private static int ParseLimit(string value, int maximum, string name) =>
        int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out var number) && number > 0 && number <= maximum
            ? number
            : throw new ProbeException("InvalidArguments", $"The {name} limit must be from 1 to {maximum}.");

    private static int Write(ProbeResult result)
    {
        Console.WriteLine(JsonSerializer.Serialize(result, JsonOptions));
        return result.Status switch { "Found" => 0, "InvalidArguments" => 2, _ => 1 };
    }
}
