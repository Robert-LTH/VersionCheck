# .NET migration verification

The migration includes all 76 tracked AppInfo.xml definitions: 74 packaging
definitions, the WinGet PowerToys profile, and the curl example. The last two
are part of discovery coverage, not both part of legacy Windows packaging.

## 2026-12-13 live inventory

The first .NET trial returned 31 versions, 23 temporary failures, 16 no-version
results and six unsupported recipes. The legacy comparison used the real
PowerShell version lookup without invoking downloads or packaging. After
bounded redirects, legacy formatting, source URL corrections and targeted
retests, the combined comparison was:

- 34 matching comparable versions.
- 5 versions found by .NET only in this trial.
- 37 with no version to compare, including timeouts and one inaccessible
  configured mirror. These are not passes.

This is a live snapshot plus targeted reruns, not a hermetic test or a claim
of catalog-wide correctness. A match between engines does not substitute for
checking the vendor. In particular, YAT's broad old pattern accepted an older
x64 ZIP intended for macOS on SourceForge. The new Windows MSI pattern returns
2.8.3 in both engines. Both also returned Npcap 1.90 and TeXnicCenter 2.02
(comparable 2.2) from the explicit vendor URLs. Installer download rules are unchanged.

## Before retiring PowerShell

- For each definition, verify the expected version and exact artifact from
  its authoritative source. Keep no-result, runtime/network restrictions,
  unsupported formats and discontinued products separate from a pass.
- Replace or explicitly account for the three Adobe FTP recipes, and audit
  downstream download sources and the optional Windows-only discovery modes.
- Verify representative Windows packaging end to end on the same fixtures:
  version comparison, asset selection, integrity check, Defender outcome,
  staging and safe reruns, PSADT output and pipeline reporting. Validate
  WinGet manifest output separately. Do not equate release builds or a
  discovery-only test with package parity.
