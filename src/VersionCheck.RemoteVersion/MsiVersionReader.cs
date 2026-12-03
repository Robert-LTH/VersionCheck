using System.Buffers.Binary;
using System.Text;

namespace VersionCheck.RemoteVersion;

// MSI stores its tables in an OLE Compound File Binary (CFB) container.
// See [MS-CFB] and Wine's MSI string/table readers for the on-disk string IDs.
internal static class MsiVersionReader
{
    private const uint End = 0xfffffffe;
    private const uint Free = 0xffffffff;
    private const uint MaxSector = 0xfffffffa;
    private const int MaxMetadataBytes = 2 * 1024 * 1024;
    private const int MaxDirectoryEntries = 8192;
    private static readonly byte[] Signature = [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1];

    internal static async Task<FileVersions> ReadAsync(IRangeReader reader, CancellationToken ct)
    {
        byte[] header = await reader.ReadAsync(0, 512, ct);
        if (!header.AsSpan(0, 8).SequenceEqual(Signature))
            throw new InvalidDataException("Not a compound-file MSI.");

        var cfb = new CompoundFile(reader, header, ct);
        await cfb.ReadDirectoryAsync();
        if (!cfb.TryGet("Property", out Entry properties)) return new(null, null);
        if (!cfb.TryGet("_StringPool", out Entry pool) || !cfb.TryGet("_StringData", out Entry data))
            throw new InvalidDataException("Missing MSI string-table streams.");

        byte[] poolBytes = await cfb.ReadStreamAsync(pool);
        byte[] propertyBytes = await cfb.ReadStreamAsync(properties);
        if (poolBytes.Length < 4 || poolBytes.Length % 4 != 0)
            throw new InvalidDataException("Malformed MSI string pool.");

        int idWidth = (U16(poolBytes, 2) & 0x8000) != 0 ? 3 : 2;
        if (propertyBytes.Length % (2 * idWidth) != 0)
            throw new InvalidDataException("Malformed MSI Property table.");

        var positions = new List<(int Offset, int Size)> { (0, 0) };
        int offset = 0;
        for (int i = 4; i < poolBytes.Length; i += 4)
        {
            int length = U16(poolBytes, i);
            if (length == 0 && U16(poolBytes, i + 2) != 0)
                throw new NotSupportedException("MSI uses extended-length string-pool entries.");
            if (length > data.Size - offset)
                throw new InvalidDataException("MSI string record exceeds the data stream.");
            positions.Add((offset, length));
            offset += length;
        }
        if (data.Size != offset)
            throw new InvalidDataException("MSI string pool and data lengths differ.");

        byte[] dataBytes = await cfb.ReadStreamAsync(data);
        int rows = propertyBytes.Length / (2 * idWidth);
        string? version = null;
        for (int i = 0; i < rows; i++)
        {
            // MSI table streams are stored column-major, not as serialized rows.
            int keyId = ReadId(propertyBytes, i * idWidth, idWidth);
            int valueId = ReadId(propertyBytes, (rows + i) * idWidth, idWidth);
            if (keyId <= 0 || keyId >= positions.Count || valueId >= positions.Count)
                throw new InvalidDataException("MSI Property table has an invalid string ID.");

            var key = positions[keyId];
            if (!dataBytes.AsSpan(key.Offset, key.Size).SequenceEqual("ProductVersion"u8)) continue;
            if (version is not null) throw new InvalidDataException("Duplicate MSI ProductVersion.");
            var value = positions[valueId];
            if (value.Size is 0 or > 64 || !IsVersion(dataBytes.AsSpan(value.Offset, value.Size)))
                throw new InvalidDataException("MSI ProductVersion is not a dotted decimal version.");
            version = Encoding.ASCII.GetString(dataBytes, value.Offset, value.Size);
        }
        return new(null, version);
    }

    private static int ReadId(byte[] bytes, int offset, int width) =>
        U16(bytes, offset) + (width == 3 ? bytes[offset + 2] << 16 : 0);

    private static bool IsVersion(ReadOnlySpan<byte> bytes)
    {
        int dots = 0, digits = 0;
        foreach (byte value in bytes)
        {
            if (value is >= (byte)'0' and <= (byte)'9') digits++;
            else if (value == (byte)'.' && digits > 0) { dots++; digits = 0; }
            else return false;
        }
        return digits > 0 && dots is >= 1 and <= 3;
    }

