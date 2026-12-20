# VersionCheck

VersionCheck's primary function is read-only version discovery. Use the .NET
CLI for everyday version checks. It does not need PowerShell, download or
execute installers, or create packages.

## Start with the .NET CLI

Download the self-contained Windows or Linux x64 archive from the
[latest release](https://github.com/Robert-LTH/VersionCheck/releases/latest).
Use the AppInfo definitions from the matching repository checkout or your
own catalog. For example, from that checkout (adjust the executable path to
where you extracted the archive):

```text
./cli/VersionCheck.Cli discover --apps Applications
./cli/VersionCheck.Cli discover --app Applications/AutoHotkey/AppInfo.xml
```

On Windows use `cli\VersionCheck.Cli.exe`. For machine-readable output, use
`--format jsonl` with `--apps`. A missing, unsupported or failed lookup stays
visible as an individual result; it is not silently retried by PowerShell.
For Azure DevOps discovery-only jobs, use
[`azure-pipelines.versioncheck-discovery.yml`](azure-pipelines.versioncheck-discovery.yml)
on a Windows or Linux agent. The existing parity and packaging templates
are separate.

## Legacy Windows packaging

PowerShell remains available for installer downloads, integrity and malware
checks, PSADT staging, and the existing packaged-version/Teams reports.
Keep using `versionscript.ps1` or `azure-pipelines.versioncheck.yml` for that
workflow; its internal lookup and report contract are preserved. Neither
the .NET discovery CLI nor its discovery-only pipeline replaces packaging.

Configure the legacy workflow with `Set-ScriptSettings.ps1` or a settings
file. Use `-DoDownload` to intentionally enable package download and PSADT
staging, `-SendToTeams` to send its version report, and `-Debug` to save a
transcript. Do not remove the PowerShell packaging implementation until its
consumers and behavior have been verified against a replacement.

## Read remote installer versions without a full download

The .NET 10 pilot reads Windows installer metadata over bounded HTTP byte
ranges. It neither downloads the entire installer nor executes it. Compile it
once on the host running version discovery:

```powershell
dotnet build src/VersionCheck.RemoteVersion -c Release
dotnet run --no-build -c Release --project src/VersionCheck.RemoteVersion -- exe https://example.com/app-setup.exe --prefer product
dotnet run --no-build -c Release --project src/VersionCheck.RemoteVersion -- msi https://example.com/app.msi
dotnet run -c Release --project tests/VersionCheck.RemoteVersion.Tests
```

The probe returns JSON with the status, selected version, available raw
version fields, body bytes read and range-request count. EXEs prefer
`FileVersion` unless `--prefer product` is set; the other field is used if the
preferred one is unavailable. MSI only reads `ProductVersion`. Prefer
vendor release metadata for MSI where available. Partial MSI parsing is
experimental and opt-in.

Options default to a 256 KiB body budget, 128 requests and an overall timeout
of 20 seconds. Exact partial responses and a stable strong ETag are required
when reading multiple ranges. Unknown versions, unsupported layouts, budget
limits and servers that send a full response never trigger a full installer
download. Exit code 0 means found, 1 means no usable result, and 2 means
invalid arguments.

VersionCheck supports this without changing existing app definitions.
Configure a version source such as the following (replace the URL):

```xml
<unknown type="remote-exe" prefer="product">
    <installerUri>https://example.com/app-setup.exe</installerUri>
</unknown>
```

For MSI use `type="remote-msi"`. To fall back to a **separate version page**,
also provide the usual `uri` and `patterns`; do not point that fallback at the
installer. The existing XML formatting rules still apply if a vendor's
display version needs normalization. For a deployed build, set
`VERSIONCHECK_REMOTE_VERSION_DLL` to the published assembly path if different
from the default Release output. Normal download, checksum, and malware
scanning are separate phases.

## Query Microsoft Store catalog versions

On a Windows agent with App Installer/WinGet and the
[`Microsoft.WinGet.Client` module](https://github.com/microsoft/winget-cli/blob/master/src/PowerShell/Help/Microsoft.WinGet.Client/Find-WinGetPackage.md)
installed, use the Store product ID as an opt-in version source:

```xml
<unknown type="msstore">
    <productId>9NBLGGH4NNS1</productId>
</unknown>
```

The example shows the ID format, not a guarantee that App Installer publishes
a numeric catalog version. The probe queries only `msstore`, by exact ID. It
does not install, download, or look up the installed app. It uses the catalog's
default available version. Store Win32 listings can expose a version; packaged
apps can return `Unknown`. See [Microsoft's Store metadata limitation](https://github.com/microsoft/winget-cli/issues/2374).

When the Store returns no comparable version, the lookup reports it as unknown.
Optionally configure the usual separate `uri` and `patterns` inside the same
`unknown` element to fall back to a vendor release page. Source access and
agreements should be prepared by an administrator; VersionCheck does not
install prerequisites or accept agreements itself. Existing recipes are
unchanged and the normal download workflow stays separate.

To check what the current agent can see before enabling a definition:

```powershell
Find-WinGetPackage -Id '<Store-product-id>' -Source msstore -MatchOption EqualsCaseInsensitive |
    Select-Object Id, Name, Version
```

### Verify downloaded files

Add the expected SHA-256 digest as the optional `sha256` attribute on the
individual `download` element. Replace this illustrative digest with the
publisher's checksum for the exact file and version you expect:

```xml
<download type="direct" sha256="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef">
    <uri>https://example.com/installer.msi</uri>
</download>
```

The digest must contain 64 hexadecimal characters. VersionCheck verifies the
temporary download before moving it into the package. An invalid or mismatched
digest stops the download and leaves pre-existing package files untouched.
Update the configured checksum when the expected file changes. Downloads
without the attribute retain their previous behavior.

## Repeatable packaging and pipeline runs

Existing `AppInfo.xml` definitions and Windows registry settings are supported.
For CI, copy `versioncheck.settings.example.json` and set `ApplicationShare`
and, for downloads, `PSADTSource`. Relative paths are resolved relative to the
configuration file. Keep Teams webhook credentials in the
`VERSIONCHECK_TEAMS_WEBHOOK_URI` secret environment variable. Include
`azure-pipelines.versioncheck.yml` as a steps template in a Windows job; use
the opt-in switches to enable downloads or Teams (the pipeline can provide
`VersionCheckTeamsWebhookUri` as a secret variable).

```powershell
./versionscript.ps1 -ConfigPath ./versioncheck.settings.json -ReportPath ./report.json
./versionscript.ps1 -ConfigPath ./versioncheck.settings.json -DoDownload -SendToTeams -ReportPath ./report.json
```

With both switches, downloads finish before Teams receives the outcome.
`-Path` still checks a single XML file. The report lists each application,
known/latest version, outcome, and per-file SHA-256 and verification result.
`Verified: false` means a SHA-256 was calculated but no expected digest was
available; it is not proof of authenticity. Download query strings and
credentials are not included. Failures are summarized in the report, while
the CMTrace log and optional `-Debug` transcript support troubleshooting.
The script exits nonzero when a requested run phase fails.

Packages are assembled under `.versioncheck-staging` within the application
directory. After all files and the completion manifest are ready, the package
is renamed into place on the same volume. A normal failure removes only its
own staging directory; a killed process may leave a staging directory that
is ignored by version discovery. Do not remove staged folders while a run
is active. An existing target without a valid completion manifest is never
overwritten. For legacy layouts, inspect existing version directories and
move any old incomplete package out of the app directory before adopting
this workflow; the format cannot reliably identify all incomplete legacy
packages from their folder names alone.

### Resolve GitHub release version and download together

For a release with a numeric tag and a suitable asset, set
`<unknown type="github"/>` instead of scraping a version from a web page.
The first GitHub `download` entry supplies the owner/repository if no explicit
owner and repository are set under `unknown`.

```xml
<version>
    <unknown type="github"/>
    <known><pattern>^([0-9.]+)</pattern></known>
</version>
<download type="github">
    <owner>example</owner>
    <repository>example-app</repository>
    <filter>^ExampleApp-.*-x64\.msi$</filter>
</download>
```

Use a filter that matches exactly one asset. For nonstandard tags specify
a `tagPattern` as an XML-escaped regex, with the numeric version in a capture
group. GitHub metadata is reused for matching downloads during the app run.
If GitHub supplies a SHA-256 digest it is verified by default; an explicit
`sha256` attribute takes precedence. Existing XML-based discovery and other
download providers remain available.

### Reuse one PSADT template

Keep a clean PSADT v3 source with standard installation phase markers. To
opt in, add a deployment declaration to the app XML. The packaged script
uses the shared runtime and references the exact staged installer selected
during packaging. Existing app-specific scripts are not migrated automatically.

```xml
<deployment>
    <installer type="msi" pattern="ExampleApp-*-x64.msi" arguments="ALLUSERS=1"/>
    <postInstall script="Hooks/PostInstall.ps1"/>
</deployment>
```

Use either an exact `file` or a `pattern`, and exactly one installer must
match. Supported types are `msi` and `exe`; an EXE requires silent arguments.
Optional `preInstall`, `postInstall` and `uninstall` hooks are small trusted
PowerShell scripts under the application directory. EXE uninstall requires
an explicit hook. Test the generated package on Windows before rollout.

## Optional malware scanning

On a Windows packaging agent with PowerShell 7 and active Microsoft Defender
Antivirus, set `"MalwareScanProvider": "Defender"` in the JSON settings.
The setting defaults to `None`. `MalwareScanTimeoutSeconds` is the maximum
wait per file (120 seconds by default; 1–3600 accepted). Run under an account
allowed to invoke the Defender on-demand scanner.

VersionCheck asks the local Defender engine to scan each staged download after
hash verification and before publishing the package. Only a successful clean
result allows publication. An unavailable scanner, timeout, changed file, or
nonzero exit blocks the new package without touching an earlier package. Defender
can use the same exit code for a detection and an error; both are reported as
`RejectedOrScanError`, not classified from localized console text. The JSON
report records the provider, verdict, scan time, SHA-256, and return code when
available, including for a blocked scan. This gate covers new packages, not
a retrospective audit of all packages already present.

VersionCheck does not send files to any external scanning API. Windows Defender
uses the host's existing cloud protection and automatic sample submission
policies. If files must never leave the environment, verify those policies on
the agent before using this provider. A private external scanner would require
a separate adapter and explicit approval of its data-handling rules.

[Defender command-line documentation](https://learn.microsoft.com/en-us/defender-endpoint/command-line-arguments-microsoft-defender-antivirus)

## Read-only .NET 10 pilot

The .NET 10 pilot runs alongside the existing PowerShell entry point; no
existing PowerShell AppInfo.xml changes or PSADT migrations are required.
Start with the existing AutoHotkey GitHub definition:

```powershell
dotnet run --project src/VersionCheck.Cli -- discover --app 'Applications/AutoHotkey/AppInfo.xml'
dotnet run --project tests/VersionCheck.Cli.Tests
dotnet build src/VersionCheck.Cli -c Release
pwsh -NoProfile -File tests/Compare-DotnetPilot.ps1 -CliDll src/VersionCheck.Cli/bin/Release/net10.0/VersionCheck.Cli.dll
```

The optional Azure DevOps jobs template `azure-pipelines.versioncheck-dotnet.yml`
runs the comparison on Windows. The parity test uses the same saved GitHub
response on both sides and compares results and contract shape; that fixture
contains sample metadata and does not attest to the real installer's hash.
Fixture mode matches the recorded repository, does not go online, and does
not fetch or execute installer payloads. Normal live discovery fetches
metadata only; it does not scan or publish packages or post to Teams.

The CLI writes one versioned JSON result to **stdout**. It uses
`Microsoft.Extensions.Logging` JSON console logs on **stderr** with UTC
timestamps, stable event IDs and structured lookup outcome fields. Request
URLs, credentials, raw response bodies and raw exception text are not logged.
Exit code 0 denotes found or explicitly ignored; 1 means no usable version;
2 indicates invalid arguments/configuration.

### Add a version provider or configure fallback

Each `IVersionSource` implements a stable key and returns a typed result,
candidate version and optional installer, or a diagnostic code. Register a
new provider in the CLI composition root; it does not require adding a branch
to `VersionDiscovery`. Opt in to an ordered list under `version` using
`sources`; when supplied, it replaces the old `unknown` element for the CLI:

```xml
<sources>
  <source type="github">
    <owner>example</owner>
    <repository>example-app</repository>
    <filter>^ExampleApp-.*-x64\.msi$</filter>
  </source>
  <source type="web-regex">
    <uri>https://example.com/releases</uri>
    <pattern>Stable version: ([0-9.]+)</pattern>
  </source>
</sources>
```

The first usable result wins. A deliberate ignore stops discovery. Missing,
ambiguous and failed sources are included in the attempts even if a configured
fallback succeeds. The existing PowerShell runner does not consume the new
`sources` list; keep its legacy `unknown` definition if running both.
The pilot implements GitHub Releases and a single-step UTF-8 web regex source.
Legacy multi-step scraping, version formatting and other providers still use
PowerShell. Typed verification, scan and package outcomes are defined for
future migration steps; they are not executed by the pilot.

## Compiled GitHub releases

Pushes to the default branch publish self-contained .NET 10 builds from the
exact pushed commit. Download `VersionCheck-win-x64.zip` or
`VersionCheck-linux-x64.tar.gz` and check its hash against `SHA256SUMS.txt`.
The archives include the executable discovery pilot under `cli/` and the
remote EXE/MSI version reader under `remote-version/`. A separate .NET
installation is not required on supported hosts. The pilot does not replace
the PowerShell packaging, scanning, or Teams workflow.

From the extracted archive on Windows:
```powershell
.\cli\VersionCheck.Cli.exe discover --app 'C:\path\to\AppInfo.xml'
```
On Linux use `./cli/VersionCheck.Cli discover --app ./AppInfo.xml`.

## Optional CVE advisory report (curl pilot)

Enable `"CheckAdvisories": true` in the run settings, or pass
`-CheckAdvisories` with `-ReportPath`. Add one explicit mapping as a direct
child of the relevant `<application>` element:

```xml
<advisory provider="curl" product="curl/curl"/>
```

A read-only example is included at `examples/curl/AppInfo.xml`. Run:

```powershell
./versionscript.ps1 -Path examples/curl/AppInfo.xml -CheckAdvisories -ReportPath ./curl-report.json
```

Use the mapping only for upstream curl executables and their
libcurl, or use `product="curl/libcurl"` for standalone upstream libcurl.
Do not map a similarly named product or downstream build with backported
patches. The vendor feed at <https://curl.se/docs/vuln.json> is fetched at most
once per run, with bounded time and response size. No versions, files, or
credentials are submitted to the feed.

The JSON report adds `Applications[].Advisories` only when enabled. It
compares the packaged and candidate versions independently, with CVE IDs,
links, vendor ranges, fix boundaries, match confidence, and when the feed was
fetched and each advisory modified. `FixedAccordingToSource` applies only to
an individual CVE whose explicit fixed version the candidate reaches, and
only if the candidate is outside all of that CVE's affected intervals.
`NoMatchingAdvisory` is not a safety verdict. Unsupported versions (suffixes
included), missing or ambiguous mappings, and provider problems stay unknown.
This check never blocks packaging, replaces antivirus, or triggers deployment.

Pilot verification: the [curl vendor advisory](https://curl.se/docs/CVE-2023-38545.html)
marks upstream 8.3.0 as affected and 8.4.0 as the first fixed release for this CVE.
That does not say 8.4.0 is free of other advisories.

## WinGet manifest inputs

VersionCheck owns the application definitions. The definitions used for normal
packaging live in `Applications/`. A reviewed WinGet mapping may sit beside an
existing `AppInfo.xml`; WinGet-only definitions live under `WinGet/` and are
not picked up by the normal packaging run. See [WinGet coverage](WinGet/README.md)
for enabled apps and the migration inventory. The catalog workflow checks out the same commit
as its compiled VersionCheck release and reads those inputs in place. Only
validated manifest YAML is proposed to the separate catalog, never the input
files or installer binaries.

## Discover a catalog with the .NET CLI

Run the compiled `VersionCheck.Cli` executable (with `.exe` on Windows), for example:

    VersionCheck.Cli discover --apps Applications
    VersionCheck.Cli discover --apps Applications --format jsonl

The CLI scans for `AppInfo.xml` recursively and writes one result per definition.
The default text format shows the relative path, version (if found), status,
and each attempted source with its diagnostic. JSON Lines includes the full
versioned discovery report and the relative definition path. A failed
definition does not stop the rest of the catalog; exit codes are 0 when all
results are found or ignored, 1 for other lookup failures, 2 for invalid
configuration or an empty catalog, and 130 for cancellation. The existing
`discover --app <AppInfo.xml>` JSON output is unchanged.

This is the primary version-check path; it does not replace legacy Windows packaging.
The current .NET sources are GitHub Releases and web regex. Sources that are
not registered are reported as unsupported, not treated as successful checks.
Before retiring PowerShell, compare all active discovery source types and
verify the complete download, verification, scanning and packaging flows in
.NET. The offline release test currently compares the AutoHotkey fixture
against PowerShell for version and installer metadata, including in batch mode.
