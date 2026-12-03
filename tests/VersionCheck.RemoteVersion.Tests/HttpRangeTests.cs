using System.Net;
using System.Net.Http.Headers;

namespace VersionCheck.RemoteVersion;

internal static class HttpRangeTests
{
    private static readonly Uri Source = new("https://example.test/installer.exe?private=token");
    private static readonly Uri Edge = new("https://cdn.example.test/files/installer.exe");

    public static async Task RunAsync()
    {
        await ReadsAndPinsRepresentationAsync();
        await RejectsFullResponsesBeforeBodyAsync();
        await ManagesRedirectsWithinRequestBudgetAsync();
        await RejectsMissingOrChangedValidatorAsync();
        await RejectsMalformedPartialResponsesAsync();
        await EnforcesLimitsAsync();
        Console.WriteLine("HTTP range tests passed.");
    }

    private static async Task ReadsAndPinsRepresentationAsync()
    {
        var redirectContent = new TrackingContent(100);
        using var client = CreateClient((index, req) =>
        {
            Equal(req.Headers.AcceptEncoding.Single().Value, "identity", "identity encoding requested");
            Equal(req.RequestUri, index == 0 ? Source : Edge, "final URI pinned");
            Equal(req.Headers.IfRange?.EntityTag?.Tag, index < 2 ? null : "\"stable\"", "strong If-Range validator");
            var range = req.Headers.Range!.Ranges.Single();
            Equal(range.From, index < 2 ? 0L : 32L, "range starts");
            Equal(range.To, index < 2 ? 3L : 34L, "inclusive range ends");
            if (index == 0) return Redirect(Edge, redirectContent);
            return Partial(new((int)(range.To!.Value - range.From!.Value + 1)), range.From.Value, range.To.Value);
        });
        var reader = new HttpRangeReader(client, Source, 64, 4);
        Equal((await reader.ReadAsync(0, 4, default)).Length, 4, "first body");
        Equal((await reader.ReadAsync(32, 3, default)).Length, 3, "second body");
        Equal(reader.Length, 100L, "representation length");
        Equal(reader.BytesRead, 7, "actual bytes counted");
        Equal(reader.Requests, 3, "redirects counted against requests");
        Equal(redirectContent.Opened, false, "redirect response body never opened");
    }

    private static async Task ManagesRedirectsWithinRequestBudgetAsync()
    {
        using var looping = CreateClient((_, _) => Redirect(new Uri("/loop", UriKind.Relative)));
        var capped = new HttpRangeReader(looping, Source, 100, 2);
        await ExpectAsync(capped, 0, 4, "BudgetExceeded");
        Equal(capped.Requests, 2, "relative redirects cannot exceed request budget");
        var hopCap = new HttpRangeReader(looping, Source, 100, 100);
        await ExpectAsync(hopCap, 0, 4, "HttpError");
        Equal(hopCap.Requests, 6, "max redirect count independent of request budget");

        using var redirectedAfterPin = CreateClient((i, _) => i == 0 ? Partial(new(4), 0, 3) : Redirect(Edge));
        var later = new HttpRangeReader(redirectedAfterPin, Source, 100, 10);
        _ = await later.ReadAsync(0, 4, default);
        await ExpectAsync(later, 10, 4, "RepresentationChanged");
        Equal(later.Requests, 2, "target not contacted after unexpected redirect");

        foreach (var target in new[] { "http://example.test/installer.exe", "https://user@example.test/installer.exe", "file:///installer.exe" })
        {
            using var invalid = CreateClient((_, _) => Redirect(new Uri(target)));
            var reader = new HttpRangeReader(invalid, Source, 100, 4);
            await ExpectAsync(reader, 0, 4, "InvalidRangeResponse");
            Equal(reader.Requests, 1, "disallowed redirect target not contacted");
        }
    }

    private static async Task RejectsFullResponsesBeforeBodyAsync()
    {
        var ignored = new TrackingContent(100);
        using var client = CreateClient((_, _) => new HttpResponseMessage(HttpStatusCode.OK) { Content = ignored });
        var reader = new HttpRangeReader(client, Source, 200, 3);
        await ExpectAsync(reader, 0, 4, "UnsupportedRanges");
        Equal(ignored.Opened, false, "full response stream must not be opened");
        Equal(reader.BytesRead, 0, "no full response bytes consumed");

        var fullPartial = new TrackingContent(100);
        using var client206 = CreateClient((_, _) => Partial(fullPartial, 0, 99));
        var range = new HttpRangeReader(client206, Source, 200, 3);
        await ExpectAsync(range, 0, 100, "BudgetExceeded");
        Equal(fullPartial.Opened, false, "full representation disguised as 206 is rejected");
    }

