# Disposable `sub-patriot-lab` acceptance plan for Maester 3.0.0

Execute this plan only in an explicitly authorized, disposable environment under subscription **`sub-patriot-lab`**. Do not mutate production environments or existing tenant grants outside the reviewed plan.

## 1. Preflight and isolated environment setup

1. Select subscription `sub-patriot-lab` and verify the exact tenant ID (`AZURE_TENANT_ID`) and disposable environment name (for example `maester300lab`) and resource group (`rg-maester300lab`).
2. Configure safe initial controls before `azd provision`:
   ```powershell
   azd env set AUTOMATION_RUNTIME_ENVIRONMENT_NAME PowerShell-76-Maester-300
   azd env set AUTOMATION_VALIDATE_RUNBOOK_ON_PROVISION false
   azd env set MAESTER_REQUIRE_GRAPH_CONSENT_PLAN true
   azd env set INCLUDE_MAIL_SEND false
   azd env set PERMISSION_PROFILE Minimal
   ```
   For a scheduled 2.2.0 deployment, use the [parallel runbook rollout](upgrade-preservation.md#parallel-runbook-rollout-when-the-original-guid-is-an-external-contract) to qualify changed source. Verify schedule parameters, Automation variables, the original published source, and the retained `PowerShell-76-Maester` runtime before cutover.
3. Run `azd provision --preview` (or compile `infra/main.bicep`) and verify:
   - Runtime environment `PowerShell-76-Maester-300` targets PowerShell `7.6`.
   - Exactly 7 core packages are declared (`Az.Accounts 5.5.3`, `Maester 3.0.0` with SHA-256 `56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10`, `NuGet 1.3.3`, `PackageManagement 1.4.8.1`, `PowerShellGet 2.2.5`, `Microsoft.Graph.Authentication 2.41.0`), plus optional Exchange/Teams only if enabled.
   - **Pester 6.2.0** is declared as a core package for the original NUnit3 assessment evidence.
   - No `jobSchedule` resource is declared in ARM.

## 2. Runbook, package, and identity readback + reviewed Graph consent

1. Provision the disposable lab infrastructure (`azd provision`) with `MAESTER_PLAN_ONLY=true` set in the environment first (the `azure.yaml` postprovision hook passes no `-PlanOnly` CLI argument, so `MAESTER_PLAN_ONLY=true` selects `Run-AzdPostProvision.ps1`'s plan branch; note that ARM provision itself still deploys infrastructure):
   ```powershell
   $env:MAESTER_PLAN_ONLY = 'true'
   azd provision
   ```
   - Confirm the wrapper exits before any postprovision Azure, Graph, Storage RBAC, validation, or summary write (in both fresh and preservation modes).
   - Record the emitted Graph consent plan JSON and `planHash` for the Automation managed identity `principalId` in the selected tenant, including `existing`, `preExistingExtra`, and `missing` deltas computed from the complete paginated Graph inventory.
   - Confirm `desired` contains only the 8 `Minimal` read-only roles (or 19 `Extended` read-only roles if selected), `includeMailSend = false`, and `removalPolicy = 'PreserveExistingGrants'`.
2. Approve the exact plan hash, clear `MAESTER_PLAN_ONLY`, and complete the apply path via `Run-AzdPostProvision.ps1`:
   ```powershell
   azd env set MAESTER_APPROVED_GRAPH_PLAN_HASH <planHash>
   Remove-Item Env:MAESTER_PLAN_ONLY -ErrorAction SilentlyContinue
   ./scripts/Run-AzdPostProvision.ps1
   ```
   Confirm only the approved `missing` delta was posted, live full-inventory drift check passed, and `GRAPH_CREATED_APPROLE_ASSIGNMENT_IDS` was durably recorded on each POST separately from `GRAPH_PREEXISTING_APPROLE_ASSIGNMENT_IDS`.
3. Perform exact ARM and Graph readback:
   - **Packages**: `GET .../runtimeEnvironments/PowerShell-76-Maester-300/packages?api-version=2024-10-23` -> verify `Succeeded` provisioning state and the exact package versions including Pester 6.2.0.
   - **Runbook**: `GET .../runbooks/maester-runbook?api-version=2024-10-23` and `.../content?api-version=2024-10-23` -> verify `state == 'Published'`, `runtimeEnvironment == 'PowerShell-76-Maester-300'`, and BOM/CRLF-normalized SHA-256 matches local `scripts/Invoke-MaesterAutomationRunbook.ps1`.
   - **Identity & Graph grants**: `GET .../automationAccounts/aa-maester300lab?api-version=2023-11-01` -> verify SystemAssigned `principalId`; `GET https://graph.microsoft.com/v1.0/servicePrincipals/<principalId>/appRoleAssignments` -> verify exact approved read-only roles and zero unapproved write/mail roles.
   - **Schedule & association**: Read back `maester-weekly-sunday` and the owned `jobSchedule` GUID; snapshot their full properties before running jobs.

## 3. Native test selection

- **Minimal Entra-only qualification** uses the reviewed default selection with no explicit `-TestId`, `-Tag`, or optional workload. Confirm completed Entra checks, zero execution errors and authenticated report readback. Record this as coverage of the reviewed selection.
- **Broader workload qualification** uses `-AssessmentSelection Full` with no `-TestId` or `-Tag`, on an identity already approved for the selected workloads. Verify coverage of Entra and each enabled integration (`Exchange`, `Teams`, `Azure`). Preview, long-running tests and optional packs remain outside implicit discovery. If a full run fails on insufficient authorization, record the failed broad qualification and retain the existing grants.

## 4. Execute two validation jobs

Replace `<candidate>` in both commands with the distinct runbook name when qualifying a parallel rollout. For a fresh deployment, specify `maester-runbook`.

1. **Job 1 — Runtime & host readback (`RuntimeValidationOnly`)**:
   ```powershell
   ./scripts/Invoke-RunbookValidation.ps1 `
     -SubscriptionId $env:AZURE_SUBSCRIPTION_ID `
     -TenantId $env:AZURE_TENANT_ID `
     -ResourceGroupName $env:AZURE_RESOURCE_GROUP `
     -AutomationAccountName "aa-$($env:AZURE_ENV_NAME)" `
     -RunbookName '<candidate>' `
     -RuntimeValidationOnly `
     -PassThru
   ```
   - Verify pre-job published-source SHA-256 check AND post-job job-specific `/jobs/{jobId}/runbookContent` SHA-256 check both pass, raw `/jobs/{jobId}/output` parses cleanly, job finishes `Completed`, and `Evidence.Scope == 'RuntimeImportsOnly'`.
   - Record observed `PowerShellVersion` (stable `7.6.x` or `7.6.0-preview.5`), `DotNetVersion` (`10.x`), `PesterLoaded == true`, and all 7 verified module paths under the isolated temp root.
2. **Job 2 — Real managed-identity native assessment (full core workload + enabled integrations)**:
   ```powershell
   ./scripts/Invoke-RunbookValidation.ps1 `
     -SubscriptionId $env:AZURE_SUBSCRIPTION_ID `
     -TenantId $env:AZURE_TENANT_ID `
     -ResourceGroupName $env:AZURE_RESOURCE_GROUP `
     -AutomationAccountName "aa-$($env:AZURE_ENV_NAME)" `
     -RunbookName '<candidate>' `
     -ExpectStorage `
     -VerifyStorageReadback `
     -StorageAccountName $env:STORAGE_ACCOUNT_NAME `
     -PassThru
   ```
   (For the broader workload gate, add `-AssessmentSelection Full`. Add `-ExpectExchangeImport`, `-ExpectTeamsImport`, and/or `-ExpectAzure` for each enabled optional workload.)
   - `-ExpectStorage` verifies the job receipt's publication status and archive filename pattern (`Evidence.StorageReceiptVerified == true`, `Evidence.StorageReadbackVerified == false`).
   - `-VerifyStorageReadback` executes a **distinct authenticated storage readback acceptance check** (`Test-AutomationStorageReadback`) and returns `StorageReadback` (`Kind == 'Maester.StorageReadbackEvidence'`, `StorageReadbackVerified == true`) separately from job-output receipt validation.
   - Verify job finishes `Completed`, job-specific `/jobs/{jobId}/runbookContent` matches local source, and `Evidence.Receipt` passes strict validation:
     - `RequestedJobId` equals Job 2's GUID
     - `Runtime.PesterLoaded == true` and `Runtime.Packages.Maester == '3.0.0'`
     - `Assessment.CatalogVersion == '3.0.0'`, `ReportSchemaVersion == '2.1'`
     - `Counts.ErrorCount == 0` and `(PassedCount + FailedCount + InvestigateCount) > 0`. Each reviewed native-only selected ID must execute with `Passed` or `Failed`. A missing or skipped required ID blocks the receipt.
     - `Assessment.Workloads.Entra.CompletedCount > 0` (catalog-backed `Graph` / Entra rows only — non-Entra rows such as `AD-CFG-01` do not satisfy the Entra gate) and `Connected == true`, `CompletedCount > 0` for each enabled integration, plus recorded `SkipReasons`
     - `Publication.Archive == 'Published'`, `Publication.ArchiveBlobName` non-empty, `Publication.Latest == 'Published'`, `Publication.Mail == 'Disabled'`

## 5. Report bytes and receipt verification (distinct authenticated readback result)

1. Verify `StorageReadback` from `-VerifyStorageReadback` (or invoke `Test-AutomationStorageReadback` directly) against **both** `latest/latest.html` and the matching `archive/<ArchiveBlobName>` (`maester-report-<timestamp>.html.gz`) in the lab storage account (`stmaester...`).
2. Confirm blob metadata (`Content-Type: text/html` on `latest.html`; `Content-Type: application/gzip` and `Content-Encoding: gzip` on the archive blob).
3. Confirm `StorageReadback.LatestSha256` and `StorageReadback.ArchiveDecompressedSha256` **both** match `Evidence.Receipt.Assessment.ReportSha256` byte-for-byte.
4. Confirm no JSON or JUnit files were uploaded to storage containers.
5. If optional Web App was enabled, verify `index.html` bytes match `ReportSha256` and Easy Auth restricts access to the configured security group.

## 6. Parallel cutover rollback rehearsal to effective 2.2.0

> **Prerequisite — retained exact 2.2.0 baseline:** Paired rollback rehearsal requires starting from a **verified working Maester 2.2.0 deployment** and retaining its actual published 2.2.0 runbook source + `PowerShell-76-Maester` runtime environment pair. A fresh Maester 3.0.0 deployment supplies no 2.2.0 baseline and cannot substitute for an upgrade+rollback rehearsal.

1. Confirm the retained 2.2.0 runtime environment `PowerShell-76-Maester` (containing `Maester 2.2.0` SHA-256 `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c` and `Pester 6.2.0`) remained untouched alongside `PowerShell-76-Maester-300`.
2. Follow the [parallel rollback procedure](upgrade-preservation.md#parallel-runbook-rollout-when-the-original-guid-is-an-external-contract). Disable the candidate schedule and drain active candidate jobs. Verify the original 2.2.0 source/runtime pair and exact association before re-enabling the legacy schedule.
3. Read back `maester-runbook` (`state == 'Published'`, `runtimeEnvironment == 'PowerShell-76-Maester'`, content SHA-256 equals 2.2.0 runbook), verify schedule and `jobSchedule` association properties are unchanged, and verify existing Graph app role assignments were **not** revoked.
4. Run one post-rollback validation job on 2.2.0 to confirm operational rollback.

## 7. Disposable lab cleanup

1. Remove `CanNotDelete` resource locks on the disposable lab Automation Account and Storage Account (and Web App if deployed).
2. Run `azd down --force --purge` (or delete `rg-maester300lab`) and confirm the resource group and Automation Account are gone.
3. Verify the Automation managed identity service principal was deleted by Azure upon Automation Account deletion and no stray Easy Auth app registrations or unintended tenant grants remain.
