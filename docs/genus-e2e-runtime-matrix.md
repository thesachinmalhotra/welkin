# Genus E2E Runtime Matrix

| Component | Version | Role |
| --- | --- | --- |
| Kubernetes / Kind | 1.32.8 | Fresh ephemeral cluster |
| Cilium | 1.17.16 | CNI, policy enforcement, Hubble Relay |
| Flux | 2.7.5 | OCI source and staged reconciliation |
| Timoni | 0.34.0 | Artifact resolution and signature verification |
| Strimzi | 0.45.2 | Kafka operator and KafkaUsers |
| Kafka | 3.9.2 | Canonical event log |
| CloudNativePG chart | 0.29.2 | Disposable PostgreSQL fixture |
| Altinity ClickHouse chart | 0.3.13 | Disposable ClickHouse fixture |
| S3Mock | 5.2.3 | Test-only outage injection |

## Provisioning order

1. Kind starts without a CNI or kube-proxy.
2. Cilium is installed; Flux starts only after node networking is ready.
3. Flux verifies and reconciles the signed Welkin OCI artifact by digest.
4. CNPG and Altinity operators plus disposable database fixtures become Ready.
5. Strimzi reconciles Kafka, topic, and KafkaUsers; the infra Kustomization must be Ready.
6. Test Secrets and the OpenMeter CA values ConfigMap are created in their owning namespaces.
7. S3Mock and its test-only policy are applied.
8. Flux reconciles OpenMeter, Collector, Economic, and Archive. Runtime assertions begin only after all workloads are Ready.

## Ownership

CNPG owns PostgreSQL; Altinity owns ClickHouse; Strimzi owns Kafka; OpenMeter owns economic semantics; Redpanda Connect owns Collector, Economic transport, and Archive; Flux owns reconciliation; Timoni owns composition. S3Mock is test-only.