    private static async Task RejectsMissingOrChangedValidatorAsync()
    {
        using var noValidator = CreateClient((_, _) => Partial(new(4), 0, 3, tag: "W/\"weak\""));
        var weak = new HttpRangeReader(noValidator, Source, 100, 4);
        _ = await weak.ReadAsync(0, 4, default);
        await ExpectAsync(weak, 10, 4, "UnsupportedRanges");
        Equal(weak.Requests, 1, "do not issue unpinned follow-up");

        var changedBody = new TrackingContent(4);
        using var changed = CreateClient((i, _) => i == 0 ? Partial(new(4), 0, 3) : Partial(changedBody, 10, 13, tag: "\"changed\""));
        var representation = new HttpRangeReader(changed, Source, 100, 4);
        _ = await representation.ReadAsync(0, 4, default);
        await ExpectAsync(representation, 10, 4, "RepresentationChanged");
        Equal(changedBody.Opened, false, "changed representation rejected before body");

        var replacement = new TrackingContent(100);
        using var invalidated = CreateClient((i, _) => i == 0
            ? Partial(new(4), 0, 3)
            : new HttpResponseMessage(HttpStatusCode.OK) { Content = replacement });
        var conditional = new HttpRangeReader(invalidated, Source, 100, 4);
        _ = await conditional.ReadAsync(0, 4, default);
        await ExpectAsync(conditional, 10, 4, "RepresentationChanged");
        Equal(replacement.Opened, false, "invalidated If-Range must not download replacement file");
    }

    private static async Task RejectsMalformedPartialResponsesAsync()
    {
        var wrong = new TrackingContent(4);
        using var client = CreateClient((_, _) => Partial(wrong, 1, 4));
        await ExpectAsync(new(client, Source, 100, 4), 0, 4, "InvalidRangeResponse");
        Equal(wrong.Opened, false, "wrong range rejected before body");

        var compressed = new TrackingContent(4);
        compressed.Headers.ContentEncoding.Add("gzip");
        using var encoded = CreateClient((_, _) => Partial(compressed, 0, 3));
        await ExpectAsync(new(encoded, Source, 100, 4), 0, 4, "InvalidRangeResponse");
        Equal(compressed.Opened, false, "encoded range rejected before body");

        using var truncated = CreateClient((_, _) => Partial(new(2) { Headers = { ContentLength = 4 } }, 0, 3));
        var reader = new HttpRangeReader(truncated, Source, 100, 4);
        await ExpectAsync(reader, 0, 4, "InvalidRangeResponse");
        Equal(reader.BytesRead, 2, "actual transfer accounted even on truncated response");
    }

    private static async Task EnforcesLimitsAsync()
    {
        using var client = CreateClient((_, req) =>
        {
            var range = req.Headers.Range!.Ranges.Single();
            return Partial(new((int)(range.To!.Value - range.From!.Value + 1)), range.From.Value, range.To.Value, 12);
        });
        var reader = new HttpRangeReader(client, Source, 100, 4);
        _ = await reader.ReadAsync(8, 4, default);
        _ = await reader.ReadAsync(0, 4, default);
        await ExpectAsync(reader, 4, 4, "BudgetExceeded");
        Equal(reader.Requests, 2, "full aggregate coverage refused before network");
        var byteCap = new HttpRangeReader(client, Source, 4, 4);
        _ = await byteCap.ReadAsync(0, 4, default);
        await ExpectAsync(byteCap, 5, 1, "BudgetExceeded");
        Equal(byteCap.Requests, 1, "byte budget checked before request");
        var requestCap = new HttpRangeReader(client, Source, 100, 1);
        _ = await requestCap.ReadAsync(0, 4, default);
        await ExpectAsync(requestCap, 5, 1, "BudgetExceeded");
        Equal(requestCap.Requests, 1, "request budget checked before request");
    }

    private static async Task ExpectAsync(HttpRangeReader reader, long offset, int count, string status)
    {
        try
        {
            _ = await reader.ReadAsync(offset, count, default);
        }
        catch (ProbeException exception) when (exception.Status == status) { return; }
        throw new Exception($"Expected {status}.");
    }

    private static void Equal<T>(T actual, T expected, string assertion)
    {
        if (!EqualityComparer<T>.Default.Equals(actual, expected))
            throw new Exception($"{assertion}: expected {expected}, got {actual}");
    }

    private static HttpResponseMessage Redirect(Uri location, TrackingContent? content = null)
    {
        var response = new HttpResponseMessage(HttpStatusCode.Redirect)
        {
            Content = content ?? new TrackingContent(0)
        };
        response.Headers.Location = location;
        return response;
    }

    private static HttpResponseMessage Partial(TrackingContent content, long start, long end, long total = 100, string tag = "\"stable\"")
    {
        content.Headers.ContentRange = new ContentRangeHeaderValue(start, end, total);
        var response = new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = content };
        response.Headers.ETag = EntityTagHeaderValue.Parse(tag);
        return response;
    }

    private static HttpClient CreateClient(Func<int, HttpRequestMessage, HttpResponseMessage> handler) => new(new TestHandler(handler));

    private sealed class TestHandler(Func<int, HttpRequestMessage, HttpResponseMessage> handler) : HttpMessageHandler
    {
        private int _calls;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            return Task.FromResult(handler(_calls++, request));
        }
    }

    private sealed class TrackingContent(int byteCount) : HttpContent
    {
        public bool Opened { get; private set; }

        protected override Task<Stream> CreateContentReadStreamAsync()
        {
            Opened = true;
            return Task.FromResult<Stream>(new MemoryStream(new byte[byteCount]));
        }

        protected override Task<Stream> CreateContentReadStreamAsync(CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            return CreateContentReadStreamAsync();
        }

        protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
            throw new InvalidOperationException("The response was buffered rather than read as a stream.");

        protected override bool TryComputeLength(out long length)
        {
            length = byteCount;
            return true;
        }
    }
}
