# Welkin runtime configuration

`welkin.bundle.cue` is the product definition. Environment-specific, non-secret values are supplied through Timoni's native `--runtime-from-env` mechanism.

For a local build, copy `dev.env.example` to an untracked file and source it before running:

```sh
set -a
. platform/runtime/dev.env
set +a
timoni bundle vet -f platform/welkin.bundle.cue --runtime-from-env
timoni bundle build -f platform/welkin.bundle.cue --runtime-from-env --output-dir /tmp/welkin-render
```

Production credentials are not Timoni runtime values. The release workflow constructs Kubernetes Secrets from CI secrets, encrypts them with the configured SOPS age recipient, and packages only the encrypted Secret documents. Flux decrypts them at reconciliation. The `flux-helm-release` module's native `helmValuesFrom` references keep database credentials out of the rendered HelmRelease objects.

Required CI configuration:

- Repository variable `SOPS_AGE_RECIPIENT`.
- Secrets `OPENMETER_API_KEY`, `STRIPE_API_KEY`, `ARCHIVE_S3_ACCESS_KEY_ID`, `ARCHIVE_S3_SECRET_ACCESS_KEY`, `POSTGRES_USERNAME`, `POSTGRES_PASSWORD`, `POSTGRES_DATABASE`, and `POSTGRES_ADMIN_PASSWORD`.
- The target cluster must receive the matching SOPS age private key as `flux-system/sops-age` before reconciliation.

Never commit a populated runtime env file or plaintext credentials.