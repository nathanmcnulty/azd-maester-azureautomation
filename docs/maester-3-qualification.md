# Maester 3.0.0 qualification for Azure Automation

## Breaking change for administrators

The deployable default uses Maester **3.0.0** with its broad built-in
selection. Azure, Exchange Online, Security & Compliance, and Teams
coverage follows the existing connector choices. Disabled connectors are
excluded using the exact test IDs in the shipped catalog. Other disconnected
services, licensing, preview and long-running controls follow Maester's
default selection rules. Optional packs are disabled.

The report verifies MT.1068 and MT.1069 as authorization-policy sentinels and
requires other controls to execute before publication. MT.1060 stays outside
the scheduled assessment because drift requires approved baseline inputs.
The approved custom-package and drift runbooks retain Maester 2.2.0.

The retained custom-package approvals bind Maester 2.x and a copied Pester
suite. Approved drift also pins the exact 2.x Pester file and its result
format. Maester 3.0 discovers native built-ins from its catalog and has
different report contracts. The 3.0 cutover leaves those approved paths
on the engine covered by their manifests.

Set the Automation variable `MaesterEnableAdditionalGraphChecks` to `true`. This adds only
the licensed checks below. Review and consent to their application roles
through your existing administrator workflow before enabling them.

| Checks when selected and licensed | Graph application permission |
| --- | --- |
| Guest and privileged-role access reviews (CIS.M365.5.3.2–5.3.3) | [AccessReview.Read.All](https://learn.microsoft.com/graph/api/resources/accessreviewsv2-overview?view=graph-rest-1.0) |
| iOS and Android app protection (MT.1238–MT.1251) | [DeviceManagementApps.Read.All](https://learn.microsoft.com/en-us/graph/api/intune-shared-iosmanagedappprotection-list?view=graph-rest-beta) |

These built-in checks can run with the applicable Graph connection and
license. The pilot did not execute their real Graph requests. The top-level
catalog scope list also covers checks outside the selected run, including
license-dependent checks and optional packs such as ZTA. Evaluate grants
against the endpoints used by the tests you enable. Additional grants are
opt-in through an administrator's existing consent process. The template
does not add them automatically.

The deployment uses PowerShell runtime environment
`PowerShell-76-Maester` with Maester **3.0.0** and Pester **6.3.0**. The
offline harness changes the Maester lock inside a local PowerShell process
only. The pilot leaves the schedule and setup grants alone. See the [production package locks](runtime-package-pins.md).

## Exact package and host

On 2026-12-02 the PowerShell Gallery latest stable feed and the upstream
latest non-prerelease release both identified **3.0.0**. The SHA-256 computed
from the exact Gallery API payload matches the independent Container Apps Job
qualification.

- Package SHA-256 `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`.
  [PowerShell Gallery](https://www.powershellgallery.com/packages/Maester/3.0.0),
  [upstream release](https://github.com/maester365/maester/releases/tag/3.0.0),
  [Container Apps Job #68](https://github.com/nathanmcnulty/azd-maester-containerappjob/pull/68)
- The package manifest requires PowerShell Core 7.4+ and Graph Authentication
  2.27.0 or newer. The local harness uses stable PowerShell 7.6 and .NET 10
  with the Automation locks for Az.Accounts 5.5.5 and Graph Authentication
  2.42.0. The existing Azure runtime designation is 7.6. The separate
  Automation evidence stack recorded the service actually reporting
  `7.6.0-preview.5` on .NET 10.0.9. That observation was for the earlier
  Automation stack. [Observed-host draft #47](https://github.com/nathanmcnulty/azd-maester-azureautomation/pull/47)

Run from an isolated local PowerShell process with network access disabled,
using a directory containing the exact Gallery files
`Maester.3.0.0.nupkg`, `Az.Accounts.5.5.5.nupkg`, and
`Microsoft.Graph.Authentication.2.42.0.nupkg`. The harness uses the
maintained runbook's SHA verifier, extraction and exact-path importer. It loads
no Pester package, connects to no service, disables Maester telemetry and version
checks, and removes its temporary modules and artifacts on exit.

```powershell
pwsh -NoProfile -File ./tests/fixtures/Invoke-Maester3Qualification.ps1 -PackageDirectory /path/to/packages
```

## Execution and report contract

Maester 3 discovers its embedded built-ins itself. The package carries the
catalog, suite metadata and optional packs. The legacy search for
`*.Tests.ps1`, the 2.x test directory argument and the typed
`PesterConfiguration` would impose the wrong contract on a native run.
The harness dry-runs default discovery from an empty local directory, where
915 rows were returned, including four eligible for dry run without service
connections. Default selection marks ZTA long-running. Explicit pack selection
isolates its row, which reports its Graph connection requirement. Preview,
long-running and optional pack execution are outside the candidate default.
`SkipGraphConnect` is used only for disconnected dry runs and synthetic legacy
discovery.

Native pass and policy failure both produce valid reports. A companion native
fixture throws and records `Error` in the returned result and JSON while
JUnit records the same case as skipped. A Pester-format fixture with Pester
absent records a separate `PesterNotAvailable` error while native tests
continue. Production should gate delivery on actual emitted errors, exact
catalog and schema, nonempty completed assessment coverage and typed/JSON row
status. A policy finding remains a reportable outcome. The synthetic gate
checks typed and JSON counts and row agreement, plus fresh nonempty HTML and
JSON and, for execution, JUnit. JUnit serves as supplementary evidence.
Coverage must also be checked per enabled workload on a hosted run.

Production delivery currently archives gzip HTML at
`archive/maester-report-<timestamp>.html.gz`, writes `latest/latest.html`
and optionally publishes Web App `index.html` through Kudu. Archive upload
failure warns. Latest upload and requested Web App publication are required
when configured. A native cutover should consume the exact validated HTML
path, preserve those contracts, validate before publication or notification,
and keep JSON and JUnit private unless a separate retention policy authorizes
storage. Mail needs an authorized sender and Graph application Mail.Send.
Invocation-time MailRecipient could send before the caller validates the
return, so qualify a separate, post-gate mail action before enabling it.

## Setup and promotion gates

The setup operator uses delegated tenant-bound authority to inspect and grant
permissions. Scheduled assessments use the Automation account managed
identity for Graph and Azure, with separate optional Exchange app-only access
(`Exchange.ManageAsApp` plus Exchange `View-Only Configuration`), Teams Reader
directory membership, and Azure Reader scopes. Storage Blob Data Contributor,
optional Kudu publishing rights, and viewer Easy Auth are separate from Graph
assessment permissions.

The exact package's default **delegated scope names** absent from main's
Extended app-role list are AccessReview.Read.All, AuditLog.Read.All,
DeviceManagementApps.Read.All, EntitlementManagement.Read.All,
NetworkAccess.Read.All, OnPremDirectorySynchronization.Read.All,
OrgSettings-AppsAndServices.Read.All, OrgSettings-Forms.Read.All and
RoleManagementAlert.Read.Directory. This is a name comparison. An app-only
grant plan needs current endpoint and role support, workload selection, and
separate review of privileged, preview, mail and report-setting write access.
Preserve existing grants pending an approved plan. Automation
[#49](https://github.com/nathanmcnulty/azd-maester-azureautomation/pull/49)
already proposes reviewed consent and a plan/apply boundary for 2.3.0 on top
of [#48](https://github.com/nathanmcnulty/azd-maester-azureautomation/pull/48)'s
assessment receipts. Reconcile those drafts, the hosted runtime stack
[#29](https://github.com/nathanmcnulty/azd-maester-azureautomation/pull/29)
through #47, and the source-bound validation and rollback work
[#51](https://github.com/nathanmcnulty/azd-maester-azureautomation/pull/51)
before wiring deployment. This qualification starts directly from main
`dacb7dd48f75c570faa1e8d793683f5bd0d6e31e`.

Before changing the default, collect evidence from an explicitly authorized
Automation canary:

1. Read back the actual Core PowerShell and .NET versions, including any
   provider prerelease label. Import the exact verified modules from their
   extracted manifests on that host. Check package collisions and add
   ExchangeOnlineManagement 3.10.1 and MicrosoftTeams 8.0.0 in their real
   enabled configurations. Confirm the native job does not load Pester.
2. Use a separate runtime and a single self-contained candidate runbook.
   Publish and read back its normalized content hash and runtime association
   before on-demand execution. Verify that the validation job used those exact
   bytes and runtime. Keep the existing schedule association until acceptance.
   The existing preserve-access path requires identical published/local source
   and cannot authorize a script replacement.
3. Review the app-only role delta for the selected 3.0 workloads and separately
   authorize setup changes. Prove the intended managed identity and tenant,
   refreshed tokens, default Graph coverage, optional workload coverage when
   enabled and expected explicit skip reasons. Prove that execution errors and
   zero assessed tests fail the job before customer-facing delivery.
4. Verify gzip archive metadata and contents, byte-equivalent latest HTML,
   optional authorized viewer and Kudu publication, and opt-in mail delivery.
   Bind each artifact and report timestamp to the validation job. Verify access
   to reports and failure behavior with a fresh job.
5. Capture the prior runtime, exact Bicep and byte locks, normalized published
   source hash, and owned schedule association and parameters. Rehearse
   restoring the prior runtime and 2.2.0 runbook as a pair and verify the
   restored job and association. Keep the previous runtime available through
   rollout. The 2.2.0 package SHA-256 is
   `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c`.
   Do not use a moving Gallery version or revert tenant grants as a side
   effect of runtime rollback.

The local fixture qualifies package loading, discovery and synthetic result
handling. Hosted import, managed-identity assessment, consent, publication,
delivery and rollback remain open.
