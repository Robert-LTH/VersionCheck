using Microsoft.Extensions.Logging;

namespace VersionCheck.Cli;

public sealed class VersionDiscovery
{
    private readonly Dictionary<string, IVersionSource> sources;
    private readonly ILogger<VersionDiscovery> log;
    private readonly TimeSpan sourceTimeout;

    public VersionDiscovery(IEnumerable<IVersionSource> providers, ILogger<VersionDiscovery> logger,
        TimeSpan? perSourceTimeout = null)
    {
        sources = providers.ToDictionary(p => p.Kind, StringComparer.OrdinalIgnoreCase);
        log = logger;
        sourceTimeout = perSourceTimeout ?? TimeSpan.FromSeconds(15);
    }

    public async Task<DiscoveryReport> DiscoverAsync(VersionRequest request, CancellationToken cancellationToken)
    {
        var attempts = new List<LookupAttempt>();
        foreach (var spec in request.Sources)
        {
            cancellationToken.ThrowIfCancellationRequested();
            LookupResult result;
            if (!sources.TryGetValue(spec.Kind, out var provider))
            {
                result = new LookupResult(LookupStatus.Unsupported, Diagnostic: "provider-not-registered");
            }
            else
            {
                using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                deadline.CancelAfter(sourceTimeout);
                try
                {
                    result = await provider.ResolveAsync(spec, deadline.Token);
                    if (result.Status == LookupStatus.Found && result.Candidate is null)
                        result = new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: "provider-missing-candidate");
                }
                catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
                {
                    result = new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: "provider-timeout");
                }
                catch (HttpRequestException)
                {
                    result = new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: "provider-http-failure");
                }
                catch (IOException)
                {
                    result = new LookupResult(LookupStatus.TemporaryFailure, Diagnostic: "provider-io-failure");
                }
            }

            var sourceKind = provider?.Kind ?? "unregistered";
            attempts.Add(new LookupAttempt(spec.Kind, result.Status, result.Diagnostic));
            log.LogInformation(new EventId(1001, "VersionSourceCompleted"),
                "Version source {SourceKind} finished with {LookupStatus} (attempt {AttemptNumber})",
                sourceKind, result.Status, attempts.Count);
            if (result.Status is LookupStatus.Found or LookupStatus.Ignored)
                return new DiscoveryReport(1, request.Application, result.Status, result.Candidate, attempts.AsReadOnly());
        }

        // If a later fallback found nothing, do not erase an earlier failure.
        var finalStatus = new[] { LookupStatus.InvalidConfiguration, LookupStatus.Ambiguous, LookupStatus.TemporaryFailure,
            LookupStatus.NotFound, LookupStatus.Unsupported }.FirstOrDefault(
                s => attempts.Any(a => a.Status == s), LookupStatus.Unsupported);
        return new DiscoveryReport(1, request.Application, finalStatus, null, attempts.AsReadOnly());
    }
}
