using VersionCheck.RemoteVersion;

await HttpRangeTests.RunAsync();
await PeTests.RunAsync();
await MsiTests.RunAsync();
await CliTests.RunAsync();
Console.WriteLine("All remote installer version tests passed.");
