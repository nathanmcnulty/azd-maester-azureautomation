# Azure Automation Caddy viewer pilot

The Automation source candidate adopts the immutable Reference 0.2.0 source at
`551bacfbf5a198f21f4e15bd77c5ebe277cc3bee`. The component lock records the
14 managed file hashes. The installed baseline uses Maester 2.2.0 and requires
a worker image with that version's qualified report template.

The normal preprovision hook rejects overlapping App Service, Caddy, and SWA
choices before Azure operations. Caddy and SWA fail closed pending activation.
The source candidate contains two staged infrastructure entrypoints for
Reference #129 review. The foundation uses the selected storage account and
adds the private projection container and separate container-scoped reader
identity. It creates the app without ingress. The auth stage binds the exact
environment app and calls the pinned fixed auth module, which refuses activation
of auth on an app that already has ingress.

Activation requires a reviewed signed worker and Caddy image pair, digest-bound
SBOM and provenance, a separately approved tenant/client/group and secret
custody, the Automation publisher binding for the canonical conditional
projection protocol, and a verified auth readback before ingress. Native
audience access, publication, rollback and owned teardown remain in #39.
