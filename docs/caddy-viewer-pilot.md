# Azure Automation Caddy viewer pilot

The Automation source candidate adopts the immutable Reference 0.2.2 source at
`b7c8e448022b86f6dc85376e4e2b03a57f3dfcb2`. The component lock records the
14 managed file hashes. The installed baseline uses Maester 2.2.0 and requires
a worker image with that version's qualified report template. The source recipe defaults to the Maester 2.2.0 pairing. Reference #213 verified both the default 2.2.0 build and an explicit 2.3.0 build. The signed image pair remains an activation requirement.

The normal preprovision hook rejects overlapping App Service, Caddy, and SWA
choices before Azure operations. Caddy and SWA fail closed pending activation.
The source candidate contains two staged infrastructure entrypoints for
Reference #129 review. The foundation uses the selected storage account and
verifies that Shared Key and public blob access are disabled, then adds the
private projection container and separate container-scoped reader identity. It creates the app without ingress. The auth stage binds the exact
environment app and calls the pinned fixed auth module, which refuses activation
of auth on an app that already has ingress.

Activation requires a reviewed signed worker and Caddy image pair, digest-bound
SBOM and provenance, a separately approved tenant/client/group and secret
custody, and a verified auth readback before ingress.

The standalone `Publish-AutomationCaddyProjection.ps1` entrypoint expects the
existing AzureCloud managed-identity session and approved account resource ID
bound to a subscription, resource group, and Automation environment. It reads
back the Enabled subscription and the exact storage account and private
`viewer-projection` container before using the pinned conditional publisher.
The existing Automation identity has Blob Data Contributor at the report
storage account scope. The entrypoint uses only the bound projection container
and requires the effective ARM reads for those checks. That application
restriction does not narrow the existing Azure role assignment. The preserved
scheduled publisher still needs native activation and rollout review. Native
audience access, publication, rollback and owned teardown remain in #39.
