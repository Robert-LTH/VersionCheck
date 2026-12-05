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