    private static ushort U16(byte[] bytes, int offset) =>
        BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(offset));
    private static uint U32(byte[] bytes, int offset) =>
        BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(offset));
    private static ulong U64(byte[] bytes, int offset) =>
        BinaryPrimitives.ReadUInt64LittleEndian(bytes.AsSpan(offset));

    private readonly record struct Entry(byte Type, uint Start, long Size, uint Child, uint Left, uint Right, string Name);

    private sealed class CompoundFile
    {
        private readonly IRangeReader reader;
        private readonly CancellationToken ct;
        private readonly int sectorSize;
        private readonly int major;
        private readonly uint directoryStart;
        private readonly uint fatCount;
        private readonly uint miniFatStart;
        private readonly uint miniFatCount;
        private readonly uint difatCount;
        private uint nextDifat;
        private uint visitedDifat;
        private readonly List<uint> fatSectors = [];
        private readonly HashSet<uint> fatSeen = [];
        private readonly HashSet<uint> difatSeen = [];
        private readonly Dictionary<uint, byte[]> sectorCache = [];
        private readonly List<uint> directories = [];
        private readonly HashSet<uint> directorySeen = [];
        private readonly List<uint> miniFatSectors = [];
        private readonly HashSet<uint> miniFatSeen = [];
        private readonly List<uint> rootSectors = [];
        private readonly HashSet<uint> rootSeen = [];
        private readonly Dictionary<string, Entry> files = new(StringComparer.Ordinal);
        private Entry root;

        internal CompoundFile(IRangeReader reader, byte[] header, CancellationToken ct)
        {
            this.reader = reader;
            this.ct = ct;
            major = U16(header, 26);
            int shift = U16(header, 30);
            if ((major, shift) is not ((3, 9) or (4, 12)))
                throw new NotSupportedException("Unsupported CFB format or sector size.");
            if (U16(header, 28) != 0xfffe || U16(header, 32) != 6 || U32(header, 56) != 4096)
                throw new InvalidDataException("Invalid CFB byte order, mini sector size, or cutoff.");
            sectorSize = 1 << shift;
            if (reader.Length is long fileLength && (fileLength < sectorSize * 2 || fileLength % sectorSize != 0))
                throw new InvalidDataException("Invalid compound file length.");

            directoryStart = U32(header, 48);
            fatCount = U32(header, 44);
            miniFatStart = U32(header, 60);
            miniFatCount = U32(header, 64);
            nextDifat = U32(header, 68);
            difatCount = U32(header, 72);
            if (fatCount == 0 || (reader.Length is long size && fatCount >= size / sectorSize))
                throw new InvalidDataException("Invalid CFB FAT sector count.");
            for (int i = 0; i < Math.Min(fatCount, 109u); i++)
                AddFatSector(U32(header, 76 + i * 4));
        }

        internal bool TryGet(string name, out Entry entry) => files.TryGetValue(name, out entry);

        internal async Task ReadDirectoryAsync()
        {
            root = await ReadEntryAsync(0);
            if (root.Type != 5) throw new InvalidDataException("Invalid CFB root entry.");
            var pending = new Stack<uint>();
            var seen = new HashSet<uint>();
            pending.Push(root.Child);
            while (pending.TryPop(out uint id))
            {
                ct.ThrowIfCancellationRequested();
                if (id == Free) continue;
                if (id == 0 || !seen.Add(id) || id >= MaxDirectoryEntries)
                    throw new InvalidDataException("Invalid or cyclic CFB directory.");
                Entry entry = await ReadEntryAsync(id);
                pending.Push(entry.Left);
                pending.Push(entry.Right);
                if (entry.Type == 2 && entry.Name is "Property" or "_StringPool" or "_StringData" &&
                    !files.TryAdd(entry.Name, entry))
                    throw new InvalidDataException("Duplicate MSI metadata stream.");
            }
        }

        internal async Task<byte[]> ReadStreamAsync(Entry entry)
        {
            if (entry.Size < 0 || entry.Size > MaxMetadataBytes)
                throw new NotSupportedException("MSI metadata stream is too large for partial discovery.");
            byte[] result = new byte[(int)entry.Size];
            bool mini = entry.Size < 4096;
            int unit = mini ? 64 : sectorSize;
            var seen = new HashSet<uint>();
            uint id = entry.Start;
            for (int offset = 0; offset < result.Length; offset += unit)
            {
                ct.ThrowIfCancellationRequested();
                if (id > MaxSector || !seen.Add(id))
                    throw new InvalidDataException("Invalid or cyclic CFB stream chain.");
                int take = Math.Min(unit, result.Length - offset);
                if (mini)
                {
                    long miniOffset = (long)id * unit;
                    if (miniOffset + unit > root.Size)
                        throw new InvalidDataException("Mini stream lies outside the root stream.");
                    uint backing = await ChainSectorAsync(root.Start, (int)(miniOffset / sectorSize), rootSectors, rootSeen);
                    byte[] backingBytes = await SectorAsync(backing);
                    backingBytes.AsSpan((int)(miniOffset % sectorSize), take).CopyTo(result.AsSpan(offset));
                }
                else
                {
                    byte[] sectorBytes = await SectorAsync(id);
                    sectorBytes.AsSpan(0, take).CopyTo(result.AsSpan(offset));
                }
                // Validate the chain terminator as well as avoiding reads of unrelated streams.
                id = mini ? await MiniNextAsync(id) : await FatNextAsync(id);
            }
            if (result.Length > 0 && id != End) throw new InvalidDataException("CFB stream chain does not match its length.");
            return result;
        }

        private async ValueTask<Entry> ReadEntryAsync(uint id)
        {
            int entriesPerSector = sectorSize / 128;
            uint sector = await ChainSectorAsync(directoryStart, (int)(id / entriesPerSector), directories, directorySeen);
            byte[] bytes = await SectorAsync(sector);
            int offset = (int)(id % entriesPerSector) * 128;
            byte type = bytes[offset + 66];
            if (type is not (1 or 2 or 5)) throw new InvalidDataException("Unexpected CFB directory entry type.");
            ushort nameLength = U16(bytes, offset + 64);
            if (nameLength < 2 || nameLength > 64 || nameLength % 2 != 0 ||
                U16(bytes, offset + nameLength - 2) != 0)
                throw new InvalidDataException("Invalid CFB directory name.");
            string name = DecodeName(Encoding.Unicode.GetString(bytes, offset, nameLength - 2));
            ulong size = major == 3 ? U32(bytes, offset + 120) : U64(bytes, offset + 120);
            if (size > long.MaxValue) throw new InvalidDataException("Invalid CFB stream length.");
            return new(type, U32(bytes, offset + 116), (long)size, U32(bytes, offset + 76),
                U32(bytes, offset + 68), U32(bytes, offset + 72), name);
        }

        private async ValueTask<uint> ChainSectorAsync(uint first, int index, List<uint> list, HashSet<uint> seen)
        {
            if (index >= MaxMetadataBytes / sectorSize)
                throw new NotSupportedException("CFB metadata addressing exceeds the sector budget.");
            while (list.Count <= index)
            {
                uint id = list.Count == 0 ? first : await FatNextAsync(list[^1]);
                if (id > MaxSector || !seen.Add(id))
                    throw new InvalidDataException("Invalid or cyclic CFB sector chain.");
                list.Add(id);
            }
            return list[index];
        }

        private async ValueTask<uint> MiniNextAsync(uint id)
        {
            uint perSector = (uint)sectorSize / 4;
            if (id / perSector >= miniFatCount)
                throw new InvalidDataException("CFB mini sector lies outside the MiniFAT.");
            uint sector = await ChainSectorAsync(miniFatStart, (int)(id / perSector), miniFatSectors, miniFatSeen);
            return U32(await SectorAsync(sector), (int)(id % perSector) * 4);
        }

        private async ValueTask<uint> FatNextAsync(uint id)
        {
            uint perSector = (uint)sectorSize / 4;
            uint index = id / perSector;
            if (index >= fatCount) throw new InvalidDataException("CFB sector lies outside the FAT.");
            while (fatSectors.Count <= index)
            {
                if (++visitedDifat > difatCount || nextDifat > MaxSector || !difatSeen.Add(nextDifat))
                    throw new InvalidDataException("Invalid or cyclic CFB DIFAT chain.");
                byte[] sector = await SectorAsync(nextDifat);
                for (int i = 0; i < perSector - 1 && fatSectors.Count < fatCount; i++)
                    AddFatSector(U32(sector, i * 4));
                nextDifat = U32(sector, sectorSize - 4);
            }
            return U32(await SectorAsync(fatSectors[(int)index]), (int)(id % perSector) * 4);
        }

        private void AddFatSector(uint id)
        {
            if (id > MaxSector || !fatSeen.Add(id)) throw new InvalidDataException("Invalid or duplicate CFB FAT sector.");
            fatSectors.Add(id);
        }

        private async ValueTask<byte[]> SectorAsync(uint id)
        {
            long offset = ((long)id + 1) * sectorSize;
            if (id > MaxSector || (reader.Length is long length && offset > length - sectorSize))
                throw new InvalidDataException("CFB sector lies outside the file.");
            if (!sectorCache.TryGetValue(id, out byte[]? bytes))
            {
                if (sectorCache.Count >= MaxMetadataBytes / sectorSize)
                    throw new NotSupportedException("CFB sector read limit exceeded.");
                bytes = await reader.ReadAsync(offset, sectorSize, ct);
                sectorCache.Add(id, bytes);
            }
            return bytes;
        }

        private static string DecodeName(string name)
        {
            if (name.Length == 0 || name[0] != 0x4840) return "";
            const string alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._";
            var result = new StringBuilder();
            foreach (char value in name.AsSpan(1))
            {
                if (value is >= '\u3800' and < '\u4800')
                {
                    int pair = value - 0x3800;
                    result.Append(alphabet[pair & 63]).Append(alphabet[pair >> 6]);
                }
                else if (value is >= '\u4800' and < '\u4840') result.Append(alphabet[value - 0x4800]);
                else result.Append(value);
            }
            return result.ToString();
        }
    }
}
