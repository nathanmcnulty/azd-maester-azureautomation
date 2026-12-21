# Automation runtime package lock

`infra/main.bicep` imports exact PSGallery package versions into the PowerShell
7.6 Automation runtime. Each `contentLink` records the SHA-256 of the downloaded
`.nupkg`. The lab accepted a deliberately incorrect `contentHash` during an
Automation package import, so that ARM field is **not an enforced integrity
boundary**. The published local runbook independently downloads each exact
package version, checks its bytes against the reviewed SHA-256, and imports it
from an isolated path. A missing or changed core package fails before the
managed identity connects to Graph; an enabled optional package is verified
before its service connection and before Maester runs. These hashes establish
byte integrity, not publisher authentication.

The 2026-10-03 package observations and PowerShell Gallery SHA-256 collection
documented the historical Maester 2.2.0 and Pester 6.2.0 lock.
Versions were observed in the succeeded `PowerShell-74-Maester` package resources.
The observations covered package import only.[^october-lock] The [pre-promotion main lock][main-lock] retained
those pins for `PowerShell-76-Maester`.

The Maester 3.0.0 pin below comes from the 2026-12-02 characterization of the
exact PowerShell Gallery package in the
[main offline qualification](maester-3-main-offline-qualification.md).
The [#56 promotion qualification](maester-3-qualification.md) records the local
rehearsal with verified package bytes. Live native acceptance remains open
under the [lab acceptance plan](maester-3-lab-acceptance.md).

| Package | Exact version | SHA-256 of `.nupkg` |
| --- | --- | --- |
| Az.Accounts | 5.5.3 | `5A8BE006E80A7CA66134DF1F28E0EAD93EF4BC437685B647B6720583CB58E615` |
| Pester | 6.2.0 | `E6AC7418D4F12500269AACA58AE56CF1CAAFBBF1AFA2CEC334E289D1CF50A239` |
| Maester | 3.0.0 | `56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10` |
| NuGet | 1.3.3 | `FCF1A37925C235159AB1C23249F016E65456EA3A36D0EA42DB85F4F15BF7C033` |
| PackageManagement | 1.4.8.1 | `7E1F8A75B6BC8A83D8ABFF79F6690FC1DFBD534FD3E5733D97E19BCB5954C13E` |
| PowerShellGet | 2.2.5 | `6B8CEBF2A464EAEB31B0A6D627355C30D9D1899DBA0CE3BDD0D4E7AFCA148673` |
| Microsoft.Graph.Authentication | 2.41.0 | `42E8B7A8BBA6AFD1910510D8108C1871EE5D12C5A4818CC4C36CA406369A7AFD` |
| ExchangeOnlineManagement | 3.10.1 | `545FB0FDF65B96ABED37F4F5B5D7DB661276DDC7DE48A742BB6E7199AB9414A3` |
| MicrosoftTeams | 8.0.0 | `6AA426D37913DEE78628AD36DFC26E40161702018479F110F396712E896F2882` |

The Maester 3.0.0 candidate pins Pester to supply the original NUnit3 assessment evidence. For paired rollback to effective Maester 2.2.0, retain `PowerShell-76-Maester` with `Maester 2.2.0` (`8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C`) and `Pester 6.2.0` (`E6AC7418D4F12500269AACA58AE56CF1CAAFBBF1AFA2CEC334E289D1CF50A239`).

The Exchange and Teams package resources are conditional on their respective
feature flags. A future update requires confirming compatibility, downloading
the new exact package bytes, updating the URI and hash together, and validating
the resulting runtime before promotion.

Infrastructure seeds the Automation runbook from Maester commit
`c657a4b8a24267ccd795edb0c7db402e0d440e3b` with SHA-256
`FF70CB4AB2F32ADA6C5FF5121931D3C8BE45BDBCDB746970C26FB275FFAD312F`.
This seed is not attached to the weekly schedule. Postprovision publishes the
local runbook, confirms its published content, and only then creates the weekly
job-schedule association. If setup or publication fails, no recurring run is
attached.

## Hosted runtime baseline

The template defaults to `PowerShell-76-Maester-300` (configurable via `AUTOMATION_RUNTIME_ENVIRONMENT_NAME`, keeping any existing `PowerShell-76-Maester` 2.2.0 runtime intact for rollback) with PowerShell 7.6 on .NET 10 LTS
and the eight exact package versions and hashes above. The earlier Azure
Automation stack reported PowerShell `7.6.0-preview.5` on .NET 10.0.9, as
recorded in the [main offline qualification](maester-3-main-offline-qualification.md#exact-package-and-host).
Live runbook execution on the candidate runtime is part of the acceptance plan.
Microsoft documents
[PowerShell 7.6 Automation support](https://learn.microsoft.com/en-us/azure/automation/automation-runbook-types#powershell-runbooks);
[PowerShell 7.6 uses .NET 10 LTS](https://learn.microsoft.com/en-us/powershell/scripting/install/powershell-support-lifecycle).

The pre-promotion main template used `PowerShell-76-Maester` with the seven
shared package pins in the table and the Maester 2.2.0 and Pester 6.2.0 pins
listed for paired rollback. This was a nine-package lock. The
[main offline characterization](maester-3-main-offline-qualification.md)
uses that baseline's importer and substitutes Maester 3.0.0 locally.

See [Maester 3.0.0 qualification](maester-3-qualification.md) and the [disposable `sub-patriot-lab` acceptance plan](maester-3-lab-acceptance.md).

[^october-lock]: [October 3 package-lock record](https://github.com/nathanmcnulty/azd-maester-azureautomation/blob/c50ed1f9f5ce34d2567b2708e86fd54998328661/docs/runtime-package-pins.md#L14-L17).

[main-lock]: https://github.com/nathanmcnulty/azd-maester-azureautomation/blob/fa3b09d41e6f58e4d0ef66c3970200b9161cd162/docs/runtime-package-pins.md
