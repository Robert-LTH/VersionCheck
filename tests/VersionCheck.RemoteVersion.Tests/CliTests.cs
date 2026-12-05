using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace VersionCheck.RemoteVersion;

internal static class CliTests
{
    internal static async Task RunAsync()
    {
        await CheckAsync("exe", PeTests.BuildImage(false), "1.2.3-beta", 646);
        await CheckAsync("exe", PeTests.BuildImage(true), "1.2.3-beta", 662);
        await CheckAsync("msi", MsiTests.BuildImage(), "12.34.567", null);
        await CheckAsync("exe", PeTests.BuildImage(false), null, 0);
    }

    private static async Task CheckAsync(string format, byte[] fixture, string? expected, int? expectedBytes)
    {
        using var lifetime = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var server = ServeAsync(listener, fixture, expected is not null, lifetime.Token);
        var original = Console.Out;
        using var output = new StringWriter();
        try
        {
            Console.SetOut(output);
            var exitCode = await Program.Main([format, $"http://127.0.0.1:{port}/fixture", "--timeout-seconds", "8"]);
            using var json = JsonDocument.Parse(output.ToString());
            var root = json.RootElement;
            var bytes = root.GetProperty("bytesRead").GetInt32();
            var requests = root.GetProperty("requests").GetInt32();
            if (expected is not null)
            {
                if (exitCode != 0 || root.GetProperty("status").GetString() != "Found" ||
                    root.GetProperty("version").GetString() != expected || requests < 2 ||
                    bytes <= 0 || bytes >= fixture.Length || (expectedBytes is int wanted && bytes != wanted))
                    throw new Exception($"Loopback read failed: {output}");
            }
            else if (exitCode != 1 || root.GetProperty("status").GetString() != "UnsupportedRanges" || bytes != 0 || requests != 1)
            {
                throw new Exception($"A full response should have been rejected before reading its body: {output}");
            }
            original.WriteLine($"{format} loopback: {root.GetProperty("status").GetString()}, {bytes} body bytes of {fixture.Length}, {requests} request(s).");
        }
        finally
        {
            Console.SetOut(original);
            await lifetime.CancelAsync();
            listener.Stop();
            try { await server; }
            catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        }
    }

    private static async Task ServeAsync(TcpListener listener, byte[] fixture, bool partial, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            using var client = await listener.AcceptTcpClientAsync(ct);
            using var stream = client.GetStream();
            using var reader = new StreamReader(stream, Encoding.ASCII, leaveOpen: true);
            string? range = null;
            while (await reader.ReadLineAsync(ct) is { Length: > 0 } line)
            {
                if (line.StartsWith("Range: bytes=", StringComparison.OrdinalIgnoreCase))
                    range = line[13..];
            }
            if (!partial)
            {
                var response = $"HTTP/1.1 200 OK\r\nContent-Length: {fixture.Length}\r\nConnection: close\r\n\r\n";
                await stream.WriteAsync(Encoding.ASCII.GetBytes(response), ct);
                // Do not send a body; the client must classify from headers without waiting for it.
                break;
            }

            var parts = range?.Split('-');
            if (parts is not { Length: 2 } || !int.TryParse(parts[0], out var first) ||
                !int.TryParse(parts[1], out var last) || last < first || first < 0 || last >= fixture.Length)
                throw new Exception($"The CLI sent an invalid range: {range}.");
            int count = last - first + 1;
            var header = $"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {first}-{last}/{fixture.Length}\r\nContent-Length: {count}\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(header), ct);
            await stream.WriteAsync(fixture.AsMemory(first, count), ct);
        }
    }
}
