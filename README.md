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
