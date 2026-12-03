using System.Buffers.Binary;
using System.Text;

namespace VersionCheck.RemoteVersion;

internal static class MsiTests
{
    private const uint End = 0xfffffffe;
    private const uint Free = 0xffffffff;
    private const uint Fat = 0xfffffffd;

    internal static async Task RunAsync()
    {
        foreach (bool regular in new[] { false, true })
        foreach (int sectorSize in new[] { 512, 4096 })
        {
            byte[] image = BuildImage(regularData: regular, sectorSize: sectorSize);
            var reader = new TestReader(image);
            FileVersions result = await MsiVersionReader.ReadAsync(reader, CancellationToken.None);
            Check(result.FileVersion is null && result.ProductVersion == "12.34.567", "MSI product version differs.");
            long cabinetOffset = 16L * sectorSize;
            Check(reader.Reads.All(range => range.Offset + range.Count <= cabinetOffset), "Embedded cabinet was requested.");
            Check(reader.Reads.Sum(x => x.Count) < image.Length / 4, "MSI probe read too much.");
        }

        FileVersions missing = await MsiVersionReader.ReadAsync(new TestReader(BuildImage(hasVersion: false)), CancellationToken.None);
        Check(missing.ProductVersion is null, "Missing ProductVersion should stay unknown.");

        byte[] bad = BuildImage();
        Put32(bad, 4 * 512, 0); // First MiniFAT stream references itself.
        try
        {
            await MsiVersionReader.ReadAsync(new TestReader(bad), CancellationToken.None);
            throw new Exception("Cyclic MiniFAT unexpectedly returned a version.");
        }
        catch (InvalidDataException) { }
    }

    internal static byte[] BuildImage() => BuildImage(false, 512);

