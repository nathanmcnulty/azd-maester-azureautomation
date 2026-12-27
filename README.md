# azd-maester-azureautomation

Deploys a production-style Maester automation solution on Azure with:

- Azure Automation (PowerShell 7.6 runtime)
- Managed identity + Graph permissions
- Storage-backed report history (`archive`) and latest pointer (`latest/latest.html`)
- Optional App Service + Easy Auth portal in WebApp mode

Local setup and maintained scripts require **PowerShell 7.6 or newer**. See
[development validation](docs/development.md) for the matching Pester baseline.

For a separately qualified manual assessment, see [approved custom tests](docs/approved-custom-tests.md).

The deployed assessment uses Maester **3.0.0** with the broad built-in assessment and the configured connectors. See the [coverage and permission changes](docs/maester-3-qualification.md).

## Quickstart (recommended)

After `azd init -t nathanmcnulty/azd-maester-azureautomation`, run from the template root:

Follow the [administrator sign-in steps](docs/operator-authentication.md), then run `azd up`.

## Versioning and shared components

This template uses the stable Maester module `3.0.0`. Shared azd hooks,
permission setup, and the optional report web app are vendored from
`nathanmcnulty/azd-reference` and recorded in `azd-components.lock.json`.

The original multi-variant catalog remains available at
[`nathanmcnulty/azd-maester`](https://github.com/nathanmcnulty/azd-maester) while
the migration is being completed.

During interactive `azd up`, the preprovision wizard prompts for:

- Include Web App / Exchange / Teams / Azure
- Security group object ID (required when Web App is enabled)
- Azure RBAC scopes (when Azure is enabled)
- Optional mail recipient

For non-interactive runs (`azd up --no-prompt`), if `AZURE_RESOURCE_GROUP` is set, `preup` creates it automatically when missing.

## Advanced options (optional)

You can optionally enable additional data collection/connectivity for Maester by enabling one or more include options in the `azd up` wizard.

- `IncludeExchange`
  - Installs `ExchangeOnlineManagement` into the Automation runtime.
  - Grants the Automation Account managed identity the Exchange app permission required for app-only Exchange Online access.
  - Creates/links an Exchange service principal for the managed identity and assigns the Exchange RBAC role `View-Only Configuration` (best-effort).
- `IncludeTeams`
  - Installs `MicrosoftTeams` into the Automation runtime.
  - Assigns the Entra directory role `Teams Reader` to the Automation Account managed identity.
- `IncludeAzure`
  - Grants Azure RBAC `Reader` to the Automation Account managed identity at one or more scopes.
  - Scopes can be management groups and/or subscriptions.

### Existing deployment upgrades

See [upgrade preservation](docs/upgrade-preservation.md) for freshly verified schedule/runbook targets and preservation, the explicit runtime-only access-preservation mode, validation-job controls, and the required live acceptance/rollback gate.

### Permission behavior

- Azure RBAC, Entra directory roles, Exchange assignments, and Microsoft Graph app-role assignments are separate authorities.
- Some environments already have the required Microsoft Graph permissions consented and assigned. If Graph consent has not been completed previously, the deployment may require a **Global Administrator or Privileged Role Administrator**. See the selected profile and permission sections for solution-specific details.
- If a step fails due to missing privileges, the scripts will:
  - Prompt you to **Stop** or **Skip** in interactive runs.
  - Default to **Skip + continue** in non-interactive runs (CI).
- Toggling an option from `Yes` to `No` in a later `azd up` run is additive only and does **not** revoke prior assignments.
- Revocation/best-effort cleanup runs on `azd down` (predown hook).

What this does:

- runs preprovision checks/auth + interactive wizard
- provisions infra and runs postprovision setup + validation hooks

## Modes

- **Quick**: Automation + Storage
- **WebApp**: Quick + Web App (Entra auth restricted by security group)

For a manual postprovision retry after a successful provision, run
`./scripts/Setup-PostDeploy.ps1 -EnvironmentName <selected-environment> -SubscriptionId <selected-subscription> -ResourceGroupName <deployed-resource-group>`.
Setup reads that environment's exact `STORAGE_ACCOUNT_NAME`,
`automationAccountName`, `automationPrincipalId`, and optional `WEB_APP_NAME`
and `WEB_APP_ENABLED` deployment outputs. A false enablement output skips Easy
Auth even when other Web Apps exist in the resource group. Missing or mismatched
targets stop setup before role assignments or Easy Auth changes; the deployment
summary uses the same exact targets.

Preprovision preserves existing Automation jobSchedules and resource locks. It
reuses the template's schedule ID only when the selected azd environment has a
complete `AUTOMATION_OWNED_ACCOUNT_ID`, `AUTOMATION_OWNED_PRINCIPAL_ID`, and
`AUTOMATION_OWNED_JOB_SCHEDULE_ID` receipt matching the live account and
association. For an existing account without that receipt, first inspect the
live account ID, managed identity principal ID, and template jobSchedule ID,
then set the corresponding `AUTOMATION_ADOPT_*` values in that same azd
environment. A partial receipt or ambiguous association stops redeployment
until the exact target is reconciled. Postprovision records ownership only
after verifying the published local runbook and exact live association.

Defaults:

- `PERMISSION_PROFILE=Extended`
- `WEB_APP_SKU=F1`
- resource group pattern: `rg-<environment>-<location>` (override with `AZURE_RESOURCE_GROUP`)

## Operations

- Runbook job validation after provision (starts an Automation job; review the Maester report for test outcomes):
  `./scripts/Invoke-RunbookValidation.ps1 -SubscriptionId <subId> -ResourceGroupName <resourceGroup> -AutomationAccountName <automationAccount> -TenantId <tenantId>`
  Use `-RequireNoMail` for explicit no-mail qualification. Configured upstream mail remains unverified in ordinary runs. See [assessment evidence](docs/assessment-evidence.md) for receipt/source binding, optional import expectations, and the separate native acceptance gate.
- Remove environment + Azure resources (includes predown cleanup):
  `azd down -e <env> --force --purge`
- Optionally remove local azd env:
  `azd env remove <env> --force`

### Cleanup details

`azd down` runs `scripts/Run-AzdPreDown.ps1`, which performs best-effort cleanup for tenant/scope-level assignments created by advanced options, including:

- Teams directory role assignments (`Teams Reader`) created by this environment
- Azure RBAC role assignments created by this environment (at selected scopes)
- Exchange Online permissions/assignments created by this environment (best-effort)

The generated setup summary in `outputs/<env>-setup-summary.md` includes tracked assignment IDs used for cleanup.

If a tracked Azure RBAC, Teams Reader, or Exchange app-role deletion fails, the hook keeps the warning, finishes the remaining cleanup attempts, and returns an error to stop `azd down`. The failing invocation does not retry deletions. Verify the affected assignment IDs in Azure or Entra before continuing. Other best-effort warnings retain their existing behavior. Use the [legacy predown recovery procedure](docs/legacy-predown-recovery.md) to reconcile confirmed absent IDs before retrying.

Select the target as the default azd environment before using legacy predown. Legacy predown uses the same environment values for preflight and cleanup. Keep the selected environment stable for the rest of `azd down`. If the selected environment has managed ownership receipts, a setup journal, generation checkpoints, or managed ownership outputs, the legacy hook stops before cleanup. Preserve the evidence for ownership review.

## Script map

- azd hooks: `scripts/Run-AzdPreUp.ps1`, `scripts/Run-AzdPreProvision.ps1`, `scripts/Run-AzdPostProvision.ps1`, `scripts/Run-AzdPreDown.ps1`
- Internal setup/validation: `scripts/Setup-PostDeploy.ps1`, `scripts/Invoke-RunbookValidation.ps1`
- Automation runbook payload script (published into Automation): `scripts/Invoke-MaesterAutomationRunbook.ps1`

## Runtime behavior

- Weekly schedule (Sunday midnight UTC). To run at a different time or frequency, edit the `schedule` resource in `infra/main.bicep` (adjust `startTime`, `frequency`, `interval`, and `advancedSchedule.weekDays`), then re-run `azd provision`.
- Outputs:
  - `archive/maester-report-<timestamp>.html.gz`
  - `latest/latest.html`
- In WebApp mode, latest report is published to Web App `index.html`
- Entra auth via app registration is configured automatically. Existing Microsoft Graph consent and app-role assignments are reused; if they are not already present, the first run may require a **Global Administrator or Privileged Role Administrator**.
- Signed-in deployment user is granted `Storage Blob Data Reader` on the solution storage account
- Blob soft delete is enabled for 1 day, with blob versioning disabled
- Archive uploads are gzip compressed and written directly to Cool tier
- Lifecycle policy moves `archive` blobs to Cold tier after 180 days and deletes after 365 days
- Key resources are tagged and protected with `CanNotDelete` locks by default
- Automation identity uses `Website Contributor` (least privilege for web content publish) on the optional Web App

## Security recommendations

This solution is reasonably secure, but there are additional controls you may choose to implement based on your organization requirements:

- **Storage private networking:** Use Private Endpoint + storage firewall rules to restrict data plane access to approved networks only.
- **Web App private networking:** Use App Service Private Endpoint and access restrictions if your organization requires private-only ingress.
- **Centralized logging:** Send resource logs/metrics to a central Log Analytics workspace (or SIEM) for audit and incident response.
- **Conditional Access:** Apply tenant-wide baseline Conditional Access policies for user sign-in controls (MFA, device/risk posture).

## Reference docs

- Azure Developer CLI overview: https://learn.microsoft.com/azure/developer/azure-developer-cli/
- azd templates: https://learn.microsoft.com/azure/developer/azure-developer-cli/azd-templates
- azd hooks/extensibility: https://learn.microsoft.com/azure/developer/azure-developer-cli/azd-extensibility
- Manage azd environment variables: https://learn.microsoft.com/azure/developer/azure-developer-cli/manage-environment-variables
- App Service custom domain: https://learn.microsoft.com/azure/app-service/app-service-web-tutorial-custom-domain

Ordinary assessments exclude drift before discovery. To qualify an explicitly
approved comparison in a separate job, see the [Approved drift comparison runbook](docs/approved-drift-runbook.md)

## Local template upgrades

From the initialized project's root, run the helper from a separate trusted
Git checkout of the reviewed target release. Both version tags must be
available in that checkout. Use versions that match the installed source and
the approved target. An installation without a verified source tag needs manual
review.

```powershell
../upstream/scripts/Update-Solution.ps1 -Source ../upstream -From v0.1.0 -To v0.1.1
```

Review the proposed changes and release notes before repeating with `-Apply`.
The helper changes local source files and preserves azd environments and their
ownership records under `.azure/`, reports, and GitHub workflows. Review [Upgrade and ownership](docs/upgrade-preservation.md)
before running any deployment or recovery operation.

To prepare release metadata, use a full checkout of the exact approved tag
and confirm that the version in `azure.yaml` matches the tag. Set `NOTES`
to the release and migration guidance. Select `routine`, `permissions`,
`configuration`, `both`, or `review` when uncertain. Review host-specific
settings when selecting the impact, including settings outside the main Bicep
files. Generate the asset for the existing release process.

```powershell
$env:NOTES = '<release and migration guidance>'
python3 scripts/solution_release.py 0.1.1 (git rev-parse HEAD) review > azd-solution-update.json
```

Attach the asset to the approved release for that same tag. The generator
describes only the previous stable tag, when one exists. It does not publish a
release or grant approval for deployment.
