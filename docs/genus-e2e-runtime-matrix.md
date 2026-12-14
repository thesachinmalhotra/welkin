# Genus E2E Runtime Matrix

## Execution and test engines

| Component | Version | Role |
| --- | --- | --- |
| GitHub Actions | Hosted `ubuntu-24.04` | Sole certification runner |
| Dagger | 0.21.12 | Reproducible containerized execution, toolchain, cache and execution logs |
| Dagger Go SDK | 0.21.12 | Thin pipeline entry point |
| Go | 1.26.8 | Runs the Dagger SDK program and builds Chainsaw |
| Chainsaw | 0.2.15 | Ordered Kubernetes scenarios, native assertions, timeouts and JUnit |
| actionlint | 1.7.12 | GitHub Actions workflow validation in Dagger and before artifact publication |
| ShellCheck | Debian Bookworm package | Shell-script static analysis inside Dagger |
| DuckDB | 1.4.3 | SQL-based Parquet schema, payload, timestamp, and event-ID verification |
| Kind | Kubernetes 1.32.8 | Disposable cluster on the GitHub-hosted runner |
| Kind GitHub Action | 1.14.0 | Creates the pinned Kind node image and exports the kubeconfig |
| kubectl | 1.32.8 | Kubernetes CLI inside the Dagger toolchain |
| Helm | 3.21.4 | Upstream chart installation inside the Dagger toolchain |
| Flux CLI | 2.8.0 | Upstream reconciliation operations inside the Dagger toolchain |
| Timoni | 0.34.0 | Build-time artifact composition only; E2E receives the signed build digest |

The Dagger toolchain image is pinned by digest. Chainsaw is installed from its pinned upstream Go module version. kubectl, Helm, and Flux binaries are checksum-verified. The Kind kubeconfig is minified and rewritten in memory to the Dagger host-service alias while preserving its CA and client credentials, then mounted as a Dagger secret. kubectl, Helm, Flux, and Chainsaw use that same route. Kind is not nested inside Dagger and no local machine is required.

## Cluster and application components

| Component | Version | Role |
| --- | --- | --- |
| Kubernetes / Kind node | 1.32.8 | Fresh ephemeral cluster; node image pinned by digest |
| Cilium | 1.17.16 | CNI, policy enforcement, Hubble Relay |
| Flux | 2.8.0 | OCI source and staged reconciliation |

Flux is pinned to 2.8.0 because its source-controller v1.8.0 supports Cosign v3 OCI bundles. The previous 2.7.5/source-controller v1.7.4 verifier only used Cosign v2 image-signature lookup and reported `no signatures found` for the keyless artifact published by Timoni.
| Strimzi | 0.45.2 | Kafka operator and KafkaUsers |
| Kafka | 3.9.2 | Canonical event log |
| CloudNativePG chart | 0.29.2 | Disposable PostgreSQL fixture |
| Altinity ClickHouse chart | 0.3.13 | Disposable ClickHouse fixture |
| S3Mock | 5.2.3 | Test-only S3 endpoint and outage injection; amd64 digest pinned |
| BusyBox | 1.36.1 | Test-only network probe; image digest pinned |

Kafka probe and database client jobs use the image digest observed on the corresponding broker/server workload, rather than independently selecting a floating image tag. The suite records all observed container image IDs.

## Provisioning and test order

1. GitHub Actions creates a fresh Kind cluster with no CNI or kube-proxy.
2. Dagger builds the pinned test-tool container and lints Chainsaw configuration and test definitions.
3. Chainsaw runs the bootstrap scenario: Cilium, Flux, GHCR read credentials, runtime config, and the signed OCIRepository pinned to the build job's digest.
4. Chainsaw asserts Cilium, OCIRepository, and foundation Kustomization readiness.
5. The dependency scenario provisions CNPG, ClickHouse, and S3Mock. Database client jobs execute authenticated PostgreSQL and verified-TLS ClickHouse queries from the OpenMeter network identity.
6. Chainsaw asserts CNPG readiness and S3Mock availability.
7. Chainsaw asserts Flux infrastructure, Kafka, topic, and application KafkaUsers. The runtime setup script creates a dedicated read-only Kafka probe user, CA ConfigMap, and namespace-local runtime Secret.
8. Chainsaw asserts the probe user, application Kustomization, and application Deployments.
9. The data-plane scenario checks event payload integrity, invalid-event rejection, the configured economic meter before and during the storage outage, Kafka offsets, Parquet integrity, Hubble policy drops, and S3 outage/recovery.
10. Dagger exports Chainsaw JUnit, execution logs, certification JSON, event payloads, partition offsets, image IDs, Parquet inspection, Hubble flows, and partial evidence on failure. GitHub Actions uploads the evidence bundle.

## Ownership boundaries

- GitHub Actions owns triggers, permissions, hosted runner lifecycle, and artifact publication.
- Dagger owns the reproducible test toolchain and execution environment; it does not recreate Kubernetes or replace Flux.
- Chainsaw owns test ordering, Kubernetes resource assertions, operation timeouts, and JUnit reporting.
- Kind owns the disposable Kubernetes cluster.
- Cilium/Hubble own network enforcement and flow evidence.
- Flux owns artifact reconciliation.
- CNPG owns PostgreSQL; Altinity owns ClickHouse; Strimzi owns Kafka.
- OpenMeter owns meter semantics; Redpanda Connect owns Collector, Economic transport, and Archive.
- Focused scripts use upstream Kafka, OpenMeter, AWS/S3, DuckDB, kubectl, and Hubble clients only for checks those tools naturally own.
- Timoni owns product artifact composition at build time; it is not installed in the E2E toolchain.

S3Mock, generated certificates, runtime Secrets, test KafkaUser, and database instances are disposable test fixtures and are not part of the signed product artifact.
