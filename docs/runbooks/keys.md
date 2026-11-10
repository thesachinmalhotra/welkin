# Key generation and wiring

Welkin uses two independent trust mechanisms:

- **age/SOPS** encrypts Kubernetes Secret manifests before they enter the OCI artifact.
- **Cosign keyless** signs the artifact with GitHub Actions OIDC; Flux verifies the workflow identity.

## 1. Generate an age keypair

```sh
age-keygen -o keys/age.key
```

Keep `keys/age.key` out of Git. Store the public recipient (`age1...`) as the GitHub repository variable `SOPS_AGE_RECIPIENT`. Store the private key as the GitHub Actions secret `SOPS_AGE_KEY` for disposable T5 clusters, and provision the same private key to production clusters as `flux-system/sops-age` through the cluster's secret-management process.

The build workflow passes the recipient explicitly to `sops --encrypt --age`; no committed `.sops.yaml` recipient placeholder is used.

## 2. CI credentials

The build workflow requires these GitHub Actions secrets:

- `OPENMETER_API_KEY`
- `STRIPE_API_KEY`
- Kubernetes Secret `welkin-archive-s3` data keys `ARCHIVE_ACCESS_KEY_ID` and
  `ARCHIVE_SECRET_ACCESS_KEY` (credentials scoped to the configured archive bucket).
- `POSTGRES_USERNAME`
- `POSTGRES_PASSWORD`
- `POSTGRES_DATABASE`
- `POSTGRES_ADMIN_PASSWORD`

It creates Secret resources, encrypts the multi-document manifest with the public age recipient, and packages only the encrypted document. The database credentials are consumed through the official `flux-helm-release` module's `helmValuesFrom`; they are not embedded in rendered HelmRelease values.

## 3. Verify artifact signatures

No Cosign keypair is generated. GitHub Actions signs the published artifact digest using OIDC. `clusters/dev/ocirepo.yaml` constrains Flux verification to the `build.yaml` workflow identity on the `main`/`genus` branches and version tags.

The artifact is consumed by digest, not a mutable tag. The T5 workflow resolves the digest for the commit tag with Timoni, substitutes it into the OCIRepository, and verifies the signature before Flux extracts the Timoni content layer.
