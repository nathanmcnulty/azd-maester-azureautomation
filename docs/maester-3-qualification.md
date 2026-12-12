# Maester 3.0.0 candidate qualification for Azure Automation

This candidate promotes Azure Automation from Maester **2.2.0** + Pester **6.2.0** to native Maester **3.0.0** on PowerShell 7.6 / .NET 10, while preserving existing rerun/upgrade contracts and paired rollback to effective 2.2.0. See the [runtime package lock](runtime-package-pins.md) and the [disposable `sub-patriot-lab` acceptance plan](maester-3-lab-acceptance.md).

## Exact package and host contract

- **Maester 3.0.0** Gallery `.nupkg` SHA-256: `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10` ([PowerShell Gallery](https://www.powershellgallery.com/packages/Maester/3.0.0), [upstream release](https://github.com/maester365/maester/releases/tag/3.0.0)).
- **Pester removed**: `infra/main.bicep` and `scripts/Invoke-MaesterAutomationRunbook.ps1` remove `Pester` from the 7.6 runtime environment and package lock (8 locked packages total: 6 core + 2 optional Exchange/Teams).
- **7.6 / .NET 10 host gate**: The runbook enforces PowerShell Core `7.6+` stable on `.NET 10+`, or the exact observed Azure Automation preview host `7.6.0-preview.5` on `.NET 10`, failing closed with observed host versions on any other runtime.

## Changed behavior vs. 2.2.0

1. **Native discovery and invocation**: Maester 3.0.0 discovers its embedded built-in tests directly. The runbook no longer searches for `*.Tests.ps1`, passes a module `tests` path, or constructs `[PesterConfiguration]`. An Entra-only run without explicit selectors uses 12 reviewed authorization-policy and Conditional Access checks supported by the Minimal Graph application roles on the pinned catalog. Maester records other checks as outside the selection. Selected checks can report a policy finding or an explained skip, but execution errors, unassessed selected checks, unexpected completed checks, and zero completed Entra checks still fail before publication. `-AssessmentSelection Full` requests the broader built-in selection. Explicit `-TestId` and `-Tag` and the default path for deployments with Exchange, Teams, or Azure enabled retain native selection. Preview, long-running, and optional packs (such as `ZTA`) stay outside implicit discovery.
2. **Typed evidence and strict failure gates before publication**:
   - The runbook captures `Invoke-Maester` output with `-ErrorAction Continue 2>&1` and rejects any emitted `ErrorRecord` on the error stream.
   - `Assert-MaesterNativeAssessmentResult` requires a single `CatalogVersion = '3.0.0'`, `SchemaVersion = '2.1'` result, fresh nonempty HTML/JSON/JUnit artifacts at exact paths, exact count and row-by-row (`Id|Result`) agreement between typed output and JSON, zero `PesterNotAvailable` rows, zero `ErrorCount` (catching native exceptions even though JUnit marks them `skipped`), nonempty completed assessments (`PassedCount + FailedCount + InvestigateCount > 0`), and `Pester` not loaded.
   - Genuine policy findings (`FailedCount > 0` with `ErrorCount == 0`) remain valid reportable outcomes and publish normally.
3. **Exact report publication and private diagnostics**:
   - Publication consumes the exact validated HTML path (`maester-report.html`) rather than scanning `$tempRoot` with a wildcard.
   - Every Blob REST upload includes the required `x-ms-date` header.
   - Archive upload (`archive/maester-report-<timestamp>.html.gz`) warns on failure; `latest/latest.html` and configured Web App `index.html` Kudu publication fail the job on error. JSON and JUnit stay private in temporary storage and are removed on exit.
   - Emits a single-line job-bound `MAESTER_ASSESSMENT_RECEIPT_V1:` receipt (schema version 3) with a `Selection` verified by `scripts/Maester.AutomationEvidence.psm1` and `scripts/Invoke-RunbookValidation.ps1` after pre-job published-source SHA-256 verification.
4. **Invocation-time mail disabled**: `MailRecipient` is no longer forwarded to `Invoke-Maester` because invocation-time mail can send before caller-side result validation. The runbook warns when `MailRecipient` is configured and records `Publication.Mail = 'Disabled'`. Post-gate mail delivery requires a separately qualified action.
5. **Reviewed least-privilege Graph consent**:
   - `scripts/Maester-GraphConsent.psm1` keeps `Minimal` (8 read-only Graph application roles) and `Extended` (19 read-only Graph application roles) strictly read-only.
   - `Mail.Send` is no longer inferred from `MAIL_RECIPIENT`; it requires explicit `-IncludeMailSend` or `INCLUDE_MAIL_SEND=true`.
   - `Setup-PostDeploy.ps1` supports `-PlanOnly` (stops before any Azure or Graph write) and `-ApprovedGraphPlanHash` / `MAESTER_APPROVED_GRAPH_PLAN_HASH` deterministic SHA-256 approval with `removalPolicy = 'PreserveExistingGrants'`.
   - The nine Maester 3.0.0 default delegated scope names absent from `Extended` (`AccessReview.Read.All`, `AuditLog.Read.All`, `DeviceManagementApps.Read.All`, `EntitlementManagement.Read.All`, `NetworkAccess.Read.All`, `OnPremDirectorySynchronization.Read.All`, `OrgSettings-AppsAndServices.Read.All`, `OrgSettings-Forms.Read.All`, `RoleManagementAlert.Read.Directory`), preview roles, and `ReportSettings.ReadWrite.All` are not auto-granted.
6. **Retained runtime target and paired rollback**:
   - `AUTOMATION_RUNTIME_ENVIRONMENT_NAME` (Bicep parameter `automationRuntimeEnvironmentName`, default `PowerShell-76-Maester-300`) deploys a distinct Maester 3.0.0 runtime while retaining any existing `PowerShell-76-Maester` 2.2.0 runtime intact for paired rollback (`Maester 2.2.0` SHA-256 `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c` + `Pester 6.2.0` + actual 2.2.0 runbook).

## Minimal Entra assessment contract

The Entra-only default checks the active Graph session for the eight reviewed Minimal application roles before invocation. The prerequisites are `Directory.Read.All`, `DirectoryRecommendations.Read.All`, `IdentityRiskEvent.Read.All`, `Policy.Read.All`, `Policy.Read.ConditionalAccess`, `Reports.Read.All`, `RoleManagement.Read.All`, and `UserAuthenticationMethod.Read.All`. The receipt marks this limited assessment `MinimalEntra`. It reports the reviewed IDs and their skipped subset separately from the completed IDs. The verifier derives the expected selection from the exact runbook source and checks that the completed and skipped sets account for the selection. A successful Minimal receipt establishes coverage of these authorization-policy and Conditional Access checks. Tenant-wide, other-workload, and full built-in coverage require their own qualification.

`-AssessmentSelection Full` opts into broader Maester built-in discovery and produces a `BuiltIn` receipt. An explicit `-TestId` or `-Tag` takes precedence and produces an `ExplicitSelectors` receipt. The receipt binds the invocation selectors, exact requested test IDs must match executed IDs, and the runbook checks tag selectors against Maester's selection metadata. Policy findings can publish. Native errors and incomplete or expanded ID selections fail before publication.

The prior exact candidate `26658899a1203102595bdd8530e95d78ee277a4b` returned 75 execution errors with the Minimal permissions. An unscheduled diagnostic with normalized source SHA-256 `8f8917e89656460ba19e49344b78ddbcc1dd45e50b0ea3ed34ad6d5236bea640` reproduced all 75 and classified 74 as authorization denials. A separate diagnostic with source SHA-256 `19a5e32433fbbaa1e92168d498db50d422c9b7bffb8d4fc48dd116979b2d9b6b` completed the exact reviewed 12 IDs with 10 passes, two policy findings, and zero execution errors, using the same eight roles. These nonpublishing jobs qualify the selection for that lab identity only. Report publication on the reviewed source and association preservation have separate live gates.

## Recovering an interrupted Graph grant

Setup saves the tenant, principal, Graph resource, and role in `GRAPH_PENDING_APPROLE_INTENT` before each POST. When Graph returns an assignment ID, setup saves that ID in the pending record before updating `GRAPH_CREATED_APPROLE_ASSIGNMENT_IDS`. A rerun can finish recording ownership when the exact response ID and role are visible for the recorded principal and resource. A temporarily missing receipt-backed assignment leaves the pending record in place.

A POST error, an omitted response ID, or a failed response receipt write can leave an intent without a durable ID. Apply stops at that attempt and later applies stay blocked, even if inventory shows zero or one assignment for the tuple. `-PlanOnly` can still inspect the current inventory. Preserve the pending record and investigate the original request and any concurrent changes before clearing it in the selected azd environment. Leave unproven assignments out of the created IDs. After resolving the outcome and clearing the intent, generate and approve a fresh plan before applying.

## Offline real-package qualification harness

Run from an isolated local PowerShell 7.6 / .NET 10 process using a directory containing `Maester.3.0.0.nupkg`, `Az.Accounts.5.5.3.nupkg`, and `Microsoft.Graph.Authentication.2.41.0.nupkg`:

```powershell
pwsh -NoProfile -File ./tests/fixtures/Invoke-Maester3Qualification.ps1 -PackageDirectory /path/to/packages
```

A historical rehearsal of baseline `e30c9f362be94ef90aaf31a152c92310dbad838b`
reported a failure at the assertion that the native exception and unavailable
Pester are distinct errors and the native exception has a skipped JUnit
testcase. That result was reproduced at the time from a fresh
`git archive e30c9f362be94ef90aaf31a152c92310dbad838b scripts tests` with the
pinned package directory. The failure was not reproduced in the retained
current verified-package rehearsals. The #56 promotion harness and the
[separate #55 main-baseline harness](maester-3-main-offline-qualification.md)
both passed with the verified Maester, Az.Accounts, and Graph Authentication
packages in independent offline processes.

Offline tests and the local harness qualify package verification, discovery, native/missing-Pester failure gates, typed receipts, Graph consent planning, and paired rollback mechanics. Live Azure Automation host import, managed-identity Graph execution, Blob/Kudu delivery, and live rollback remain gated on the disposable `sub-patriot-lab` acceptance run.
