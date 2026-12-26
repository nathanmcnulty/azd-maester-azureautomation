# Manual Maester 3.0 trial

Provisioning does not create, publish or schedule the separate maester-300-manual-trial runbook. A separately approved disposable target must have the exact script Invoke-Maester300TrialRunbook.ps1 published under that name and bound to PowerShell-76-Maester-300. Keep publication frozen from preflight through job completion.

Use Invoke-RunbookValidation.ps1 with -ManualMaester300Trial and an explicit subscription, tenant, resource group and Automation account. Omit -RunbookName. Add -RuntimeValidationOnly to verify the seven locked package imports before Graph authentication. Otherwise the trial runs the reviewed Minimal Entra assessment. The runbook requires the actual Azure job ID and verifies that the process-scoped managed identity Graph context belongs to the selected tenant and holds the required effective read-only application roles. The trial does not apply consent or request any grants.

## License and execution prerequisites

The locked Maester 3.0.0 catalog requires the `AAD_PREMIUM` service plan for ten of the twelve selected controls. Verify that the selected tenant has an applicable plan before the assessment. This prerequisite is separate from the eight effective Graph read roles. A missing plan can leave controls unexecuted even when all eight roles are present. Keep the existing roles unchanged if Maester displays its broader permissions advisory.

All twelve selected native controls must finish as `Passed` or `Failed`. A policy finding counts as execution. A selected skip, including `LicenseNotFound`, an `Investigate` outcome or an execution error prevents acceptance. Unselected catalog rows can remain `NotRun`. The imports-only check does not verify licensing or assessment coverage.

The validator checks the published source and runtime binding before submission, then reads the job status, raw output and job-bound source. Concurrent publication can race the submit. Source readback detects a mismatch after execution. Assessment reports are temporary and policy findings can produce a success receipt. Incomplete discovery or unmatched native selection blocks the receipt. The trial does not publish reports or send mail.

Migration, schedule replacement, dynamic native test coverage and native launch remain subject to their existing owner gates. The offline package fixtures Invoke-Maester300RunbookWitness.ps1 and Invoke-Maester3Qualification.ps1 take -PackageDirectory with the locked archives.
