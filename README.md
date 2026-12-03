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
