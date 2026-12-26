# Automation assessment evidence

Ordinary jobs use Maester 3.0.0 and Pester 6.3.0. Evidence binds the exact job source and module version. The validator rejects 2.x receipts. Policy assertion failures can still produce reports. Configured mail still uses the Maester sender and existing recipient after the assessment and its report evidence pass validation. A sender error fails the run before host report upload. The runbook makes one sender call per healthy invocation and does not retry it. Graph SDK retries and mailbox delivery are outside this evidence.

If the sender returns an error after submission, delivery may be unknown.
Review the original job and any available delivery evidence before rerunning it.
The assessment receipt and the last-good report do not track prior mail attempts.


## Explicit qualification

After approval for the exact native target and after independently verifying mail is disabled on that target, use:

```powershell
./scripts/Invoke-RunbookValidation.ps1 `
  -SubscriptionId <subId> -TenantId <tenantId> `
  -ResourceGroupName <resourceGroup> -AutomationAccountName <automationAccount> `
  -RequireNoMail -PassThru
```

The runbook rejects configured mail, including the Automation variable fallback, before calling Maester. It does not clear or alter mail configuration. Qualification requires native MT.1068 and MT.1069 to execute exactly once alongside additional built-in coverage. JUnit counts exclude NotRun rows. Raw NUnit3 discovery failures block the receipt. The runbook emits a compact receipt after report publication. It includes the caller correlation ID, runtime and imported versions, verified counts and core outcomes, report and JUnit digests, and publication results. It excludes private reports, recipient addresses, tokens, and raw diagnostics.

The validator checks published runbook metadata and content before submission. After completion it compares the exact job's immutable source snapshot with the reviewed local script and reads the receipt from that same job's output. Source comparison permits BOM removal and CRLF normalization. The two source checks cannot prevent a concurrent publish between preflight and submission. Keep the target frozen during approved qualification.

- [Job Get Output](https://learn.microsoft.com/en-us/rest/api/automation/job/get-output?view=rest-automation-2023-11-01)
- [Job Get Runbook Content](https://learn.microsoft.com/en-us/rest/api/automation/job/get-runbook-content?view=rest-automation-2023-11-01)

Successful qualification returns `NoMailAssessmentHealthAndPublication` and requires both archive and latest publication. Add `-ExpectWebApp` to require a Web App write. `-ExpectExchangeImport` and `-ExpectTeamsImport` require the corresponding locked modules to have imported. These flags do not attest optional workload connectivity. Qualification reports no mail delivery or workload coverage evidence.

Imports-only validation remains separate. Its existing runtime and source checks do not run the assessment. Calling the validator without either mode retains the ordinary job path.

Offline tests mock authentication and external writes. Native provider behavior, report accessibility, effective identity, tenant workload coverage and cleanup require separate qualification.
