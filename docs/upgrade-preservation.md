# Existing-deployment upgrade preservation

A normal provision still creates the complete solution. When preprovision verifies an existing, receipt-bound (or explicitly adopted) Automation deployment, it reads the live schedule, published PowerShell runbook, and jobSchedule association before ARM runs. Existing schedules and runbooks are omitted from ARM entirely. Postprovision updates only the existing runbook runtime binding through a guarded PATCH when it differs from the declared target. Postprovision never PUTs an existing association, preserving parameters and `runOn`. Matching local and published runbook content skips draft upload and publication. Both normal and runtime-only upgrades block changed source on a scheduled runbook, even when its schedule is paused. Preprovision checks the selected deployment or the wizard’s deterministic default resource group before wizard or ARM writes, and postprovision rechecks before consent, storage access, or setup writes. A postprovision consent plan still returns its usual result and warns that apply is blocked. When publication is allowed, postprovision rereads the complete association list immediately before draft upload and again before publish. Publication requires exclusive control over scheduling writes from the initial deployment checks through publication. Azure provides separate requests for inventory reads and runbook writes, so those checks cannot enforce exclusivity.

The ownership checks fail closed on unreadable, malformed, paginated, missing, conflicting, or ambiguous resources. A saved environment flag is not ownership evidence. A missing previously owned association, schedule, or published runbook requires reconciliation; it is never silently recreated. Existing adoption requires the exact live account ID, managed-identity principal ID, and association GUID. Do not manufacture receipts to bypass these checks.

