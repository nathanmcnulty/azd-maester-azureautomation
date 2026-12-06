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
3. Run `azd provision --preview` (or compile `infra/main.bicep`) and verify:
   - Runtime environment `PowerShell-76-Maester-300` targets PowerShell `7.6`.
   - Exactly 6 core packages are declared (`Az.Accounts 5.5.3`, `Maester 3.0.0` with SHA-256 `56803C2BFE4091DD25F9A3E2BE5B946805DDC8794D08C24C9835B096EF663C10`, `NuGet 1.3.3`, `PackageManagement 1.4.8.1`, `PowerShellGet 2.2.5`, `Microsoft.Graph.Authentication 2.41.0`), plus optional Exchange/Teams only if enabled.
   - **No `Pester` package resource** is declared.
   - No `jobSchedule` resource is declared in ARM.

## 2. Runbook, package, and identity readback + reviewed Graph consent

1. Provision the disposable lab infrastructure (`azd provision`) with `Setup-PostDeploy.ps1 -PlanOnly` first:
   - Record the emitted Graph consent plan JSON and `planHash` for the Automation managed identity `principalId` in the selected tenant.
   - Confirm `desired` contains only the 8 `Minimal` read-only roles (or 19 `Extended` read-only roles if selected), `includeMailSend = false`, and `removalPolicy = 'PreserveExistingGrants'`.
2. Approve the exact plan hash (`azd env set MAESTER_APPROVED_GRAPH_PLAN_HASH <planHash>`) and complete `Setup-PostDeploy.ps1` (normal publish and schedule attachment path).
3. Perform exact ARM and Graph readback:
   - **Packages**: `GET .../runtimeEnvironments/PowerShell-76-Maester-300/packages?api-version=2024-10-23` -> verify `Succeeded` provisioning state, exact versions, and absence of `Pester`.
   - **Runbook**: `GET .../runbooks/maester-runbook?api-version=2024-10-23` and `.../content?api-version=2024-10-23` -> verify `state == 'Published'`, `runtimeEnvironment == 'PowerShell-76-Maester-300'`, and BOM/CRLF-normalized SHA-256 matches local `scripts/Invoke-MaesterAutomationRunbook.ps1`.
   - **Identity & Graph grants**: `GET .../automationAccounts/aa-maester300lab?api-version=2023-11-01` -> verify SystemAssigned `principalId`; `GET https://graph.microsoft.com/v1.0/servicePrincipals/<principalId>/appRoleAssignments` -> verify exact approved read-only roles and zero unapproved write/mail roles.
   - **Schedule & association**: Read back `maester-weekly-sunday` and the owned `jobSchedule` GUID; snapshot their full properties before running jobs.

## 3. Native test selection

- **Focused lab selection**: Pick a small, fast set of read-only native Entra test IDs (for example `-TestId @('MT.1068','MT.1069')`) for deterministic job turnaround, or omit `-TestId` for full default built-in discovery (Preview, LongRunning, and optional `ZTA` pack remain excluded by default).

## 4. Execute two validation jobs

1. **Job 1 — Runtime & host readback (`RuntimeValidationOnly`)**:
   ```powershell
   ./scripts/Invoke-RunbookValidation.ps1 `
     -SubscriptionId $env:AZURE_SUBSCRIPTION_ID `
     -TenantId $env:AZURE_TENANT_ID `
     -ResourceGroupName $env:AZURE_RESOURCE_GROUP `
     -AutomationAccountName "aa-$($env:AZURE_ENV_NAME)" `
     -RuntimeValidationOnly `
     -PassThru
   ```
   - Verify pre-job published-source SHA-256 check passes, job finishes `Completed`, and `Evidence.Scope == 'RuntimeImportsOnly'`.
   - Record observed `PowerShellVersion` (stable `7.6.x` or `7.6.0-preview.5`), `DotNetVersion` (`10.x`), `PesterLoaded == false`, and all 6 verified module paths under the isolated temp root.
2. **Job 2 — Real managed-identity native assessment**:
   ```powershell
   ./scripts/Invoke-RunbookValidation.ps1 `
     -SubscriptionId $env:AZURE_SUBSCRIPTION_ID `
     -TenantId $env:AZURE_TENANT_ID `
     -ResourceGroupName $env:AZURE_RESOURCE_GROUP `
     -AutomationAccountName "aa-$($env:AZURE_ENV_NAME)" `
     -TestId @('MT.1068','MT.1069') `
     -ExpectStorage `
     -PassThru
   ```
   - Verify job finishes `Completed` and `Evidence.Receipt` passes strict validation:
     - `RequestedJobId` equals Job 2's GUID
     - `Runtime.PesterLoaded == false` and `Runtime.Packages.Maester == '3.0.0'`
     - `Assessment.CatalogVersion == '3.0.0'`, `ReportSchemaVersion == '2.1'`
     - `Counts.ErrorCount == 0` and `(PassedCount + FailedCount + InvestigateCount) > 0`
     - `Publication.Archive == 'Published'`, `Publication.Latest == 'Published'`, `Publication.Mail == 'Disabled'`

## 5. Report bytes and receipt verification

1. Download `latest/latest.html` and the matching `archive/maester-report-<timestamp>.html.gz` from the lab storage account (`stmaester...`).
2. Verify blob metadata (`Content-Type: text/html` on `latest.html`; `Content-Type: application/gzip` and `Content-Encoding: gzip` on the archive blob).
3. Compute SHA-256 of `latest.html` and of the gzip-decompressed archive blob; verify **both** match `Evidence.Receipt.Assessment.ReportSha256` byte-for-byte.
4. Confirm no JSON or JUnit files were uploaded to storage containers.
5. If optional Web App was enabled, verify `index.html` bytes match `ReportSha256` and Easy Auth restricts access to the configured security group.

## 6. Paired rollback rehearsal to effective 2.2.0

1. Provision (or retain) the 2.2.0 runtime environment `PowerShell-76-Maester` (containing `Maester 2.2.0` SHA-256 `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c` and `Pester 6.2.0`) alongside `PowerShell-76-Maester-300`.
2. Restore the 2.2.0 runbook bytes (draft upload + publish) and rebind `maester-runbook` via runtime-only PATCH (`api-version=2024-10-23`, body `{"properties":{"runtimeEnvironment":"PowerShell-76-Maester"}}`) as a **pair**.
3. Read back `maester-runbook` (`state == 'Published'`, `runtimeEnvironment == 'PowerShell-76-Maester'`, content SHA-256 equals 2.2.0 runbook), verify schedule and `jobSchedule` association properties are unchanged, and verify existing Graph app role assignments were **not** revoked.
4. Run one post-rollback validation job on 2.2.0 to confirm operational rollback.

## 7. Disposable lab cleanup

1. Remove `CanNotDelete` resource locks on the disposable lab Automation Account and Storage Account (and Web App if deployed).
2. Run `azd down --force --purge` (or delete `rg-maester300lab`) and confirm the resource group and Automation Account are gone.
3. Verify the Automation managed identity service principal was deleted by Azure upon Automation Account deletion and no stray Easy Auth app registrations or unintended tenant grants remain.
