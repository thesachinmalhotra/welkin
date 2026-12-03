# Key generation and wiring

Welkin uses Cosign keyless signing with GitHub Actions OIDC; Flux verifies the artifact's workflow identity. Runtime credentials are not packaged in the signed artifact. Production operators provision them through their cluster secret manager.

## GitHub Actions credentials

The build and Genus E2E jobs do not require manually configured OpenMeter, Stripe, PostgreSQL, ClickHouse, Kafka, or S3 credentials. The jobs use the automatically provided `GITHUB_TOKEN` with the minimum repository/package permissions required.

Genus E2E creates disposable random credentials inside its fresh Kind cluster for PostgreSQL, ClickHouse, Kafka, OpenMeter test access, and S3Mock. These Secrets and test certificates disappear with the cluster. The only GitHub token passed into Dagger is used to create the read-only GHCR pull Secret consumed by Flux.

Production credentials remain an external secret-manager responsibility. Do not copy E2E-generated credentials into production or add them to the signed artifact.

## Verify artifact signatures

No Cosign keypair is generated. The build job signs the published artifact digest using GitHub Actions OIDC. `clusters/dev/ocirepo.yaml` constrains Flux verification to the `build.yaml` workflow identity on the `main`/`genus` branches and version tags.

The build job exposes the published immutable digest as a job output. Genus E2E injects that exact digest into the `OCIRepository`, supplies the temporary `ghcr-auth` pull Secret, and lets Flux verify the signature before reconciliation. Timoni remains build-time composition; it is not installed or run in the Dagger test toolchain.

## Execution

GitHub Actions is the sole certification authority. Dagger provides the reproducible execution environment and Chainsaw runs Kubernetes E2E scenarios. Local execution is optional for investigation, never a requirement for certification.
