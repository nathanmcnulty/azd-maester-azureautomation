# Azure Automation Caddy viewer pilot

The Automation source candidate adopts the immutable Reference 0.2.2 source at
`b7c8e448022b86f6dc85376e4e2b03a57f3dfcb2`. The component lock records the
14 managed file hashes. The installed baseline uses Maester 2.2.0 and requires
a worker image with that version's qualified report template. The source recipe defaults to the Maester 2.2.0 pairing. Reference #213 verified both the default 2.2.0 build and an explicit 2.3.0 build. The signed image pair remains an activation requirement.

The normal preprovision hook rejects overlapping App Service, Caddy, and SWA
choices before Azure operations. Caddy and SWA fail closed pending activation.
The source candidate contains two staged infrastructure entrypoints for
Reference #129 review. The foundation uses the selected storage account and
verifies the approved system-assigned publisher principal and its literal, unencrypted `StorageAccountName` binding, as well as disabled Shared Key and public blob access. It then adds the
private projection container and separate container-scoped reader identity. It creates the app without ingress. The auth stage binds the exact
environment app and calls the pinned fixed auth module, which refuses activation
of auth on an app that already has ingress.

Activation requires a reviewed signed worker and Caddy image pair, digest-bound
SBOM and provenance, a separately approved tenant/client/group and secret
custody, and a verified auth readback before ingress.

Supply the approved system-assigned principal ID as `expectedPublisherPrincipalId`
to the foundation and as `-ExpectedPublisherPrincipalId` to
`Publish-AutomationCaddyProjection.ps1`. The entrypoint uses the existing
AzureCloud managed-identity session and binds both ARM and Storage tokens to the
selected tenant, principal and service. It verifies the `aa-<environment>`
account, literal `StorageAccountName`, Enabled subscription, private keyless
storage and exact `viewer-projection` container. It repeats the ARM checks before
each Blob write and before returning the publisher receipt. If binding changes,
the invocation stops. Earlier successful writes can remain, so reconcile them
before retrying a failed invocation.
The existing Automation identity has Blob Data Contributor at the report
storage account scope. The entrypoint uses only the bound projection container
and requires the effective ARM reads for those checks. That application
restriction does not narrow the existing Azure role assignment. The preserved
scheduled publisher still needs native activation and rollout review. Native
audience access, publication, rollback and owned teardown remain in #39.
