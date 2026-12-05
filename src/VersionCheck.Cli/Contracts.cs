namespace VersionCheck.Cli;

public interface IVersionSource
{
    string Kind { get; }
    Task<LookupResult> ResolveAsync(VersionSourceSpec spec, CancellationToken ct);
}

public enum LookupStatus { Found, NotFound, Unsupported, TemporaryFailure, InvalidConfiguration, Ambiguous, Ignored }

public sealed record VersionSourceSpec(string Kind, IReadOnlyDictionary<string, string> Settings);
public sealed record VersionRequest(string Application, IReadOnlyList<VersionSourceSpec> Sources);
public sealed record LookupResult(LookupStatus Status, ReleaseCandidate? Candidate = null, string? Diagnostic = null);
public sealed record ReleaseCandidate(string DisplayVersion, Version ComparableVersion, InstallerCandidate? Installer, string? SourceUrl = null);
public sealed record InstallerCandidate(string Name, string Url, string? Sha256);
public sealed record LookupAttempt(string Source, LookupStatus Status, string? Diagnostic);
public sealed record DiscoveryReport(int SchemaVersion, string Application, LookupStatus Status, ReleaseCandidate? Candidate,
    IReadOnlyList<LookupAttempt> Attempts);

// Typed hand-off for later milestones. Discovery does not perform these actions.
public enum VerificationState { NotRun, Verified, Mismatch, Unavailable }
public enum ScanState { NotRun, Clean, Rejected, Unavailable }
public enum PackageState { NotRun, Staged, Published, Failed }
public sealed record VerificationResult(VerificationState State, string? ExpectedSha256, string? ActualSha256);
public sealed record ScanResult(ScanState State, string? Provider, DateTimeOffset? ScannedUtc);
public sealed record PackageOutcome(PackageState State, VerificationResult? Verification, ScanResult? Scan, string? Path);