Azure Automation [jobSchedule GET responses](https://learn.microsoft.com/en-us/rest/api/automation/job-schedule/get?view=rest-automation-2024-10-23) can omit top-level `name` and `type`. Association identity therefore requires the exact full resource ID and matching `properties.jobScheduleId`; any supplied name/type must agree. The required GUID is never recovered from a label, raw responses are not rewritten, and a replacement GUID still requires explicit reconciliation even when schedule/runbook linkage is unchanged. Schedule and runbook resource checks remain strict.

## Review a provider-replaced association

Keep the existing deployment stopped at the ownership gate if the original GUID disappears. Preserve the original receipt, exact old association, complete current inventory, exact reads of the old and proposed GUIDs, and the published rollback artifact. In the #56 disposable diagnostic, all four publish actions replaced the association GUID, during both upgrade and rollback and with runtime binding performed before or after publishing. The schedule pause, draft uploads, and runtime PATCHes retained the exact association GUID in those trials. The postdeploy hook rechecks ownership before and after a permitted runtime binding change. Use the approval procedure below to recover from an independently diagnosed provider replacement after restoring the original source and runtime.

After recovering the original published source and runtime, use PowerShell 7.5 or later to run `scripts/Review-JobScheduleReplacement.ps1 -EvidencePath <capture.json> -RollbackSourcePath <original.ps1> -JournalPath <new-journal.json>` to check a proposed mapping offline. The evidence document uses `accountId`, `principalId`, `originalAccount`, `currentAccount`, `originalAssociation`, `replacementAssociation` (exact GET), `originalLookup` (exact `resourceId` and numeric HTTP `status`), `currentAssociationInventory` (complete `value` array), `originalSchedule`, `currentSchedule`, `originalRunbook`, `currentRunbook`, `originalPublishedSha256`, and `currentPublishedSha256`. Keep the raw capture and successful fresh rollback receipt alongside the journal.

A journal records a candidate mapping for operator review and refuses to overwrite an earlier journal. The verifier requires the original exact GET to be 404 and exactly one entry involving either endpoint, with matching runbook, schedule, worker, and parameter values. The production ownership gate still rejects the old receipt against a replacement GUID.

### Approve a metadata-only replacement

Use this separately authorized procedure after validating the restored published runbook and retaining the rollback job receipt and report readback. It requires a selected azd environment whose complete ownership receipt and derived association ID both still identify the original GUID. For custom solution metadata, the selected environment must already have an explicit `AUTOMATION_ADOPT_SOLUTION_TAG` and `AUTOMATION_UPGRADE_PRESERVE_ACCESS=true`. The captured and live tags must match that exact value. An ownership adoption triplet requires separate review. Inventory outside consumers, including monitoring, automation, and any stored resource IDs. Approve the replacement explicitly only once those consumers can tolerate or have a migration plan for the ID change.

From the deployment's azd project root, hash the exact journal you reviewed and run the approval command with the exact environment, subscription, tenant, and resource group. Use an access-controlled directory and a new filename for the original receipt archive. Keep Azure deployment, azd configuration, and local azd writers idle throughout the operation. The command checks the project manifest and effective user configuration before azd environment access. It stops if either can select a remote backend or the manifest uses top-level YAML syntax it cannot verify.

```powershell
./scripts/Approve-JobScheduleReplacement.ps1 -EnvironmentName <environment> `
  -SubscriptionId <subscription-guid> -TenantId <tenant-guid> -ResourceGroupName <resource-group> `
  -EvidencePath <capture.json> -RollbackSourcePath <original.ps1> -JournalPath <reviewed-journal.json> `
  -ApprovedJournalSha256 <reviewed-journal-sha256> -OriginalReceiptArchivePath <new-original-receipt.json> `
  -ApproveExternalAssociationIdReplacement
```

Approval revalidates the offline evidence and then reads the exact account and system-assigned identity, old and replacement associations, full association inventory, schedule, published runbook, and published bytes twice from ARM. Both passes must agree, return 404 for the exact old ID, confirm the exact approved replacement as the sole association using either endpoint, and verify its worker and parameters. The command archives the original ownership receipt before updating `AUTOMATION_OWNED_JOB_SCHEDULE_ID` and `AUTOMATION_JOB_SCHEDULE_ID` in one azd invocation and verifies the readback. It uses only GET requests against ARM. The original evidence and review journal are retained.

The ARM reads and azd write do not share a transaction. Use the same project, journal digest, and archive path after an interruption. With both GUIDs still original, the command verifies any existing archive and performs the write after fresh ARM checks. With both GUIDs already replaced, it requires the exact archive and freshly verifies the provider state before returning without writing. The archive is bound to the project, target, and approved journal bytes. Preserve any older archive format for explicit recovery review. Keep the deployment stopped for explicit recovery if either GUID is unexpected, the pair is mixed, or the archive is missing after the write or differs from the approved operation.

### Parallel runbook rollout when the original GUID is an external contract

Keep the original published runbook, runtime, schedule resource, association and receipt in place. Under separate authorization, publish the candidate to a distinct runbook in the same account and bind it to the separate candidate runtime. Leave it unscheduled during manual validation. Verify the exact executed source, runtime import and native assessment receipts, and authenticated report bytes. Isolate validation report output from the authoritative latest report and keep mail disabled.

Prepare a distinct disabled schedule with the approved recurrence, timezone and next eligible window, and capture the new association's exact ID, worker and parameters. Obtain approval for a separate scheduling and external-consumer cutover. In a window clear of scheduled and active jobs, disable the legacy schedule, verify it is disabled and its original association still resolves by GUID, then enable the candidate schedule. Verify that only the candidate can fire, read back its next invocation, and verify the first scheduled job receipt and report. Roll back by disabling the candidate schedule, draining any active candidate job, and re-enabling the original only after exact verification of its receipt-bound association and published source/runtime. Stop for operator review if the original GUID changes at any step. The repository hooks remain bound to the original names, so the parallel runbook and schedule require separate lifecycle management.

## Bounded runtime-only mode

For an existing verified deployment, explicitly set:

```powershell
azd env set AUTOMATION_UPGRADE_PRESERVE_ACCESS true
```

This mode changes only the Automation runtime environment, its package resources, and the runbook runtime binding. It omits account, storage, web app, lock, variable, role-assignment, and other non-runtime infrastructure writes. It also bypasses all postdeployment Graph/Exchange/Teams/Azure grants, the deploying user's storage grant, Easy Auth, application/service-principal setup, and consent. Existing setup statuses and assignment receipts are retained. Before ARM and again before postdeployment writes, the published script must match the checked-in local workflow after BOM/CRLF normalization. A mismatch reports hashes and stops; runtime-only mode never authorizes replacing a different script. Use the [parallel rollout](#parallel-runbook-rollout-when-the-original-guid-is-an-external-contract) when the candidate changes the source of a scheduled runbook. Exact existing storage, optional Web App, account, and identity outputs are still validated. The mode rejects a new or unverified deployment and cannot change Web App deployment mode.

This is not a full solution upgrade. Desired changes to non-runtime infrastructure and permissions are intentionally outside this mode. Return to the normal provisioning flow only when those changes are intended and authorized:

```powershell
azd env set AUTOMATION_UPGRADE_PRESERVE_ACCESS false
```

### Retain the old runtime for rollback

The default runtime target remains `PowerShell-76-Maester`. Updating packages in that same environment affects every runbook bound to it; it does not preserve an untouched old runtime. Before an upgrade that requires retained-runtime rollback, select a distinct reviewed target in the same azd environment:

```powershell
azd env set AUTOMATION_RUNTIME_ENVIRONMENT_NAME PowerShell-76-Maester-230
```

Preprovision validates the selected name and rejects process-only targets or conflicting process/environment values. The compiled runtime, all nine package declarations, fresh runbook binding and declared runtime outputs use this target; existing guarded postprovision binds to those outputs. An absent or empty setting retains the original default. A custom name is a target selector, not an adoption, deployment, cleanup or rollback approval.

Inspect the actual preview before applying: the old runtime/packages must have no changes, the new target must be independently verified, and the deployment must remain incremental. Preserve the original script bytes and runtime identity, plus schedules and associations. A distinct runtime name does not bypass the published/local script-content check: a changed script needs its own reviewed update and rollback decision. Native package readiness, runbook binding and restoration remain separate acceptance gates. Do not delete a retained runtime while any runbook or rollback plan depends on it. See [Microsoft's runtime update behavior](https://learn.microsoft.com/en-us/azure/automation/manage-runtime-environment#update-runtime-environment).

`AUTOMATION_EXISTING_RESOURCES` is a derived preprovision value, not a user-supplied adoption mechanism. It is refreshed from live reads and advances after a successful first association. Conflicting process and selected-environment controls fail rather than silently changing mode.

## Explicitly adopted custom metadata

A deployment whose `solution` tag was explicitly customized can use `AUTOMATION_ADOPT_SOLUTION_TAG` to state the exact expected value. This is accepted only in runtime-only preservation mode and only with a complete selected-environment ownership receipt or explicit account/principal/jobSchedule adoption triplet. Every stage rechecks the live account identity and association; a flag or matching tag alone never establishes ownership. No historical alias is assumed, no tag is inferred from the live resource, and no resource is retagged. Canonical fresh/full provisioning still requires `automation-account`. Clear the explicit tag before returning to that flow.

Preservation preflight also verifies the exact resource-group identity and evaluates the template's deterministic storage/Web App names locally using the existing Bicep CLI. `STORAGE_ACCOUNT_NAME`, and `WEB_APP_NAME` when enabled, must match those targets. The Automation `StorageAccountName` variable is an externally configured report destination; it is left unchanged and cannot supply deployment ownership or replace missing outputs.

This local evaluation requires an already installed Bicep CLI supporting `using none` (0.31.0 or newer). Set `BICEP_EXE`, put the executable on PATH, or use Azure CLI's existing Bicep installation. The hook never installs a tool or invokes Azure to evaluate the naming expression. It isolates compiler inputs from inherited parameter overrides, preserves the exact ARM resource-group ID casing, and fails closed when evaluation or output verification fails.

## Existing runbook runtime updates

Live validation showed that an existing-runbook create-or-update PUT can leave the runbook in `Edit`, even without a content link; omitting metadata can also reset tags, description and logging. Existing runbooks are therefore never PUT by ARM. Fresh deployments keep their original bootstrap/default creation path.

After the runtime/packages deploy and the local-content check succeeds, postprovision uses Microsoft's documented [direct runtime-environment update](https://learn.microsoft.com/en-us/azure/automation/manage-runtime-environment#update-runbook). The PATCH body contains only `properties.runtimeEnvironment`. Its desired name/version come from the declared runtime resource's deployment outputs, with no process fallback or inference from the current binding. The exact runtime must exist under the verified Automation account and match its ID, name, type, PowerShell language and version. Missing or inconsistent outputs stop setup.

Immediately before PATCH, fresh exact reads must still show the receipt-bound association, unchanged schedule, and a Published PowerShell runbook whose published content matches the local workflow after BOM/CRLF normalization. A local metadata snapshot compares location, tags, description and logging after PATCH; published state, runtime binding, content, schedule and association are checked separately. These snapshots are never inserted into an ARM parameter document. The retired `AUTOMATION_EXISTING_RUNBOOK_METADATA` value is ignored, including stale values containing quotes, newlines, backslashes or `${...}` text.

An already-bound runbook skips PATCH. Any pre-existing `Edit` state still stops before deployment; a provider transition to `Edit` or any unexpected readback stops after PATCH. This flow never recovers, uploads, or publishes an arbitrary draft. A previously interrupted PUT that left `Edit` needs separate evidence-bound reconciliation and authorization. The direct PATCH's provider behavior remains a live acceptance gate; documentation and mocks do not establish it.

## Explicit runtime target and paired rollback

Maester 3.0.0 defaults to `PowerShell-76-Maester-300` so an existing `PowerShell-76-Maester` 2.2.0 runtime (with Maester 2.2.0 and Pester 6.2.0) remains intact for rollback. You can also set an explicit runtime target in the selected `azd` environment before provisioning:

```powershell
azd env set AUTOMATION_RUNTIME_ENVIRONMENT_NAME PowerShell-76-Maester-300
```

A scheduled 2.2.0 deployment with different published source requires the [parallel runbook rollout](#parallel-runbook-rollout-when-the-original-guid-is-an-external-contract). The migration flag cannot authorize in-place publication against an existing association. Keep the original 2.2.0 source and runtime as a pair and retain the original schedule, association, and tenant grants through validation and cutover.

## Explicit validation-job control

Normal deployments retain the existing default of running validation. A local override takes precedence over the shared wizard's `VALIDATE_RUNBOOK_ON_PROVISION` setting:

```powershell
azd env set AUTOMATION_VALIDATE_RUNBOOK_ON_PROVISION false
```

With `false`, postprovision starts no validation job and the summary says `Skipped`. To authorize a single validation invocation, set it to `true` for that invocation, then explicitly restore `false` before repeating. This is an explicit control, not an automatically consumed one-shot token. A validation job runs the real report workflow, including storage writes and any configured email recipient; approve those effects before enabling it.

## Required live acceptance gate

Offline tests prove emitted request shapes and hook behavior, not Azure provider semantics. In particular, the direct runtime-only PATCH must be verified to retain Published state, published content and metadata while changing `runtimeEnvironment`. Do not treat the candidate as live-accepted before this gate.

1. Select and independently verify the intended existing azd environment, subscription, tenant, account, and managed identity. Snapshot exact account/runbook/runtime identities, published bytes and SHA-256, full schedule configuration and enabled state, all associations (including parameters/`runOn`), grants, Easy Auth, setup statuses/receipts, and existing job IDs. Preserve the old runtime and rollback artifact.
2. Enable bounded runtime-only mode and disable validation. Inspect the compiled template/preview: no active runbook, schedule, association, grant, account/storage/web, or other non-runtime ARM writes. Verify the declared runtime name/version outputs and the later single-property PATCH target. Stop on any unexpected target or difference. Keep deployment mode incremental; do not use complete mode or teardown.
3. Perform the approved deployment in the actual target. Compare full snapshots and confirm only the intended runtime binding/packages changed. Verify Published state, published runbook bytes and preserved metadata immediately, including after an interrupted postprovision path where feasible. A provider reset or missing resource is a blocker, not a successful test.
4. When the specific validation job and its report/email effects are authorized, enable validation for one invocation, record its job ID/outcome, and restore the override to `false`. Retain the pre-existing weekly schedule exactly, including an enabled Sunday 10:34 UTC schedule or any disabled/custom configuration.
5. Repeat normal provision with validation disabled. Also repeat an approved actual ARM redeployment with `azd provision --no-state`, because azd may skip ARM when its template/parameter state is unchanged. Compare snapshots again and prove no additional runtime PATCH when already bound, validation job, association PUT, seed publication, grants, or schedule drift. Cached repeat success alone is insufficient.
6. If acceptance fails, stop. Use the previously approved rollback artifact to rebind the retained old runtime, verify published bytes and schedule/association state again, and retain failure evidence. No runtime deletion is part of this change.

This candidate is limited to this repository. Vendored shared hooks and the Web App component are unchanged.
