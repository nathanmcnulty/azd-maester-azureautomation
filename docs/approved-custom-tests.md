# Approved custom tests in Azure Automation

The package manifest must use schema version 2 and Maester 3.0.0. Rebuild from the reviewed test source and approve the new manifest digest and host target. A 2.x package or result is rejected, even if its old hash still matches. The archive receipt declares receipt schema 2, Maester 3.0.0 and result schema 2.1. The Approved Custom lane runs the broad native assessment plus the approved Pester cases, with the same connector and additional Graph check settings as the normal run. Raw NUnit discovery failures stop publication.

The standard scheduled runbook continues to run built-in Maester tests. Approved custom tests use a separately rendered runbook and an explicit job parameter. The custom runbook requires PowerShell 7.6 or later and an approved system-assigned managed identity.

Custom tests run as trusted code with the runbook identity's privileges. A verified hash binds the approved bytes. Review the source, helpers, permission requirements, workload identity and archive audience before allowing a native run. Resolve any declared permission gaps through their existing owners.

## Prepare the reviewed artifacts

Build and render offline on Linux with PowerShell 7.6 or later. Use reviewed test files, an immutable source revision, the selected tenant and subscription, and the full resource ID of the private storage account.

    Import-Module ./scripts/Maester.CustomTests.psm1
    $package = New-MaesterCustomPackage -SourcePath $reviewedTests -Destination $packagePath -PackageId EXAMPLE -SourceRepository $sourceRepository -SourceRevision $sourceCommit -TenantId $tenantId -SubscriptionId $subscriptionId

A package named EXAMPLE declares test IDs such as CUSTOM.EXAMPLE.1. Verify the manifest SHA-256 through the approval record before rendering.

    ./scripts/New-MaesterAutomationCustomRunbook.ps1 -PackageRoot $package.Path -ApprovedManifestSha256 $approvedManifestSha256 -StorageAccountResourceId $archiveResourceId -OutputPath $privateRunbookPath

The renderer returns exact runbook, manifest and archive digests. The generated PowerShell script contains the approved package and is private assessment material. Retain the exact script bytes for later verification. The normal setup continues to publish only the standard runbook.

## Qualify the isolated runbook

After approval of the exact rendered artifact and the target, the lab owner publishes it under a separate, unscheduled runbook name and records the published content digest. Pass **ApprovedCustomManifestSha256** with the exact reviewed digest on the manually selected job. Missing, mismatched and ambient values fail before runtime setup. Verify the managed identity and subscription before execution. Use the configured private archive and its approved audience.

Successful assessment publishes a new compressed HTML report in the private archive. The name contains the manifest SHA-256 and a unique run identifier. The job emits the exact archive blob name, package digests, source revision and test result counts after private staging cleanup. A policy finding remains reportable. An errored or incomplete assessment blocks publication. Custom runs bypass email, the dashboard pointer and the Web App. The runbook removes temporary package and report staging.

To roll back, retain the unchanged standard schedule. For a previous custom revision, use a reviewed Maester 3.0.0 runbook and its matching schema 2 manifest digest in a new authorized job. Verify report readback, retention, rollback and cleanup within native qualification. Offline verification uses synthetic inputs and simulated transport.