    private static byte[] BuildImage(bool regularData = false, int sectorSize = 512, bool hasVersion = true)
    {
        const int cabinetStart = 15, cabinetSectors = 235, totalSectors = cabinetStart + cabinetSectors;
        const int fatStart = 0, directoryStart = 1, rootStart = 2, miniFatStart = 3, dataStart = 4;
        int fatWords = sectorSize / 4;
        int fatCount = (totalSectors + fatWords - 1) / fatWords;
        // The extra FAT pages are after the payload and never needed to resolve its version.
        int total = totalSectors + fatCount - 1;
        byte[] image = new byte[(total + 1) * sectorSize];
        new byte[] { 0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1 }.CopyTo(image, 0);
        Put16(image, 24, 0x3e);
        Put16(image, 26, sectorSize == 512 ? (ushort)3 : (ushort)4);
        Put16(image, 28, 0xfffe);
        Put16(image, 30, sectorSize == 512 ? (ushort)9 : (ushort)12);
        Put16(image, 32, 6);
        Put32(image, 40, sectorSize == 4096 ? 1u : 0u);
        Put32(image, 44, (uint)fatCount);
        Put32(image, 48, directoryStart);
        Put32(image, 56, 4096);
        Put32(image, 60, miniFatStart);
        Put32(image, 64, 1);
        Put32(image, 68, End);
        for (int i = 0; i < 109; i++)
            Put32(image, 76 + i * 4, i < fatCount ? (uint)FatId(i) : Free);
        int FatId(int i) => i == 0 ? fatStart : totalSectors + i - 1;
        int FileOffset(int id) => (id + 1) * sectorSize;
        void SetFat(int id, uint next) => Put32(image, FileOffset(FatId(id / fatWords)) + (id % fatWords) * 4, next);
        for (int i = 0; i < fatCount; i++) Array.Fill(image, (byte)0xff, FileOffset(FatId(i)), sectorSize);
        for (int i = 0; i < fatCount; i++) SetFat(FatId(i), Fat);
        SetFat(directoryStart, sectorSize == 512 ? 13u : End);
        if (sectorSize == 512) SetFat(13, End);
        SetFat(rootStart, End);
        SetFat(miniFatStart, End);
        for (int i = cabinetStart; i < totalSectors; i++) SetFat(i, i + 1 == totalSectors ? End : (uint)(i + 1));

        string[] strings = [hasVersion ? "ProductVersion" : "AnotherVersion", "12.34.567", "ProductName", "Example MSI"];
        if (regularData) strings = [.. strings, new string('a', 4500)];
        byte[] pool = new byte[(strings.Length + 1) * 4];
        int strOffset = 0;
        byte[] data = new byte[strings.Sum(value => value.Length)];
        for (int i = 0; i < strings.Length; i++)
        {
            Put16(pool, (i + 1) * 4, (ushort)strings[i].Length);
            Put16(pool, (i + 1) * 4 + 2, 1);
            strOffset += Encoding.ASCII.GetBytes(strings[i], data.AsSpan(strOffset));
        }

        uint dataSector = regularData ? dataStart : 2u;
        if (regularData)
        {
            data.CopyTo(image, FileOffset(dataStart));
            int sectors = (data.Length + sectorSize - 1) / sectorSize;
            for (int i = 0; i < sectors; i++) SetFat(dataStart + i, i + 1 == sectors ? End : (uint)(dataStart + i + 1));
        }
        else data.CopyTo(image, FileOffset(rootStart) + 128);

        pool.CopyTo(image, FileOffset(rootStart));
        byte[] property = [1, 0, 3, 0, 2, 0, 4, 0]; // names, then values
        property.CopyTo(image, FileOffset(rootStart) + 64);
        Array.Fill(image, (byte)0xff, FileOffset(miniFatStart), sectorSize);
        Put32(image, FileOffset(miniFatStart), End);
        Put32(image, FileOffset(miniFatStart) + 4, End);
        if (!regularData) Put32(image, FileOffset(miniFatStart) + 8, End);

        void WriteDirectory(int id, string name, byte type, uint start, uint size, uint child = Free, uint left = Free, uint right = Free)
        {
            int offset = sectorSize == 512 && id >= 4 ? FileOffset(13) + (id - 4) * 128 : FileOffset(directoryStart) + id * 128;
            byte[] encoded = Encoding.Unicode.GetBytes(name + '\0');
            encoded.CopyTo(image, offset);
            Put16(image, offset + 64, (ushort)encoded.Length);
            image[offset + 66] = type;
            image[offset + 67] = 1;
            Put32(image, offset + 68, left);
            Put32(image, offset + 72, right);
            Put32(image, offset + 76, child);
            Put32(image, offset + 116, start);
            Put32(image, offset + 120, size);
        }

        WriteDirectory(0, "Root Entry", 5, rootStart, 192, child: 2);
        WriteDirectory(1, EncodeName("_StringPool"), 2, 0, (uint)pool.Length);
        WriteDirectory(2, EncodeName("Property"), 2, 1, (uint)property.Length, left: 3, right: 1);
        WriteDirectory(3, EncodeName("_StringData"), 2, dataSector, (uint)data.Length, left: 4);
        WriteDirectory(4, "payload.cab", 2, cabinetStart, cabinetSectors * (uint)sectorSize);
        return image;
    }

    private static string EncodeName(string name)
    {
        const string alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._";
        var value = new StringBuilder("\u4840");
        for (int i = 0; i < name.Length; i += 2)
        {
            int first = alphabet.IndexOf(name[i]);
            value.Append((char)(i + 1 == name.Length ? 0x4800 + first :
                0x3800 + (alphabet.IndexOf(name[i + 1]) << 6) + first));
        }
        return value.ToString();
    }

    private static void Put16(byte[] bytes, int offset, ushort value) => BinaryPrimitives.WriteUInt16LittleEndian(bytes.AsSpan(offset), value);
    private static void Put32(byte[] bytes, int offset, uint value) => BinaryPrimitives.WriteUInt32LittleEndian(bytes.AsSpan(offset), value);
    private static void Check(bool condition, string message) { if (!condition) throw new Exception(message); }

    private sealed class TestReader(byte[] image) : IRangeReader
    {
        public long? Length => image.Length;
        public List<(long Offset, int Count)> Reads { get; } = [];
        public ValueTask<byte[]> ReadAsync(long offset, int count, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            Reads.Add((offset, count));
            return ValueTask.FromResult(image.AsSpan((int)offset, count).ToArray());
        }
    }
}
