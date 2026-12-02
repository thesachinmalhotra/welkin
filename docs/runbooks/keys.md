# Key generation and wiring

Welkin uses Cosign keyless signing with GitHub Actions OIDC; Flux verifies the artifact's workflow identity. Runtime credentials are not packaged in the signed artifact. Operators provision the required Kubernetes Secrets through their cluster secret manager; T5 creates disposable equivalents from GitHub Actions secrets.

## CI credentials

The build workflow requires these GitHub Actions secrets:

- `OPENMETER_API_KEY`
- `STRIPE_API_KEY`
- Kubernetes Secret `welkin-archive-s3` data keys `ARCHIVE_ACCESS_KEY_ID` and
  `ARCHIVE_SECRET_ACCESS_KEY` (credentials scoped to the configured archive bucket).
- `POSTGRES_USERNAME`
- `POSTGRES_PASSWORD`
- `POSTGRES_DATABASE`
- `POSTGRES_ADMIN_PASSWORD`

Runtime Secrets are provisioned out-of-band and are not included in the OCI artifact or HelmRelease values.

## Verify artifact signatures

No Cosign keypair is generated. GitHub Actions signs the published artifact digest using OIDC. `clusters/dev/ocirepo.yaml` constrains Flux verification to the `build.yaml` workflow identity on the `main`/`genus` branches and version tags.

The artifact is consumed by digest, not a mutable tag. The T5 workflow resolves the digest for the commit tag with Timoni, substitutes it into the OCIRepository, and verifies the signature before Flux extracts the Timoni content layer.
