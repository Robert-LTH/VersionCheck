using System.Buffers.Binary;
using System.Text;

namespace VersionCheck.RemoteVersion;

internal static class PeVersionReader
{
    private const int VersionResourceType = 16;
    private const int MaxDirectoryEntries = 4096;
    private const int MaxVersionResourceBytes = ushort.MaxValue;
    private static readonly UnicodeEncoding Utf16 = new(false, false, true);

    internal static async Task<FileVersions> ReadAsync(IRangeReader reader, CancellationToken ct)
    {
        var dos = await ReadFileAsync(reader, 0, 64, ct);
        if (U16(dos, 0) != 0x5a4d)
            throw new InvalidDataException("Missing MZ signature.");
        long peOffset = U32(dos, 60);
        if (peOffset < dos.Length)
            throw new InvalidDataException("Invalid PE header offset.");
        var coff = await ReadFileAsync(reader, peOffset, 24, ct);
        if (U32(coff, 0) != 0x00004550)
            throw new InvalidDataException("Missing PE signature.");
        var count = U16(coff, 6);
        var optionalSize = U16(coff, 20);
        if (count is 0 or > 96 || optionalSize < 2)
            throw new InvalidDataException("Invalid PE section count or optional header size.");

        var headers = await ReadFileAsync(reader, peOffset + 24, optionalSize + count * 40, ct);
        var (numberOfDirs, dataDirs) = U16(headers, 0) switch
        {
            0x10b => (92, 96), // PE32
            0x20b => (108, 112), // PE32+
            _ => throw new NotSupportedException("Unsupported PE optional header."),
        };
        if (optionalSize < dataDirs)
            throw new InvalidDataException("Truncated PE optional header.");
        if (U32(headers, numberOfDirs) < 3)
            return new(null, null);
        if (optionalSize < dataDirs + 24)
            throw new InvalidDataException("Truncated PE resource directory.");
        var resourceRva = U32(headers, dataDirs + 16);
        var resourceSize = U32(headers, dataDirs + 20);
        if (resourceRva == 0 && resourceSize == 0)
            return new(null, null);
        if (resourceRva == 0 || resourceSize < 16)
            throw new InvalidDataException("Invalid PE resource directory extent.");

        var sections = new Section[count];
        for (var i = 0; i < count; i++)
        {
            var o = optionalSize + i * 40;
            sections[i] = new(U32(headers, o + 12), U32(headers, o + 16), U32(headers, o + 20));
        }

        long Map(uint rva, int size)
        {
            long? offset = null;
            foreach (var section in sections)
            {
                var delta = (long)rva - section.Rva;
                if (delta < 0 || delta + size > section.RawSize)
                    continue;
                if (offset.HasValue)
                    throw new InvalidDataException("Ambiguous resource section mapping.");
                offset = section.RawOffset + delta;
            }
            return offset ?? throw new InvalidDataException("Resource RVA does not map to file data.");
        }

        ValueTask<byte[]> ReadResourceAsync(uint relative, int size)
        {
            if ((long)relative + size > resourceSize || (long)resourceRva + relative > uint.MaxValue)
                throw new InvalidDataException("Invalid resource directory offset.");
            return ReadFileAsync(reader, Map(resourceRva + relative, size), size, ct);
        }

        async Task<Entry[]> DirectoryAsync(uint relative)
        {
            var directory = await ReadResourceAsync(relative, 16);
            var entries = U16(directory, 12) + U16(directory, 14);
            if (entries > MaxDirectoryEntries)
                throw new NotSupportedException("PE resource directory has too many entries.");
            if (entries == 0)
                return [];
            if (relative > uint.MaxValue - 16)
                throw new InvalidDataException("Invalid resource entry offset.");
            var bytes = await ReadResourceAsync(relative + 16, entries * 8);
            var result = new Entry[entries];
            for (var i = 0; i < entries; i++)
                result[i] = new(U32(bytes, i * 8), U32(bytes, i * 8 + 4));
            return result;
        }

        var types = await DirectoryAsync(0);
        var versions = types.Where(entry => entry.Name == VersionResourceType).ToArray();
        if (versions.Length == 0)
            return new(null, null);
        if (versions.Length != 1)
            throw new InvalidDataException("Duplicate PE version resource types.");
        var typeDirectory = versions[0].DirectoryOffset();
        if (typeDirectory == 0)
            throw new InvalidDataException("Cyclic PE resource tree.");

        var names = await DirectoryAsync(typeDirectory);
        if (names.Length == 0)
            return new(null, null);
        // Prefer conventional resource ID 1. Stable numeric ordering makes other cases deterministic.
        var languageDirectory = names.OrderBy(e => e.Name == 1 ? 0 : 1).ThenBy(e => e.Name).First().DirectoryOffset();
        if (languageDirectory == 0 || languageDirectory == typeDirectory)
            throw new InvalidDataException("Cyclic PE resource tree.");
        var languages = await DirectoryAsync(languageDirectory);
        if (languages.Length == 0)
            return new(null, null);
        var language = languages.OrderBy(e => e.Name == 0 ? 0 : e.Name == 0x409 ? 1 : 2).ThenBy(e => e.Name).First();
        if (language.IsDirectory)
            throw new InvalidDataException("Unexpected PE resource subdirectory.");
        var dataEntry = await ReadResourceAsync(language.Target, 16);
        var size = U32(dataEntry, 4);
        if (size == 0)
            throw new InvalidDataException("Empty PE version resource.");
        if (size > MaxVersionResourceBytes)
            throw new NotSupportedException("PE version resource exceeds its layout limit.");
        var dataRva = U32(dataEntry, 0);
        return ParseVersionInfo(await ReadFileAsync(reader, Map(dataRva, (int)size), (int)size, ct));
    }

