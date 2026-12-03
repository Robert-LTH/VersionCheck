using System.Collections.ObjectModel;
using System.Globalization;
using System.Net;
using System.Xml;
using System.Xml.Linq;

namespace VersionCheck.Cli;

/// <summary>Reads VersionCheck's legacy AppInfo.xml and the opt-in ordered source list.</summary>
public static class AppDefinitionReader
{
    private const int MaxConfigSize = 256 * 1024;
    private const int MaxSources = 32;

    public static VersionRequest Read(string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        string fullPath = Path.GetFullPath(path);
        XDocument document;
        try
        {
            using var stream = File.OpenRead(fullPath);
            if (stream.Length > MaxConfigSize)
                throw Invalid("App definition exceeds the size limit.");
            var settings = new XmlReaderSettings
            {
                DtdProcessing = DtdProcessing.Prohibit,
                XmlResolver = null,
                MaxCharactersInDocument = MaxConfigSize,
            };
            using var reader = XmlReader.Create(stream, settings);
            document = XDocument.Load(reader);
        }
        catch (XmlException)
        {
            throw Invalid("App definition is not valid XML, exceeds the size limit, or uses a DTD.");
        }
        catch (UnauthorizedAccessException)
        {
            throw Invalid("App definition could not be opened.");
        }
        catch (IOException)
        {
            throw Invalid("App definition could not be read.");
        }

        XElement root = document.Root ?? throw Invalid("App definition is empty.");
        if (!Matches(root.Name, "application"))
            throw Invalid("Expected an application root element.");
        // Preserve the application key used by the legacy PowerShell entry point.
        string application = Path.GetFileName(Path.GetDirectoryName(fullPath))
            ?? throw Invalid("App definition has no parent application directory.");
        if (string.IsNullOrWhiteSpace(application))
            application = Path.GetFileNameWithoutExtension(fullPath);
        var version = Single(root, "version") ?? throw Invalid("Missing version configuration.");
        var ordered = Single(version, "sources");
        var sources = ordered is null
            ? new[] { ReadLegacy(root, Single(version, "unknown") ?? throw Invalid("Missing version source configuration.")) }
            : ReadOrdered(ordered);
        return new VersionRequest(application, Array.AsReadOnly(sources));
    }

    private static VersionSourceSpec[] ReadOrdered(XElement list)
    {
        var elements = list.Elements().Take(MaxSources + 1).ToArray();
        if (elements.Length is 0 or > MaxSources || elements.Any(x => !Matches(x.Name, "source")))
            throw Invalid("Expected 1 to 32 ordered source elements.");

        return elements.Select(source =>
        {
            var kind = Kind(source);
            var values = NewSettings();
            foreach (var group in source.Elements().GroupBy(e => e.Name.LocalName, StringComparer.OrdinalIgnoreCase))
            {
                if (group.Any(e => e.Name.Namespace != XNamespace.None || e.HasElements || e.HasAttributes))
                    throw Invalid("Source settings must be plain scalar elements.");
                var key = group.Key;
                if (key.Equals("ignoreVersion", StringComparison.OrdinalIgnoreCase))
                {
                    AddIgnored(values, group);
                    continue;
                }
                if (group.Count() != 1)
                    throw Invalid("A source setting was declared more than once.");
                values.Add(key, Scalar(group.First(), IsRegex(key)));
            }
            return Spec(kind, values);
        }).ToArray();
    }

