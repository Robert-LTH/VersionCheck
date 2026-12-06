# WinGet coverage

`coverage.json` inventories every checked-in AppInfo.xml. The package workflow
only consumes explicit `winget.json` mappings; it does not treat an unreviewed
installer or a version-only result as a publishable package.

- `mapped`: stable source, exact installer variant, and digest verified against
  the vendor's GitHub Release and the corresponding public WinGet manifest.
  The newly mapped definitions export x64 installers only.
- `unverified-installer-digest`: the legacy version rule does not provide both
  a reviewed install URL and a verified SHA-256 to the compiled discovery CLI.
- `legacy-ftp`: the older FTP version source is not supported by the compiled
  WinGet discovery path.
- `review-github-installer`: a GitHub integration exists, but an exact asset,
  package mapping, and current upstream digest have not all been reviewed.
- `shared-package-needs-multiple-installers`: another profile already maps the
  same WinGet package ID; this architecture needs multi-installer manifests.
- `tag-and-package-revision-differ`: the GitHub tag and Windows package version
  require a dedicated normalization rule.
- `retired-upstream` and `legacy-version-track`: do not automatically migrate
  to a newer or different product line.
- `example-only`: not a production app.

Existing PowerShell packaging continues to use each app's `<unknown>` rule
and download settings. The compiled discovery CLI reads the added
`<Sources>` first. Inputs stay in VersionCheck; only validated manifest
YAML is proposed to the separate catalog.

Update `coverage.json` when adding, deleting, or enabling an app definition.
