# Azure Automation runtime observations

## West US on December 16, 2026

The fresh Automation runtime environment was configured for PowerShell 7.6.
Its single runtime-only job reported **PowerShell 7.6.9** and **.NET 10.0.14**.
The immutable job-source endpoint returned the maintained runbook at revision
`677690da3bf5eb86a1d5fc9d6a0e4cdc97bb221f`.

The job completed all seven pinned default module imports.

| Module | Version |
| --- | --- |
| NuGet | 1.3.3 |
| PackageManagement | 1.4.8.1 |
| PowerShellGet | 2.2.5 |
| Az.Accounts | 5.5.3 |
| Microsoft.Graph.Authentication | 2.41.0 |
| Pester | 6.2.0 |
| Maester | 2.2.0 |

The account had no managed identity, schedules, job schedule links, or webhooks.
All observed job streams were Output. Azure Resource Manager and the Azure CLI
independently confirmed the disposable resource group was gone after deletion.

Use the actual process versions from your own account to qualify the selected
runtime. The earlier preview-host workaround remains historical evidence.
Managed identity, optional workloads, ordinary assessments, report access,
retention, and rollback each require a separate live check.
[Runtime observation and preview history](https://github.com/nathanmcnulty/azd-maester-azureautomation/issues/45)
