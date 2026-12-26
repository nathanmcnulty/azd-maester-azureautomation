# Drift isolation

The ordinary assessment excludes native MT.1060 and its instances. It clears
the process drift setting during the run and restores its prior value afterward.
An inherited value cannot enable drift in the scheduled runbook.

The separate [approved drift runbook](approved-drift-runbook.md) uses the
Maester 3.0.0 native comparator with a schema 2.0 approval and matching baseline
and current manifests. It checks the exact Automation job and target, claims
the run once, validates and stages the data privately, and accounts for all four
native results per case. It removes input bytes before publishing the native
report and completion receipt to the bound private destination. The scheduled
latest report, Web App, and mail paths remain independent.
