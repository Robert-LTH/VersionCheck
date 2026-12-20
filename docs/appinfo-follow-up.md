# Remaining AppInfo version discovery

This follows PR #36. It concerns latest-version lookups, not download or packaging behavior.

| Definition | Disposition |
| --- | --- |
| Android Studio | Use Google's stable update feed and retain the patch number. Verified 2026.2.3.1 in both engines. |
| Zoom Plugin for Microsoft Outlook | Use Zoom's dedicated Windows plugin release notes, not the Workplace client. Verified 7.1.0.1261 in both engines. |
| ABB Robotstudio | ABB publishes release notes, but the live product/download pages returned 503. Confirm a stable vendor feed and its installer version semantics. |
| Atmel Studio 7 | Confirm whether this profile should target the old product or its successor, Microchip Studio, before changing it. |
| Citrix Receiver | The legacy page is inconsistent between the published index and a live request. Do not silently substitute Citrix Workspace. |
| Filezilla FTP Client | The vendor page requires JavaScript and the candidate SourceForge feed returned no file entries. Find authoritative stable Windows x64 metadata. |
| ImageJ | The vendor uses lettered versions such as 1.54p. The numeric comparer cannot preserve their ordering by dropping the letter. |
| LibreOffice 6 | The historical x64 installer still exists. Confirm whether this profile is pinned to 6.x before changing discovery; do not silently select the current major. |
| MODDE | The configured source named MODDE Go. The current download portal did not confirm an equivalent Go x64 version. |
| StavaRex | The trial URL did not provide verifiable version data. Confirm the Windows Swedish product and supported channel. |
| Steps | The old download link redirects to a general solutions page. A current official installer source was not verified. |
| TightVNC Viewer | The canonical page returned 403 from the test runner. The vendor publishes two supported major branches; do not silently switch to 4.x. |
| VNC Viewer | The vendor's legacy download page returned 403. Confirm a current metadata source for the standalone Windows viewer. |
| Zoom Client for Meetings | The general release notes include platform-specific and upcoming releases. Confirm the currently downloadable Windows build from vendor metadata before changing this profile. |

No installer was downloaded or executed while checking these definitions.
