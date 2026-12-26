# Maester 3.0.0 verification

The scheduled runbook, approved custom packages, and approved drift all use the
same hash-verified Maester 3.0.0 runtime with PowerShell 7.6 and Pester 6.3.0.
Compatible rollback uses an exact retained 3.0.0 script and its matching
runtime. Previously approved artifacts and 2.x results cannot qualify a 3.0.0 run.

The ordinary run keeps the broad native test catalog and uses the configured
Azure, Exchange, Security Compliance and Teams connectors. The 16 checks that
require new permissions stay opt-in through `MaesterEnableAdditionalGraphChecks`.
The workflow performs no grants.

- `CIS.M365.5.3.2` and `CIS.M365.5.3.3` exercise `AccessReview.Read.All`.
- `MT.1238` through `MT.1251` exercise `DeviceManagementApps.Read.All`.

MT.1060 and its instances are reserved for approved drift. Optional packs,
preview and long-running tests stay outside the default selection.

The gate checks structured outcomes, required native execution, any raw NUnit3
discovery evidence, and generated report identity before publishing. A failed
policy assertion can be reported. A discovery, comparator, or execution error
cannot qualify as a successful assessment.

Use the repository validation workflow or pass its pinned package cache to the
offline checks, each in a fresh PowerShell 7.6 process.

```powershell
./tests/Invoke-AutomationCustomPackageCompatibility.ps1 -ModulePackageDirectory ./packages
./tests/Invoke-AutomationApprovedDriftCompatibility.ps1 -PackageCache ./packages -MaesterManifest ./Maester/Maester.psd1
./tests/Invoke-AutomationCaddyCompatibility.ps1 -MaesterManifest ./Maester/Maester.psd1
```

The approved jobs use synthetic identities, tenant data and storage. The Caddy
check uses the exact upstream template and requires the host's qualified
projection. The signed image rollout and native Azure runs require their
existing deployment validation.
