using System.Text;

namespace VersionCheck.Cli;

internal static class AppDefinitionTests
{
    internal static async Task RunAsync()
    {
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"), "Test Application");
        Directory.CreateDirectory(root);
        var path = Path.Combine(root, "AppInfo.xml");
        try
        {
            VersionRequest Read(string xml)
            {
                File.WriteAllText(path, xml);
                return AppDefinitionReader.Read(path);
            }

            var app = Read("""
                <application>
                    <version><unknown TYPE="GitHub">
                        <tagPattern>^v([0-9.]+)$</tagPattern>
                        <ignoreversion>1.0</ignoreversion>
                        <IgnoreVersion>2.0</IgnoreVersion>
                    </unknown></version>
                    <download type="direct"><uri>https://example.test/no.exe</uri></download>
                    <download type="GiThUb">
                        <Owner>Lexikos</Owner><Repository>AutoHotkey_L</Repository>
                        <Filter>^AutoHotkey_[0-9.]+_setup\.exe$</Filter>
                    </download>
                    <download type="github"><owner>another</owner><repository>different</repository></download>
                </application>
                """);
            Equal("Test Application", app.Application);
            var github = app.Sources.Single();
            Equal("github", github.Kind);
            Equal("Lexikos", github.Settings["owner"]);
            Equal("AutoHotkey_L", github.Settings["repository"]);
            Equal(@"^AutoHotkey_[0-9.]+_setup\.exe$", github.Settings["filter"]);
            Equal("^v([0-9.]+)$", github.Settings["tagPattern"]);
            Equal("1.0;2.0", github.Settings["ignoreVersion"]);

            var explicitRepo = Read("""
                <application><version><unknown type="github">
                    <owner>override</owner><repository>repo</repository>
                </unknown></version>
                <download type="github"><owner>unrelated</owner><repository>repo</repository><filter>wrong</filter></download>
                <download type="github"><owner>Override</owner><repository>Repo</repository><filter>right</filter></download>
                </application>
                """);
            Equal("right", explicitRepo.Sources.Single().Settings["filter"]);

            var legacy = Read("""
                <application><version><unknown>
                    <uri> https://example.test/releases </uri>
                    <patterns><Pattern>Version+(%5B0-9.%5D%2B)</Pattern></patterns>
                    <format><pattern>%28a%29</pattern><string>{0}</string></format>
                </unknown></version></application>
                """).Sources.Single();
            Equal("web-regex", legacy.Kind);
            Equal("https://example.test/releases", legacy.Settings["uri"]);
            Equal("Version ([0-9.]+)", legacy.Settings["pattern"]);
            Equal("1", legacy.Settings["patternCount"]);
            Equal("(a)", legacy.Settings["formatPattern"]);
            Equal("{0}", legacy.Settings["formatString"]);

            var multistep = Read("""
                <application><version><unknown>
                    <uri>https://example.test/releases</uri>
                    <patterns><pattern>A</pattern><pattern>B</pattern></patterns>
                </unknown></version></application>
                """).Sources.Single();
            Equal("2", multistep.Settings["patternCount"]);
            if (multistep.Settings.ContainsKey("pattern"))
                throw new Exception("A multi-step legacy recipe must not be reduced to the first regular expression.");

            var ordered = Read("""
                <Application><Version>
                    <unknown><uri>https://example.test/legacy</uri></unknown>
                    <Sources>
                        <Source type="GitHub"><owner>demo</owner><repository>tool</repository><filter>%2B</filter></Source>
                        <Source type="web-regex">
                            <URI>https://example.test/version</URI><pattern> ([0-9.]+)%2B </pattern>
                        </Source>
                        <Source type="remote-exe"><uri>https://example.test/installer.exe</uri><prefer>product</prefer></Source>
                    </Sources>
                </Version></Application>
                """);
            Equal(3, ordered.Sources.Count);
            Equal("github", ordered.Sources[0].Kind);
            Equal("%2B", ordered.Sources[0].Settings["filter"]);
            Equal("web-regex", ordered.Sources[1].Kind);
            Equal(" ([0-9.]+)%2B ", ordered.Sources[1].Settings["pattern"]);
            Equal("https://example.test/version", ordered.Sources[1].Settings["uri"]);
            Equal("remote-exe", ordered.Sources[2].Kind);
            Equal("product", ordered.Sources[2].Settings["prefer"]);

            Reject(() => Read("""<!DOCTYPE application [<!ENTITY x SYSTEM "file:///sensitive-fixture">]><application>&x;</application>"""));
            Reject(() => Read("<application>" + new string(' ', 256 * 1024) + "</application>"));
            Reject(() => Read("<application><version><sources /></version></application>"));
            Reject(() => Read("<application><version><sources><source /></sources></version></application>"));
            Reject(() => Read("<application><version><sources><source type='test'><uri>one</uri><Uri>two</Uri></source></sources></version></application>"));
            Reject(() => Read("<application><version><unknown type='github'><owner>partial</owner></unknown></version></application>"));

            const string utf16 = """<?xml version="1.0" encoding="UTF-16"?><application><version><unknown><uri>https://example.test</uri></unknown></version></application>""";
            await File.WriteAllTextAsync(path, utf16, Encoding.Unicode);
            Equal("web-regex", AppDefinitionReader.Read(path).Sources.Single().Kind);
        }
        finally
        {
            Directory.Delete(Path.GetDirectoryName(root)!, recursive: true);
        }
    }

    private static void Equal<T>(T expected, T actual)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
            throw new Exception($"App definition expectation not met: expected '{expected}', got '{actual}'.");
    }

    private static void Reject(Action action)
    {
        try { action(); }
        catch (InvalidDataException) { return; }
        throw new Exception("Invalid XML app definition was accepted.");
    }
}