    private static FileVersions ParseVersionInfo(byte[] bytes)
    {
        var root = ParseBlock(bytes, 0, bytes.Length);
        if (root.Key != "VS_VERSION_INFO" || root.Type != 0)
            throw new InvalidDataException("Invalid VS_VERSION_INFO root.");
        string? fixedFile = null, fixedProduct = null;
        if (root.ValueBytes != 0)
        {
            if (root.ValueBytes < 52 || U32(bytes, root.Value) != 0xfeef04bd)
                throw new InvalidDataException("Invalid VS_FIXEDFILEINFO.");
            fixedFile = FixedVersion(U32(bytes, root.Value + 8), U32(bytes, root.Value + 12));
            fixedProduct = FixedVersion(U32(bytes, root.Value + 16), U32(bytes, root.Value + 20));
        }

        string? fileVersion = null, productVersion = null;
        foreach (var info in Children(bytes, root))
        {
            if (info.Key != "StringFileInfo")
                continue;
            // Keep the first table with version metadata, rather than mixing languages.
            foreach (var table in Children(bytes, info))
            {
                foreach (var item in Children(bytes, table))
                {
                    if (item.Type != 1 || item.ValueBytes == 0)
                        continue;
                    if (item.Key is "FileVersion" or "ProductVersion")
                    {
                        var value = Decode(bytes, item.Value, item.ValueBytes).TrimEnd('\0').Trim();
                        if (value.Length == 0)
                            continue;
                        if (item.Key == "FileVersion")
                            fileVersion ??= value;
                        else
                            productVersion ??= value;
                    }
                }
                if (fileVersion is not null || productVersion is not null)
                    return new(fileVersion ?? fixedFile, productVersion ?? fixedProduct);
            }
        }
        return new(fixedFile, fixedProduct);
    }

    private static IEnumerable<Block> Children(byte[] bytes, Block parent)
    {
        for (var position = Align(parent.Value + parent.ValueBytes); position < parent.End;)
        {
            if (parent.End - position < 6)
            {
                for (var i = position; i < parent.End; i++)
                    if (bytes[i] != 0)
                        throw new InvalidDataException("Nonzero trailing VERSIONINFO bytes.");
                yield break;
            }
            var child = ParseBlock(bytes, position, parent.End);
            yield return child;
            position = Align(child.End);
        }
    }

    private static Block ParseBlock(byte[] bytes, int start, int limit)
    {
        if (limit - start < 6)
            throw new InvalidDataException("Truncated VERSIONINFO block.");
        var length = U16(bytes, start);
        var valueLength = U16(bytes, start + 2);
        var type = U16(bytes, start + 4);
        if (length < 8 || length > limit - start || type > 1)
            throw new InvalidDataException("Invalid VERSIONINFO block header.");
        var end = start + length;
        var keyEnd = start + 6;
        while (keyEnd + 2 <= end && U16(bytes, keyEnd) != 0)
            keyEnd += 2;
        if (keyEnd + 2 > end)
            throw new InvalidDataException("Unterminated VERSIONINFO key.");
        var key = Decode(bytes, start + 6, keyEnd - start - 6);
        var value = Align(keyEnd + 2);
        var valueBytes = type == 1 ? valueLength * 2 : valueLength;
        if (valueBytes != 0 && valueBytes > end - value)
            throw new InvalidDataException("Truncated VERSIONINFO value.");
        return new(key, type, value, valueBytes, end);
    }

    private static string Decode(byte[] bytes, int offset, int count)
    {
        try { return Utf16.GetString(bytes, offset, count); }
        catch (DecoderFallbackException e) { throw new InvalidDataException("Invalid UTF-16 in VERSIONINFO.", e); }
    }

    private static string FixedVersion(uint ms, uint ls) =>
        FormattableString.Invariant($"{ms >> 16}.{ms & 0xffff}.{ls >> 16}.{ls & 0xffff}");
    private static int Align(int value) => (value + 3) & ~3;
    private static ushort U16(byte[] data, int offset) => BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(offset, 2));
    private static uint U32(byte[] data, int offset) => BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(offset, 4));

    private static async ValueTask<byte[]> ReadFileAsync(IRangeReader reader, long offset, int count, CancellationToken ct)
    {
        if (offset < 0 || count <= 0 || (reader.Length is long length && (offset > length || count > length - offset)))
            throw new InvalidDataException("PE read is outside the file.");
        var result = await reader.ReadAsync(offset, count, ct);
        if (result.Length != count)
            throw new InvalidDataException("Truncated PE data.");
        return result;
    }

    private readonly record struct Section(uint Rva, uint RawSize, uint RawOffset);
    private readonly record struct Block(string Key, ushort Type, int Value, int ValueBytes, int End);
    private readonly record struct Entry(uint Name, uint Target)
    {
        public bool IsDirectory => (Target & 0x80000000u) != 0;
        public uint DirectoryOffset() => IsDirectory ? Target & 0x7fffffffu :
            throw new InvalidDataException("Expected a PE resource subdirectory.");
    }
}
