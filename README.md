# VersionCheck
A simple version crawler

Script that reads a xml-file and fetches information from the web about the latest available version for that application.

  - Download to a folder of your choice
  - Edit Set-ScriptSettings.ps1
  - Run Set-ScriptSettings.ps1
  - Run versionscript.ps1

Parameters
  - -SendToTeams - Creates a list with applications that has UnknownVersion > KnownVersion and sends it to a Teams WebHook
  - -Debug - Saves a transcript to $PSScriptRoot\Logs\transcript.log
  - -DoDownload -  Creates ApplicationShare\AppName\NewVersion and copies a PSADT to the folder, the setup-file is saved to the Files folder of PSADT.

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
