using System.Net;
using System.Net.Http.Headers;

namespace VersionCheck.RemoteVersion;

/// <summary>Reads exact byte ranges from one immutable HTTP representation.</summary>
internal sealed class HttpRangeReader : IRangeReader
{
    private readonly HttpClient _client;
    private readonly Uri _uri;
    private readonly int _maxBytes;
    private readonly int _maxRequests;
    private readonly List<(long Start, long End)> _coverage = [];
    private Uri? _effectiveUri;
    private EntityTagHeaderValue? _validator;
    private int _reading;

    public HttpRangeReader(HttpClient client, Uri uri, int maxBytes, int maxRequests)
    {
        ArgumentNullException.ThrowIfNull(client);
        ArgumentNullException.ThrowIfNull(uri);
        if (!uri.IsAbsoluteUri || uri.Scheme is not ("http" or "https") || !string.IsNullOrEmpty(uri.UserInfo))
            throw new ArgumentException("Expected an absolute HTTP(S) URL without credentials.", nameof(uri));
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxBytes);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxRequests);
        _client = client;
        _uri = uri;
        _maxBytes = maxBytes;
        _maxRequests = maxRequests;
    }

    public long? Length { get; private set; }
    public int BytesRead { get; private set; }
    public int Requests { get; private set; }

    public async ValueTask<byte[]> ReadAsync(long offset, int count, CancellationToken ct)
    {
        ArgumentOutOfRangeException.ThrowIfNegative(offset);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(count);
        if (offset > long.MaxValue - count)
            throw new InvalidDataException("A requested file range overflowed.");
        long end = offset + count; // Exclusive end.
        if (Interlocked.Exchange(ref _reading, 1) != 0)
            throw new InvalidOperationException("The range reader does not support concurrent reads.");
        try
        {
            ct.ThrowIfCancellationRequested();
            if (count > _maxBytes - BytesRead || Requests >= _maxRequests)
                throw new ProbeException("BudgetExceeded", "The configured HTTP byte or request budget was exhausted.");
            if (Length is long knownLength)
            {
                if (end > knownLength)
                    throw new InvalidDataException("A requested file range lies beyond the HTTP representation.");
                RefuseFullCoverage(offset, end, knownLength);
                if (_validator is null)
                    throw new ProbeException("UnsupportedRanges", "The server did not supply a strong ETag for multiple reads.");
            }

            var (requestUri, finalResponse) = await GetResponseAsync(offset, end, ct);
            using var response = finalResponse;
            if (response.StatusCode == HttpStatusCode.OK)
                throw Length.HasValue
                    ? new ProbeException("RepresentationChanged", "The conditional range did not return partial content.")
                    : new ProbeException("UnsupportedRanges", "The server ignored the byte range.");
            if (response.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable)
                throw new ProbeException("InvalidRangeResponse", "The server could not satisfy the requested range.");
            if (response.StatusCode != HttpStatusCode.PartialContent)
                throw new ProbeException("HttpError", $"The server returned HTTP {(int)response.StatusCode}.");

            var actualUri = response.RequestMessage?.RequestUri ?? requestUri;
            if (actualUri != requestUri || !string.IsNullOrEmpty(actualUri.UserInfo))
                throw new ProbeException("RepresentationChanged", "The final download URL could not be pinned.");
            if (response.Content.Headers.ContentEncoding.Any(x => !x.Equals("identity", StringComparison.OrdinalIgnoreCase)))
                throw new ProbeException("InvalidRangeResponse", "The server used an unsupported content encoding.");

            var contentRange = response.Content.Headers.ContentRange;
            if (contentRange is null || !contentRange.Unit.Equals("bytes", StringComparison.OrdinalIgnoreCase) ||
                contentRange.From != offset || contentRange.To != end - 1 ||
                contentRange.Length is not long length || length < end ||
                (response.Content.Headers.ContentLength is long contentLength && contentLength != count))
                throw new ProbeException("InvalidRangeResponse", "The Content-Range did not match the requested bytes.");
            var tag = response.Headers.ETag;
            if (Length is long previousLength &&
                (length != previousLength || tag is null || tag.IsWeak || !tag.Equals(_validator)))
                throw new ProbeException("RepresentationChanged", "The file length or strong ETag changed between range requests.");

            RefuseFullCoverage(offset, end, length);
            Length = length;
            _effectiveUri = actualUri;
            _validator = tag is { IsWeak: false } && tag.Tag != "*" ? tag : null;
            var bytes = new byte[count];
            using var stream = await response.Content.ReadAsStreamAsync(ct);
            int read = 0;
            try
            {
                while (read < bytes.Length)
                {
                    int n = await stream.ReadAsync(bytes.AsMemory(read), ct);
                    if (n == 0)
                        throw new ProbeException("InvalidRangeResponse", "The partial response ended before all requested bytes arrived.");
                    BytesRead += n;
                    read += n;
                }
            }
            finally
            {
                if (read > 0) AddCoverage(offset, offset + read);
            }
            return bytes;
        }
        finally
        {
            Volatile.Write(ref _reading, 0);
        }
    }

    private async Task<(Uri Uri, HttpResponseMessage Response)> GetResponseAsync(long start, long end, CancellationToken ct)
    {
        const int maxRedirects = 5;
        var requestUri = _effectiveUri ?? _uri;
        for (int redirects = 0; ; redirects++)
        {
            if (Requests >= _maxRequests)
                throw new ProbeException("BudgetExceeded", "The configured HTTP request budget was exhausted.");
            using var request = new HttpRequestMessage(HttpMethod.Get, requestUri);
            request.Headers.Range = new RangeHeaderValue(start, end - 1);
            request.Headers.AcceptEncoding.Add(new StringWithQualityHeaderValue("identity"));
            if (_validator is not null)
                request.Headers.IfRange = new RangeConditionHeaderValue(_validator);

            Requests++;
            // The caller must disable automatic redirects, decompression and response draining.
            var response = await _client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
            if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308))
                return (requestUri, response);

            using (response)
            {
                if (_effectiveUri is not null)
                    throw new ProbeException("RepresentationChanged", "A later byte range attempted to redirect.");
                if (redirects >= maxRedirects)
                    throw new ProbeException("HttpError", "The initial range exceeded the redirect limit.");
                if (response.Headers.Location is not Uri location ||
                    !Uri.TryCreate(requestUri, location, out var next) ||
                    next.Scheme is not ("http" or "https") || !string.IsNullOrEmpty(next.UserInfo) ||
                    (requestUri.Scheme == "https" && next.Scheme != "https"))
                    throw new ProbeException("InvalidRangeResponse", "The redirect target is not a permitted HTTP(S) URL.");
                requestUri = next;
            }
        }
    }

    private void RefuseFullCoverage(long start, long end, long length)
    {
        // An installer must remain only partially read, even if several small ranges
        // together would otherwise cover the whole representation.
        long coveredThrough = 0;
        bool includedProposed = false;
        foreach (var range in _coverage)
        {
            if (!includedProposed && start <= range.Start)
            {
                if (start > coveredThrough) return;
                coveredThrough = Math.Max(coveredThrough, end);
                includedProposed = true;
            }
            if (range.Start > coveredThrough) return;
            coveredThrough = Math.Max(coveredThrough, range.End);
        }
        if (!includedProposed && start <= coveredThrough)
            coveredThrough = Math.Max(coveredThrough, end);
        if (coveredThrough >= length)
            throw new ProbeException("BudgetExceeded", "Version discovery refuses to read the entire file.");
    }

    private void AddCoverage(long start, long end)
    {
        int first = 0;
        while (first < _coverage.Count && _coverage[first].End < start)
            first++;
        int last = first;
        while (last < _coverage.Count && _coverage[last].Start <= end)
        {
            start = Math.Min(start, _coverage[last].Start);
            end = Math.Max(end, _coverage[last].End);
            last++;
        }
        _coverage.RemoveRange(first, last - first);
        _coverage.Insert(first, (start, end));
    }
}
