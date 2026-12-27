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

The table records the current package pins and their verified PowerShell Gallery
archive hashes.

| Package | Exact version | SHA-256 of `.nupkg` |
| --- | --- | --- |
| Az.Accounts | 5.5.5 | `53A3BEF479550D3557C324F4CDE9726724A56ED7A367A24ED2CA6630C3A0498F` |
| Maester | 3.0.0 | `56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10` |
| Pester | 6.3.0 | `CB60972ACE947C6F4CA37B4D32FEF91B49BFC317BC3A66FDDF74D4193FC2A3A2` |
| PackageManagement | 1.4.8.1 | `7E1F8A75B6BC8A83D8ABFF79F6690FC1DFBD534FD3E5733D97E19BCB5954C13E` |
| PowerShellGet | 2.2.6 | `B990E99A41892C9FB3F3B2BF7DEF0CA73324046DC898D9F3D4BDB432C44BD4FD` |
| Microsoft.Graph.Authentication | 2.42.0 | `25B730D422C9FD41E10543ED524794A16A501AD47D300DFBB8EA861C30F3B802` |
| ExchangeOnlineManagement | 3.11.1 | `0B412656B758D8EA57978AF3EA6CD28DB8443318C86CF52375545D4341E97591` |
| MicrosoftTeams | 8.1.0 | `78C5F73347A97B2E4810222E702F79B0FE6D5C8EC4F3B52B4B2891C70B445AB7` |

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

Versions were observed in the succeeded `PowerShell-74-Maester` runtime
package resources in the lab on 2026-10-03. Those observations predate the
current package pins.

The template selects `PowerShell-76-Maester` with PowerShell 7.6 on .NET 10 LTS
and the eight exact package versions and hashes above. Package-import
observations do not establish runbook execution on this runtime. Microsoft documents
[PowerShell 7.6 Automation support](https://learn.microsoft.com/en-us/azure/automation/automation-runbook-types#powershell-runbooks);
[PowerShell 7.6 uses .NET 10 LTS](https://learn.microsoft.com/en-us/powershell/scripting/install/powershell-support-lifecycle).

The [Maester 3.0 qualification](maester-3-qualification.md) records the supported checks and the offline qualification.
