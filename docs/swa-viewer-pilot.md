# Azure Automation SWA Standard preparation

Run both offline CLIs and the tests with [Node.js 26 LTS](development.md).
This selects the local and CI tooling only. The frozen SWA API manifest
still declares `22.x` and the separate vendored App Service template specifies
`NODE|22-lts`. Changing either requires a reviewed component update and
host qualification. The offline tests cannot verify managed support for Node.js 26.

The offline preparer uses the six frozen source files from Reference #128 at
`d64d4d66143e1b71866fd312bdd916f6786e4958`. Their exact hashes are in
`viewer/vendor/Azd.MaesterSwaPrototype/source.json`.

`scripts/Prepare-AutomationSwaViewer.cjs` accepts the exact tenant, site ARM ID,
Automation environment and independently reviewed approval SHA-256. It verifies
the canonical source and validates that the approval binds the selected site and
projection before writing a fresh artifact. The generated descriptor contains
the fixed auth policy, callback and HTML artifact inventory. Run the caller
checks with `node --test tests/SwaViewer.test.cjs`.

Native activation depends on preview role-source approval, the exact Standard
site and reader FIC, an isolated publisher credential and serialized publication
control, and validation of role revocation, credential reset, rollback and
cleanup. The selected preview policy and live trial remain tracked by #40.

## Offline lifecycle review

Run `node --test tests/SwaViewer.test.cjs` or the registered
`tests/SwaViewer.Tests.ps1` suite. The registered suite exercises both viewer
selection reads in the actual Automation preprovision hook with offline CLI
tripwires. App Service can proceed on its existing path when selected alone.
Conflicting choices and malformed pilot flags stop before provisioning. SWA
and Caddy each retain their deployment hold when selected on their own.

The source preparation and lifecycle review run independently of Caddy.
The preprovision guard recognizes the Caddy flag so it can enforce exclusive
selection and preserve that hold. The SWA tools do not need the Caddy
component, images, publisher or infrastructure.

The trusted publisher can use `scripts/Review-AutomationSwaLifecycle.cjs`
to validate an approved operation against an exact observation. It accepts
the selected tenant, production site ARM ID and Automation environment, an
independently reviewed SHA-256 for the approval, the approval file and the
before file. Supply an after file to compare an independently collected
readback. Use `-` to omit it when providing the two artifact directories
needed for rollback. The preparer still runs independently.

```text
node scripts/Review-AutomationSwaLifecycle.cjs <tenant> <site-arm-id> <azd-environment> <approval-sha256> <approval.json> <before.json> [<after.json>|-] [<current-artifact> <retained-artifact>]
```

The approval has exactly `schemaVersion` (1.0), `target`, `beforeSha256`
and `action`. Use the same complete target as preparation, including the
distinct sign-in application and reader federated identity client IDs. The
trusted publisher must capture the SHA-256 of exact before bytes and approve
one action independently of the report runner. A changed before observation
requires reconciliation and a new approval. The utility emits only the action,
approval and observation hashes, and a state of `planned-not-executed` or
`supplied-readback-matched`.

Each observation has `schemaVersion` (1.0), the complete `target`,
`siteOwnership`, `authorizationSha256`, `credentialRevision`,
`credentialReadback`, `deployment`, and `readerAssignments`. Ownership is
`created` for proven owned state or `adopted` for existing state. The independent
observer computes `authorizationSha256` over reviewed role-definition,
reader-identity, platform-authentication and exposure configuration. Reader
assignments and publisher revision are separate comparison fields. A
deployment provides `id`, `ownership`, `artifactSha256`, and `generation`.
Each direct `Report.Reader` assignment provides its `id`, `principalId` and
`ownership`. For an absent site, set `siteOwnership` to `absent` and the
authorization, credential revision, credential readback, and deployment to
null. Keep the separate reader assignment inventory available for comparison.
Keep observations, IDs and approvals in the protected publisher evidence store.

| Action type | Offline contract |
| --- | --- |
| `revoke-reader-assignment` | Requires the exact owned `assignmentId`. A matching readback removes only that direct assignment and preserves all other assignments, credential and site state. The packaged callback denies claims without `Report.Reader`, with overage markers, or from another tenant. Measurements of old-session revocation lag remain in #40. |
| `reset-publisher-credential` | Requires an owned site and a separately approved opaque UUID `replacementRevision`. The readback must record the new revision and witnesses `credentialReadback.rejectedRevision` and `credentialReadback.acceptedRevision`. The observer supplies those UUID labels after independent checks of the old and replacement credentials. Never use a token, token prefix, or token hash as a revision. The verified authorization, assignments and active deployment must remain the same. |
| `restore-owned-deployment` | Requires an owned current deployment, `retainedArtifactSha256` and both prepared artifact directories. The retained bundle must be the exact previous generation bound by the current artifact. Both bundles must target the same site and retain identical authorization, callback and configuration bytes. The readback must identify a different acknowledged deployment with the retained digest and generation. |
| `remove-owned-disposable-site` | Requires a proven owned site without an adopted deployment. The supplied readback must show the site, deployment and site credential absent. Separate Entra assignments must be preserved. Adopted sites require their own authorized restoration path. |

The utility performs no Azure or Graph operations. The origin and freshness of
the initial observation and any readback are the responsibility of the trusted
operator. An offline approval and matching supplied readback do not establish
provider-side ownership, token invalidation, deployment, or cleanup.
A native publisher must serialize changes, refresh authoritative state before
acting, and reconcile unknown outcomes before retrying. [Issue #40](https://github.com/nathanmcnulty/azd-maester-azureautomation/issues/40)
tracks approval of the role-source preview, trusted platform callback isolation,
credential rotation, measured audience revocation, live rollback and final
cleanup.
