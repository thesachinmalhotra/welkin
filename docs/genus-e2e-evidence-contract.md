# Genus E2E Evidence Contract

Genus E2E is the single strict GitHub Actions integration gate for the signed Welkin artifact on the `genus` branch. A green run means the exact artifact digest produced by the build job was verified by Flux, reconciled on a fresh Kind cluster, and passed the runtime and data-plane assertions below.

## Execution ownership

- GitHub Actions is the only certification authority; local execution is not required.
- Dagger 0.21.12 supplies the pinned, containerized execution environment, toolchain, cache boundaries, and execution trace.
- Chainsaw 0.2.15 owns ordered Kubernetes test scenarios, native resource assertions, timeouts, failure semantics, and JUnit reporting.
- Kind runs on the GitHub-hosted runner. Dagger reaches its API server through a host-service binding; Kind is not nested inside Dagger.
- Small shell/Python probes remain only where Kubernetes assertions are insufficient: Kafka messages/offsets, HTTP events, Hubble flows, meter queries, and Parquet/S3 inspection.

## Required PASS evidence

1. A fresh Kubernetes 1.32.8 Kind cluster starts successfully. Cilium and Flux become ready.
2. The build job's immutable OCI digest is passed to E2E. Flux verifies the artifact signature and reconciles that exact digest.
3. CloudNativePG provisions `openmeter`; a client using the generated `postgres-app/uri`, from the OpenMeter Cilium identity, executes `SELECT 1` through the PostgreSQL service.
4. Altinity ClickHouse provisions `openmeter`; a client using the actual server image digest, `welkin` credentials, and the generated CA executes `SELECT 1` over verified native TLS on port 9440 from the OpenMeter Cilium identity.
5. OpenMeter receives the Strimzi Kafka CA and ClickHouse CA. Runtime database and Kafka credentials are Kubernetes Secrets, not GitHub application secrets.
6. Strimzi Kafka, the canonical topic, and all application KafkaUsers report `Ready=True` before application reconciliation. The topic has 12 partitions, replication factor 3, and all replicas in ISR. The probe uses a separate read-only KafkaUser and unique consumer groups; it cannot commit offsets to Archive's consumer group.
7. Collector, OpenMeter, Economic, and Archive deployments have available replicas.
8. Five baseline events and two deterministic `kube-pod-exec-time` events receive HTTP 204. Their CloudEvent fields and data survive into Kafka, OpenMeter, and Parquet.
9. The configured `kubernetes_pod_exec_time` SUM meter groups the two baseline meter events by `pod_namespace` and `pod_name` and returns exactly `4.0` for `genus-e2e/meter-probe`.
10. A CloudEvent missing the required `subject` is rejected with HTTP 400 and its ID is absent from Kafka, OpenMeter, and Parquet.
11. OpenMeter egress to S3Mock:9090 and Kafka TLS:9093 is denied. Hubble evidence must correlate the exact probe pod, backend IP, destination port, `DROPPED` verdict, and `POLICY_DENIED` reason. OpenMeter has no ClusterRoleBinding.
12. S3Mock is scaled to zero and its EndpointSlices become empty before stress events are submitted.
13. Eighty unique stress events are submitted at concurrency eight, plus one deterministic meter event while storage remains unavailable. Every request receives HTTP 204; all IDs reach Kafka and OpenMeter, and the meter sum advances from `4.0` to `7.0` while Archive accumulates at least 81 records of lag. This proves the Economic consumer continues independently of Archive backpressure.
14. During the S3 outage, the Archive pod remains Ready and does not restart. Its pod status, restart count, logs, and per-partition Kafka lag are retained as evidence.
15. After storage recovery, all 88 valid events appear in readable Parquet objects with the expected schema and payload fields; corrupt objects fail the test. Duplicate rows are recorded, not misrepresented as exactly-once delivery. Archive lag returns to zero without an unexpected pod restart.
16. The evidence bundle records the commit, artifact reference and digest, observed image digests, component versions, event IDs and payloads, meter query, per-partition offsets, Hubble flows, outage/recovery timeline, Archive health, and every actual assertion.

Any missing observation, timeout, failed probe, unavailable Hubble evidence, partial event set, unreadable Parquet object, or unverified condition fails the job. There is no optional or unverified success state. Failed runs retain partial evidence, Chainsaw JUnit, Dagger logs/traces, and cluster diagnostics.

## Pinned test environment

| Component | Version / identity |
| --- | --- |
| Kubernetes / Kind node | 1.32.8, node image pinned by digest |
| Kind GitHub Action | 1.14.0 |
| Cilium | 1.19.12 |
| Flux | 2.8.0 |
| Dagger | 0.21.12 |
| Chainsaw | 0.2.15 |
| actionlint | 1.7.12 |
| ShellCheck | Debian Bookworm package; observed version recorded in `tool-versions.json` |
| Go | 1.26.12 |
| CUE | 0.18.1 |
| Timoni | 0.38.0 |
| Kyverno CLI / chart | 1.20.0 / 3.10.0 |
| kubectl | 1.32.8 |
| Helm | 3.22.2 |
| OpenMeter / Collector chart | 1.0.0-beta.241 |
| Strimzi | 0.45.2 |
| Kafka | 3.9.2 |
| CloudNativePG chart | 0.29.2 |
| Altinity ClickHouse chart | 0.3.13 |
| S3Mock | 5.2.3, amd64 image digest pinned |
| BusyBox network probe | 1.36.1, multi-platform image digest pinned |
| DuckDB | 1.4.3 |

The Kafka probe, PostgreSQL client job, and ClickHouse client job use the exact image digest observed on their corresponding server workload. Runtime image IDs are included in the evidence bundle.

## Scope and limits

CNPG, Altinity, their database instances, and S3Mock are disposable test fixtures; they are not part of the signed product artifact. PostgreSQL, ClickHouse, Kafka, and object storage remain externally managed dependencies in production.

The 80-event burst is a bounded failure/backpressure test, not a production throughput benchmark. It does not certify a real cloud provider's SLA, long-term Kafka disk durability, multi-day retention, or production capacity planning. At-least-once delivery permits duplicate archive rows; this suite measures and reports them rather than claiming exactly-once semantics.
