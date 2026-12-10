# Maester 3.0.0 candidate qualification for Azure Automation

This candidate promotes Azure Automation from Maester **2.2.0** + Pester **6.2.0** to native Maester **3.0.0** on PowerShell 7.6 / .NET 10, while preserving existing rerun/upgrade contracts and paired rollback to effective 2.2.0. See the [runtime package lock](runtime-package-pins.md) and the [disposable `sub-patriot-lab` acceptance plan](maester-3-lab-acceptance.md).

## Exact package and host contract

- **Maester 3.0.0** Gallery `.nupkg` SHA-256: `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10` ([PowerShell Gallery](https://www.powershellgallery.com/packages/Maester/3.0.0), [upstream release](https://github.com/maester365/maester/releases/tag/3.0.0)).
- **Pester removed**: `infra/main.bicep` and `scripts/Invoke-MaesterAutomationRunbook.ps1` remove `Pester` from the 7.6 runtime environment and package lock (8 locked packages total: 6 core + 2 optional Exchange/Teams).
- **7.6 / .NET 10 host gate**: The runbook enforces PowerShell Core `7.6+` stable on `.NET 10+`, or the exact observed Azure Automation preview host `7.6.0-preview.5` on `.NET 10`, failing closed with observed host versions on any other runtime.

## Changed behavior vs. 2.2.0

1. **Native discovery and invocation**: Maester 3.0.0 discovers its embedded built-in tests directly. The runbook no longer searches for `*.Tests.ps1`, passes a module `tests` path, or constructs `[PesterConfiguration]`. Preview, long-running, and optional packs (such as `ZTA`) remain outside the default run. Optional `-TestId` and `-Tag` parameters support explicit native test selection.
2. **Typed evidence and strict failure gates before publication**:
   - The runbook captures `Invoke-Maester` output with `-ErrorAction Continue 2>&1` and rejects any emitted `ErrorRecord` on the error stream.
   - `Assert-MaesterNativeAssessmentResult` requires a single `CatalogVersion = '3.0.0'`, `SchemaVersion = '2.1'` result, fresh nonempty HTML/JSON/JUnit artifacts at exact paths, exact count and row-by-row (`Id|Result`) agreement between typed output and JSON, zero `PesterNotAvailable` rows, zero `ErrorCount` (catching native exceptions even though JUnit marks them `skipped`), nonempty completed assessments (`PassedCount + FailedCount + InvestigateCount > 0`), and `Pester` not loaded.
   - Genuine policy findings (`FailedCount > 0` with `ErrorCount == 0`) remain valid reportable outcomes and publish normally.
3. **Exact report publication and private diagnostics**:
   - Publication consumes the exact validated HTML path (`maester-report.html`) rather than scanning `$tempRoot` with a wildcard.
   - Every Blob REST upload includes the required `x-ms-date` header.
   - Archive upload (`archive/maester-report-<timestamp>.html.gz`) warns on failure; `latest/latest.html` and configured Web App `index.html` Kudu publication fail the job on error. JSON and JUnit stay private in temporary storage and are removed on exit.
   - Emits a single-line job-bound `MAESTER_ASSESSMENT_RECEIPT_V1:` receipt (schema version 2) verified by `scripts/Maester.AutomationEvidence.psm1` and `scripts/Invoke-RunbookValidation.ps1` after pre-job published-source SHA-256 verification.
4. **Invocation-time mail disabled**: `MailRecipient` is no longer forwarded to `Invoke-Maester` because invocation-time mail can send before caller-side result validation. The runbook warns when `MailRecipient` is configured and records `Publication.Mail = 'Disabled'`. Post-gate mail delivery requires a separately qualified action.
5. **Reviewed least-privilege Graph consent**:
   - `scripts/Maester-GraphConsent.psm1` keeps `Minimal` (8 read-only Graph application roles) and `Extended` (19 read-only Graph application roles) strictly read-only.
   - `Mail.Send` is no longer inferred from `MAIL_RECIPIENT`; it requires explicit `-IncludeMailSend` or `INCLUDE_MAIL_SEND=true`.
   - `Setup-PostDeploy.ps1` supports `-PlanOnly` (stops before any Azure or Graph write) and `-ApprovedGraphPlanHash` / `MAESTER_APPROVED_GRAPH_PLAN_HASH` deterministic SHA-256 approval with `removalPolicy = 'PreserveExistingGrants'`.
   - The nine Maester 3.0.0 default delegated scope names absent from `Extended` (`AccessReview.Read.All`, `AuditLog.Read.All`, `DeviceManagementApps.Read.All`, `EntitlementManagement.Read.All`, `NetworkAccess.Read.All`, `OnPremDirectorySynchronization.Read.All`, `OrgSettings-AppsAndServices.Read.All`, `OrgSettings-Forms.Read.All`, `RoleManagementAlert.Read.Directory`), preview roles, and `ReportSettings.ReadWrite.All` are not auto-granted.
6. **Retained runtime target and paired rollback**:
   - `AUTOMATION_RUNTIME_ENVIRONMENT_NAME` (Bicep parameter `automationRuntimeEnvironmentName`, default `PowerShell-76-Maester-300`) deploys a distinct Maester 3.0.0 runtime while retaining any existing `PowerShell-76-Maester` 2.2.0 runtime intact for paired rollback (`Maester 2.2.0` SHA-256 `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c` + `Pester 6.2.0` + actual 2.2.0 runbook).

## Recovering an interrupted Graph grant

Setup saves the tenant, principal, Graph resource, and role in `GRAPH_PENDING_APPROLE_INTENT` before each POST. When Graph returns an assignment ID, setup saves that ID in the pending record before updating `GRAPH_CREATED_APPROLE_ASSIGNMENT_IDS`. A rerun can finish recording ownership when the exact response ID and role are visible for the recorded principal and resource. A temporarily missing receipt-backed assignment leaves the pending record in place.

A POST error, an omitted response ID, or a failed response receipt write can leave an intent without a durable ID. Apply stops at that attempt and later applies stay blocked, even if inventory shows zero or one assignment for the tuple. `-PlanOnly` can still inspect the current inventory. Preserve the pending record and investigate the original request and any concurrent changes before clearing it in the selected azd environment. Leave unproven assignments out of the created IDs. After resolving the outcome and clearing the intent, generate and approve a fresh plan before applying.

## Offline real-package qualification harness

Run from an isolated local PowerShell 7.6 / .NET 10 process using a directory containing `Maester.3.0.0.nupkg`, `Az.Accounts.5.5.3.nupkg`, and `Microsoft.Graph.Authentication.2.41.0.nupkg`:

```powershell
pwsh -NoProfile -File ./tests/fixtures/Invoke-Maester3Qualification.ps1 -PackageDirectory /path/to/packages
```

Offline tests and the local harness qualify package verification, discovery, native/missing-Pester failure gates, typed receipts, Graph consent planning, and paired rollback mechanics. Live Azure Automation host import, managed-identity Graph execution, Blob/Kudu delivery, and live rollback remain gated on the disposable `sub-patriot-lab` acceptance run.
