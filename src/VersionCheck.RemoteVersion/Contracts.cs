using System.Runtime.CompilerServices;

[assembly: InternalsVisibleTo("VersionCheck.RemoteVersion.Tests")]

namespace VersionCheck.RemoteVersion;

internal interface IRangeReader
{
    long? Length { get; }
    ValueTask<byte[]> ReadAsync(long offset, int count, CancellationToken ct);
}

internal sealed record FileVersions(string? FileVersion, string? ProductVersion);
internal sealed class ProbeException(string status, string message) : Exception(message)
{
    internal string Status { get; } = status;
}
