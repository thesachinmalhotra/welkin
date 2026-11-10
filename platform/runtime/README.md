# Welkin runtime configuration

`welkin.bundle.cue` is the product definition. Environment-specific, non-secret values are supplied through Timoni's native `--runtime-from-env` mechanism.

Helm chart versions, OCI repositories, chart names, and manifest digests are locked in `product.charts`. The build verifies every locked digest against its upstream registry, then uses native Kustomize JSON patches to replace Flux `OCIRepository` semver selectors with immutable digest references. A chart upgrade therefore requires an intentional version-and-digest change in the product definition.

The OCI artifact is deployed and verified by its captured digest. The release identity is the digest emitted by that build; deployments should promote that exact digest rather than rebuilding between environments.

For a local build, copy `dev.env.example` to an untracked file and source it before running:

```sh
set -a
. platform/runtime/dev.env
set +a
timoni bundle vet -f platform/welkin.bundle.cue --runtime-from-env
timoni bundle build -f platform/welkin.bundle.cue --runtime-from-env --output-dir /tmp/welkin-render
```

Production credentials are not Timoni runtime values and are not bundled by Welkin. The operator provisions the `welkin-archive-s3` Kubernetes Secret (or synchronizes it through the cluster's secret-management system) with `ARCHIVE_ACCESS_KEY_ID` and `ARCHIVE_SECRET_ACCESS_KEY`. The same operator-managed boundary applies to database and OpenMeter credentials. The `flux-helm-release` module's native `helmValuesFrom` references keep database credentials out of rendered HelmRelease objects.

Required runtime configuration:

- `ARCHIVE_S3_ENDPOINT`, `ARCHIVE_S3_HOST`, `ARCHIVE_S3_PORT`, `ARCHIVE_S3_BUCKET`,
  `ARCHIVE_S3_REGION` describe the operator-selected
  S3-compatible service. The host/port pair is also the narrow Cilium egress allowlist;
  it must identify the same endpoint as `ARCHIVE_S3_ENDPOINT`.
- Secret `welkin-archive-s3` supplies `ARCHIVE_ACCESS_KEY_ID` and
  `ARCHIVE_SECRET_ACCESS_KEY`. Use credentials scoped to the configured bucket.
- Welkin's current Connect configuration uses path-style addressing for custom S3
  endpoints. If a provider requires virtual-hosted addressing, change the single native
  `force_path_style_urls` setting in `platform/welkin.bundle.cue` and rebuild the artifact.

Production does not deploy or own an object-store server. Operators provision the bucket,
retention/lifecycle policy, access policy, and credentials in their chosen provider.
The dev example targets the separate S3Mock fixture used for local/certification tests.
For a dev cluster, apply `certification-e2e/fixtures/storage.yaml` and create a disposable
`welkin-archive-s3` Secret; the T5 workflow does both automatically. Neither fixture belongs
in the signed product artifact or a production cluster.

Required CI configuration:

- Repository variable `SOPS_AGE_RECIPIENT`.
- Secrets `OPENMETER_API_KEY`, `STRIPE_API_KEY`, `ARCHIVE_ACCESS_KEY_ID`, `ARCHIVE_SECRET_ACCESS_KEY`, `POSTGRES_USERNAME`, `POSTGRES_PASSWORD`, `POSTGRES_DATABASE`, and `POSTGRES_ADMIN_PASSWORD` are operator/secret-manager inputs, not product defaults.
- The target cluster must receive the matching SOPS age private key as `flux-system/sops-age` before reconciliation.

Never commit a populated runtime env file or plaintext credentials.
