using VersionCheck.Cli;

await AppDefinitionTests.RunAsync();
await GitHubTests.RunAsync();
await DiscoveryTests.RunAsync();
Console.WriteLine("All .NET VersionCheck pilot tests passed.");
