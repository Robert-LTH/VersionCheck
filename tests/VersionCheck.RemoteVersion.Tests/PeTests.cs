using System.Buffers.Binary;
using System.Diagnostics;
using System.Text;

namespace VersionCheck.RemoteVersion;

internal static class PeTests
{
    internal static async Task RunAsync()
    {
        foreach (var plus in new[] { false, true })
        {
            var fixture = BuildImage(plus);
            var reader = new TestReader(fixture);
            var result = await PeVersionReader.ReadAsync(reader, CancellationToken.None);
            Console.WriteLine($"PE{(plus ? "32+" : "32")}: {reader.Bytes} bytes of {fixture.Length}.");
            Equal("1.2.3-beta", result.FileVersion);
            Equal("4.5.6.0", result.ProductVersion); // fixed fallback when no ProductVersion string
            if (reader.Bytes >= fixture.Length / 10)
                throw new Exception("PE reader consumed too much of the fixture.");
        }

        var fixedOnly = await PeVersionReader.ReadAsync(new TestReader(BuildImage(true, strings: false)), CancellationToken.None);
        Equal("1.2.3.4", fixedOnly.FileVersion);
        Equal("4.5.6.0", fixedOnly.ProductVersion);

        var unrelated = BuildImage(false);
        Put32(unrelated, 0x210, 24); // manifest resource, not a VERSIONINFO type
        var missing = await PeVersionReader.ReadAsync(new TestReader(unrelated), CancellationToken.None);
        Equal(null, missing.FileVersion);
        Equal(null, missing.ProductVersion);

        var cycle = BuildImage(false);
        Put32(cycle, 0x214, 0x80000000);
        await MalformedAsync(cycle);
        var invalidRva = BuildImage(true);
        Put32(invalidRva, 0x248, uint.MaxValue - 1);
        await MalformedAsync(invalidRva);
        var invalidVersionInfo = BuildImage(false);
        Put16(invalidVersionInfo, 0x260, ushort.MaxValue);
        await MalformedAsync(invalidVersionInfo);
        var truncated = BuildImage(true)[..0x254];
        await MalformedAsync(truncated);

        // Managed assemblies are Windows PE files even when this test runs on Linux.
        var fixturePath = typeof(PeTests).Assembly.Location;
        if (!string.IsNullOrEmpty(fixturePath))
        {
            var expected = FileVersionInfo.GetVersionInfo(fixturePath);
            var actual = await PeVersionReader.ReadAsync(new TestReader(await File.ReadAllBytesAsync(fixturePath)), CancellationToken.None);
            Equal(expected.FileVersion, actual.FileVersion);
            Equal(expected.ProductVersion, actual.ProductVersion);
        }
    }

    private static void Equal(string? expected, string? actual)
    {
        if (expected != actual)
            throw new Exception($"Expected '{expected}', got '{actual}'.");
    }

    private static async Task MalformedAsync(byte[] data)
    {
        try { await PeVersionReader.ReadAsync(new TestReader(data), CancellationToken.None); }
        catch (InvalidDataException) { return; }
        throw new Exception("Expected malformed PE to be rejected.");
    }

    internal static byte[] BuildImage(bool plus, bool strings = true)
    {
        var image = new byte[128 * 1024];
        const int pe = 128;
        var optional = plus ? 240 : 224;
        var dirs = plus ? 112 : 96;
        const int coffLength = 24;
        Put16(image, 0, 0x5a4d);
        Put32(image, 60, pe);
        Put32(image, pe, 0x4550);
        Put16(image, pe + 6, 1);
        Put16(image, pe + 20, (ushort)optional);
        Put16(image, pe + coffLength, (ushort)(plus ? 0x20b : 0x10b));
        Put32(image, pe + coffLength + dirs - 4, 16);
        Put32(image, pe + coffLength + dirs + 16, 0x1000);
        Put32(image, pe + coffLength + dirs + 20, 0x800);
        var section = pe + coffLength + optional;
        Put32(image, section + 8, 0x800);
        Put32(image, section + 12, 0x1000);
        Put32(image, section + 16, 0x800);
        Put32(image, section + 20, 0x200);
        Put16(image, 0x20e, 1);
        Put32(image, 0x210, 16);
        Put32(image, 0x214, 0x80000018);
        Put16(image, 0x226, 1);
        Put32(image, 0x228, 1);
        Put32(image, 0x22c, 0x80000030);
        Put16(image, 0x23e, 1);
        Put32(image, 0x240, 0x409);
        Put32(image, 0x244, 0x48);
        var fixedInfo = new byte[52];
        Put32(fixedInfo, 0, 0xfeef04bd);
        Put32(fixedInfo, 4, 0x10000);
        Put32(fixedInfo, 8, 0x00010002);
        Put32(fixedInfo, 12, 0x00030004);
        Put32(fixedInfo, 16, 0x00040005);
        Put32(fixedInfo, 20, 0x00060000);
        // Keep the 4-part fixed ProductVersion distinct from the user-facing vendor string.
        var value = strings
            ? Block("VS_VERSION_INFO", 0, fixedInfo,
                Block("StringFileInfo", 1, [], Block("040904b0", 1, [],
                    Block("FileVersion", 1, Encoding.Unicode.GetBytes("1.2.3-beta\0")))))
            : Block("VS_VERSION_INFO", 0, fixedInfo);
        Put32(image, 0x248, 0x1060);
        Put32(image, 0x24c, (uint)value.Length);
        value.CopyTo(image, 0x260);
        return image;
    }

    private static byte[] Block(string key, ushort type, byte[] value, params byte[][] children)
    {
        using var buffer = new MemoryStream();
        buffer.Write(new byte[6]);
        buffer.Write(Encoding.Unicode.GetBytes(key + "\0"));
        static void Pad(MemoryStream stream) { while (stream.Length % 4 != 0) stream.WriteByte(0); }
        Pad(buffer);
        buffer.Write(value);
        foreach (var child in children)
        {
            Pad(buffer);
            buffer.Write(child);
        }
        var result = buffer.ToArray();
        Put16(result, 0, (ushort)result.Length);
        Put16(result, 2, (ushort)(type == 1 ? value.Length / 2 : value.Length));
        Put16(result, 4, type);
        return result;
    }

    private static void Put16(byte[] data, int offset, ushort value) => BinaryPrimitives.WriteUInt16LittleEndian(data.AsSpan(offset), value);
    private static void Put32(byte[] data, int offset, uint value) => BinaryPrimitives.WriteUInt32LittleEndian(data.AsSpan(offset), value);

    private sealed class TestReader(byte[] bytes) : IRangeReader
    {
        public long? Length => bytes.Length;
        public int Bytes { get; private set; }

        public ValueTask<byte[]> ReadAsync(long offset, int count, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            Bytes += count;
            return ValueTask.FromResult(bytes.AsSpan(checked((int)offset), count).ToArray());
        }
    }
}
