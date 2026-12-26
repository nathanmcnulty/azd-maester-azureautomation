# Run an approved drift comparison in Azure Automation

The scheduled Maester run excludes native MT.1060 and its instances and ignores inherited drift settings. An approved drift comparison is a separate, unscheduled PowerShell 7.6 job with a reviewed data archive and its own exact job ID. The workflow uses the native Maester 3.0.0 comparator. Baseline capture, updates, remediation and permission changes remain outside this workflow.

The approval, baseline manifest, and current manifest must use schema version `2.0` and include `"maesterVersion": "3.0.0"`. The fresh approval binds both manifest digests and the exact account and validation ID. The job produces native instance IDs `MT.1060.<case>.<1–4>`. The `completed.json` receipt declares Maester 3.0.0 and schema 2.0.

The existing native Automation hold applies. Before using this workflow, confirm the reviewed Azure Automation account, system-assigned principal, private storage account and containers, effective access, exact job identity and rollback scope with the lab owner. The dedicated input container must be private, distinct from the report archive and latest containers, and limited to the approved operator and workload. The workflow does not create containers or grant access.

## Prepare the reviewed artifacts

Use `scripts/New-MaesterAutomationDriftRunbook.ps1` on Linux with an owner-only output directory. Supply the existing approved manifest, its reviewed SHA-256, the directory of exact reviewed JSON inputs, the automation principal, the intended dedicated runbook name, a preselected Automation job GUID, and the exact storage account resource ID and private input container.

The renderer writes an input ZIP and a PowerShell runbook using create-new owner-only files. It reports each SHA-256 and the private input blob path. The rendered runbook contains the reviewed bindings and helper source. Snapshot data stays in the separate archive. The Automation account, tenant, environment, producer revision, input digests, expiry and request ID are rechecked before comparison.

## Job and report evidence

After the native gate is cleared, the authorized operator can stage the ZIP as a create-only blob at the reported input path, publish the exact reviewed script to the dedicated unscheduled runbook, and submit the exact preselected job GUID with `ApprovedDriftValidationId` set to the approval record’s `runId`.

The runbook verifies its own job and observed account identity before reading the bounded ZIP. The private claim at `approved-drift/claims/<validation-id>.json` is create-only. A prior claim stops assessment, including after a partial or uncertain failure. Inspect the exact job and artifacts before deciding how to qualify another run.

Ordinary and approved runbooks serialize their use of process-wide settings within a shared Automation worker. A job that cannot acquire that lock within five minutes stops before comparison. Verified Microsoft Graph SDK code stays in an owner-only cache for the lifetime of the worker so its DLL resolver can serve successive jobs. Input archives and working copies use per-job staging. The comparison uses private local staging, restores process drift settings, and removes the input material before publishing. Reports go to `archive/approved-drift/results/<validation-id>/`. Only a final `completed.json` written after all reports establishes a completed publication. This job leaves the scheduled report pointer, Web App, and mail delivery outside its report path. Record effective access, retention and rollback evidence in the native qualification issue.

- [Azure Automation job metadata](https://learn.microsoft.com/en-us/azure/automation/manage-runbooks)
- [Azure Blob conditional writes](https://learn.microsoft.com/en-us/rest/api/storageservices/specifying-conditional-headers-for-blob-service-operations)
- [Azure Automation shared-worker behavior](https://learn.microsoft.com/en-us/azure/automation/shared-resources/modules#cmdlet-state)
