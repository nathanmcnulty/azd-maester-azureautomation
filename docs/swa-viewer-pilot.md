# Azure Automation SWA Standard preparation

The offline preparer uses the six frozen source files from Reference #128 at
`d64d4d66143e1b71866fd312bdd916f6786e4958`. Their exact hashes are in
`viewer/vendor/Azd.MaesterSwaPrototype/source.json`.

`scripts/Prepare-AutomationSwaViewer.cjs` accepts the exact tenant, site ARM ID,
Automation environment and independently reviewed approval SHA-256. It verifies
the canonical source and validates that the approval binds the selected site and
projection before writing a fresh artifact. The generated descriptor contains
the fixed auth policy, callback and HTML artifact inventory. Run the caller
checks with `node tests/SwaViewer.test.cjs`.

Native activation depends on preview role-source approval, the exact Standard
site and reader FIC, an isolated publisher credential and serialized publication
control, and validation of role revocation, credential reset, rollback and
cleanup. The selected preview policy and live trial remain tracked by #40.