    private static VersionSourceSpec ReadLegacy(XElement root, XElement source)
    {
        var kind = Attribute(source, "type")?.Trim();
        if (string.IsNullOrEmpty(kind))
            kind = "web-regex";
        else
            kind = Kind(source);

        var values = NewSettings();
        AddIgnored(values, Children(source, "ignoreVersion"));
        if (kind == "github")
        {
            var owner = NonEmpty(Value(source, "owner"));
            var repo = NonEmpty(Value(source, "repository"));
            if (string.IsNullOrWhiteSpace(owner) != string.IsNullOrWhiteSpace(repo))
                throw Invalid("A GitHub source must specify both owner and repository, or neither.");
            var downloads = Children(root, "download")
                .Where(e => string.Equals(Attribute(e, "type")?.Trim(), "github", StringComparison.OrdinalIgnoreCase));
            var download = string.IsNullOrWhiteSpace(owner)
                ? downloads.FirstOrDefault()
                : downloads.FirstOrDefault(e =>
                    string.Equals(Value(e, "owner"), owner, StringComparison.OrdinalIgnoreCase) &&
                    string.Equals(Value(e, "repository"), repo, StringComparison.OrdinalIgnoreCase));

            AddIfPresent(values, "owner", owner ?? (download is null ? null : Value(download, "owner")));
            AddIfPresent(values, "repository", repo ?? (download is null ? null : Value(download, "repository")));
            if (!values.ContainsKey("owner") || !values.ContainsKey("repository"))
                throw Invalid("GitHub source requires owner and repository in the version or download configuration.");
            var filter = NonEmpty(Value(source, "filter", preserveSpace: true));
            AddIfPresent(values, "filter", filter ?? (download is null ? null : Value(download, "filter", preserveSpace: true)));
            AddIfPresent(values, "tagPattern", Value(source, "tagPattern", preserveSpace: true));
        }
        else if (kind == "web-regex")
        {
            AddIfPresent(values, "uri", Value(source, "uri"));
            var patternList = Single(source, "patterns");
            var patterns = patternList is null ? Array.Empty<XElement>() : Children(patternList, "pattern").ToArray();
            values["patternCount"] = patterns.Length.ToString(CultureInfo.InvariantCulture);
            if (patterns.Length == 1)
                AddIfPresent(values, "pattern", WebUtility.UrlDecode(Scalar(patterns[0], preserveSpace: true)));
            // Keep additional legacy transforms visible to providers rather than discarding them.
            var format = Single(source, "format");
            if (format is not null)
            {
                var formatPattern = Value(format, "pattern", preserveSpace: true);
                AddIfPresent(values, "formatPattern", formatPattern is null ? null : WebUtility.UrlDecode(formatPattern));
                AddIfPresent(values, "formatString", Value(format, "string", preserveSpace: true));
            }
        }
        else
        {
            // Carry through provider-specific legacy attributes/children which use simple scalar values.
            foreach (var child in source.Elements().Where(e => e.Name.Namespace == XNamespace.None &&
                         !e.HasElements && !Matches(e.Name, "ignoreVersion")))
            {
                if (!values.TryAdd(child.Name.LocalName, Scalar(child, IsRegex(child.Name.LocalName))))
                    throw Invalid("A legacy source setting was declared more than once.");
            }
        }
        return Spec(kind, values);
    }

    private static string Kind(XElement element)
    {
        var kind = Attribute(element, "type")?.Trim();
        if (string.IsNullOrEmpty(kind) || kind.Length > 64 ||
            !char.IsAsciiLetterOrDigit(kind[0]) ||
            kind.Any(c => !char.IsAsciiLetterOrDigit(c) && c != '-'))
            throw Invalid("Invalid source type.");
        return kind.ToLowerInvariant();
    }

    private static bool IsRegex(string key) =>
        key.Equals("pattern", StringComparison.OrdinalIgnoreCase) ||
        key.Equals("filter", StringComparison.OrdinalIgnoreCase) ||
        key.Equals("tagPattern", StringComparison.OrdinalIgnoreCase) ||
        key.Equals("formatPattern", StringComparison.OrdinalIgnoreCase);

    private static IEnumerable<XElement> Children(XElement element, string name) =>
        element.Elements().Where(e => Matches(e.Name, name));

    private static XElement? Single(XElement element, string name)
    {
        var nodes = Children(element, name).Take(2).ToArray();
        if (nodes.Length > 1)
            throw Invalid("An application configuration element was declared more than once.");
        return nodes.FirstOrDefault();
    }

    private static string? Attribute(XElement element, string name)
    {
        var nodes = element.Attributes().Where(a => Matches(a.Name, name)).Take(2).ToArray();
        if (nodes.Length > 1)
            throw Invalid("An application configuration attribute was declared more than once.");
        return nodes.FirstOrDefault()?.Value;
    }

    private static string? Value(XElement element, string name, bool preserveSpace = false) =>
        Single(element, name) is { } child ? Scalar(child, preserveSpace) : null;

    private static string Scalar(XElement element, bool preserveSpace)
    {
        if (element.HasElements)
            throw Invalid("Expected a plain scalar setting.");
        return preserveSpace ? element.Value : element.Value.Trim();
    }

    private static bool Matches(XName actual, string expected) =>
        actual.Namespace == XNamespace.None && actual.LocalName.Equals(expected, StringComparison.OrdinalIgnoreCase);

    private static void AddIgnored(Dictionary<string, string> target, IEnumerable<XElement> elements)
    {
        var values = elements.Select(e => Scalar(e, preserveSpace: false)).Where(v => v.Length != 0).ToArray();
        if (values.Length > 0)
            target.Add("ignoreVersion", string.Join(';', values));
    }

    private static Dictionary<string, string> NewSettings() => new(StringComparer.OrdinalIgnoreCase);

    private static string? NonEmpty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value;

    private static void AddIfPresent(Dictionary<string, string> target, string key, string? value)
    {
        if (!string.IsNullOrWhiteSpace(value))
            target.Add(key, value);
    }

    private static VersionSourceSpec Spec(string kind, Dictionary<string, string> values) =>
        new(kind, new ReadOnlyDictionary<string, string>(values));

    private static InvalidDataException Invalid(string message) => new(message);
}
