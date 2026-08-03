# google-cloud-secret-manager-swift

A minimal GCP Secret Manager client for Swift on Server: `accessSecretVersion` over the
[v1 REST API](https://docs.cloud.google.com/secret-manager/docs/reference/rest), authenticated via
[`GoogleCloudAuth`](https://github.com/ShopraAI/google-cloud-auth-swift).

Built for the multi-tenant impersonation model: inject a `ServiceAccountImpersonationProvider` and
the secret is read **as the impersonated service account**, so per-tenant scoping is enforced by a
`roles/secretmanager.secretAccessor` grant on the individual secret — no standing host access.

## Usage

```swift
import GoogleCloudAuth
import GoogleCloudSecretManager

let provider = ServiceAccountImpersonationProvider(
    sourceProvider: DefaultProvider.shared,
    targetServiceAccount: "data-ingestion-worker@tenant-project.iam.gserviceaccount.com")

let client = SecretManagerClient(authorizationProvider: provider)
let payload = try await client.accessSecretVersion(
    "projects/tenant-project/secrets/vip-ftps-credentials/versions/latest")
```

Notes:

- Secret Manager has no service-specific OAuth scope; the client requests
  `https://www.googleapis.com/auth/cloud-platform`.
- Build one client per call (like the sibling Storage/BigQuery clients) so identity is never
  process-global; the client shuts its HTTP client and authorization down on deinit.
- Errors: `RemoteError` (Google error envelope, e.g. 403 when the identity lacks
  `secretAccessor`), `UnparsableRemoteError`, and `PayloadError` (payload not valid base64 —
  carries the resource name only, never content).

## API surface & versioning

Deliberately thin: only `accessSecretVersion` is implemented, pinned to the GA `v1` API (stable
since 2020; Google introduces breaking changes only via a new major API version). If the surface
grows (`create`, `addVersion`, `setIamPolicy`, …), extend from the
[discovery document](https://secretmanager.googleapis.com/$discovery/rest?version=v1) or move to
generated gRPC from the `googleapis` protos.
