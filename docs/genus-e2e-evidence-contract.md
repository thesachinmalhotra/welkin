# Genus E2E Evidence Contract

Genus E2E is the single strict Actions integration gate for the signed Welkin artifact on the `genus` branch. A green run verifies the exact signed artifact by digest, reconciles it through Flux, and passes the runtime assertions on a fresh Kind cluster.

## Required PASS evidence

1. Cilium and Flux are ready on a fresh Kubernetes 1.32.8 Kind cluster.
2. The triggering commit's signed OCI artifact is verified and reconciled by immutable digest.
3. CloudNativePG provisions `openmeter`; OpenMeter consumes the generated `postgres-app/uri`.
4. Altinity ClickHouse provisions `openmeter`, authenticates the `welkin` user from a Secret, and serves TLS on native port 9440.
5. OpenMeter trusts both the Strimzi Kafka CA and test ClickHouse CA. Database and Kafka credentials are Kubernetes Secrets, not GitHub repository secrets.
6. Strimzi Kafka, the canonical topic, and all KafkaUsers are Ready before apps reconcile.
7. Collector, OpenMeter, Economic, and Archive workloads are Ready.
8. Five baseline events receive HTTP 204 and their exact IDs appear in Kafka, OpenMeter, and Parquet. Archive lag is zero.
9. OpenMeter is denied S3Mock:9090 and Kafka TLS:9093. Hubble records both DROPPED flows. OpenMeter has no ClusterRoleBinding.
10. S3Mock is scaled to zero and EndpointSlices are empty before stress events are submitted.
11. Eighty unique events are submitted at concurrency eight. Every request receives HTTP 204; all IDs reach Kafka and OpenMeter while Archive is unable to write; lag reaches at least eighty.
12. After storage recovery, every event ID is present in Parquet and Archive lag returns to zero.
13. The evidence artifact records commit, IDs, load, timestamps, lag values, and every required check.

Any missing observation, timeout, failed probe, unavailable Hubble evidence, or partial event set fails the job. There is no optional or unverified success state.

## Pinned test environment

| Component | Version |
| --- | --- |
| Kubernetes / Kind node | 1.32.8 |
| Cilium | 1.17.16 |
| Flux | 2.7.5 |
| Strimzi | 0.45.2 |
| Kafka | 3.9.2 |
| CloudNativePG chart | 0.29.2 |
| Altinity ClickHouse chart | 0.3.13 |
| S3Mock | 5.2.3 |

## Scope and limits

CNPG, Altinity, their database instances, and S3Mock are disposable test fixtures; they are not part of the signed product artifact. PostgreSQL, ClickHouse, and object storage remain externally managed dependencies.

The 80-event burst is a bounded failure/backpressure test, not a production throughput benchmark. It does not certify a real cloud provider's SLA, long-term Kafka disk durability, multi-day retention, or production capacity planning.
