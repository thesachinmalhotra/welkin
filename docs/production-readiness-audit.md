# Welkin Production-Readiness Audit — Stages 1–3

Audit baseline: remote `genus` branch at `d810c4dcd55cef99a9fca55df31ac948df5478db` (2026-12-02). The findings below are the durable record of the three read-only audit stages. Genus E2E implementation is tracked separately in `docs/genus-e2e-evidence-contract.md`.

## Executive finding

Welkin's composition model is sound: Timoni composes upstream components, Flux reconciles an immutable signed OCI artifact, Strimzi owns Kafka, Redpanda Connect owns event transport and archival, and OpenMeter owns economic semantics. The primary readiness gap was not missing infrastructure; it was incomplete dependency contracts, mismatched workflow generations, and a test workflow that failed before reconciliation.

A passing Genus E2E run is intended to prove the tested deployment and outage/recovery path. It does not erase the separate production durability and external-provider questions listed below.

## Stage 1 — Repository and runtime understanding

### GitNexus and repository state

- GitNexus CLI 1.6.12, Node 24.16.0.
- The local checkout/index was at `389c218`; remote `genus` was two commits ahead at `d810c4d`.
- The local index contained 78 File nodes, 31 Folder nodes, 131 Section nodes, five Function symbols, and no execution-flow processes.
- FTS and VECTOR extensions were unavailable, so query search degraded. Cypher graph inspection remained usable.
- No index repair, reindex, or local checkout mutation was performed during the audit.
- Local untracked `platform/export-values.tmp.sh` was left untouched.

### CI evidence at the audit baseline

- Build run #5 (`46851659652`) rendered the Timoni instances, verified pinned chart digests, and assembled the Flux artifact, then failed the static network/dependency audit because OpenMeter PostgreSQL URL wiring was empty. Artifact publication/signing was skipped.
- T5 run #15 (`46826063048`) bootstrapped Kind, Cilium, and Flux, then failed credential preflight because `OPENMETER_API_KEY` was absent. It did not apply the OCIRepository or start Flux reconciliation.
- Therefore neither run certified application connectivity or end-to-end behavior.

### Stage 1 defects

- OpenMeter `postgres.url` was empty. Runtime host/port values were not sufficient because the chart mounts `config.yaml`; the pod needed an actual supported environment override or rendered configuration.
- OpenMeter ClickHouse config expected TLS while the Altinity default native listener was plaintext on 9000.
- ClickHouse password and OpenMeter Kafka SCRAM password provisioning were incomplete.
- Cilium FQDN policies were being used for in-cluster Kubernetes Services; FQDN identity is not the correct policy mechanism for ClusterIP backends.
- Static network audit and `t5-preflight.sh` described different architecture generations.
- Kafka and ZooKeeper storage were ephemeral, and topic retention was seven days.
- S3Mock was correctly identified as a disposable test fixture, not a production object-storage endpoint.

## Stage 2 — Ownership and dependency contracts

### Ownership boundary

| Component | Lifecycle owner | Welkin responsibility |
| --- | --- | --- |
| PostgreSQL | External operator/provider | Consume endpoint and credentials |
| ClickHouse | External operator/provider | Consume endpoint and credentials |
| Object storage | External provider | Configure S3-compatible access |
| Kafka | Strimzi composed by Welkin | Cluster, topics, listeners, ACLs |
| Collector | Redpanda Connect | Canonical ingress |
| Economic | OpenMeter | Economic semantics |
| Archive | Redpanda Connect | Kafka to Parquet |
| Reconciliation | Flux | Reconcile immutable artifact |
| Composition | Timoni | Produce release artifact |

### PostgreSQL contract

- CNPG chart observed: 0.29.2; app version 1.30.2.
- Cluster name: `postgres`; namespace: `openmeter-system`.
- Database/owner: `openmeter`.
- Read-write Service: `postgres-rw`, port 5432.
- Generated application Secret: `postgres-app`; connection string key: `uri`.
- CNPG generates the `<cluster>-rw` Service and `<cluster>-app` Secret.
- The old PostgreSQL ingress selector targeted `app.kubernetes.io/name: postgresql`, not CNPG's `cnpg.io/cluster: postgres` identity.

### ClickHouse contract

- Altinity chart: `altinity/clickhouse` version 0.3.13; operator dependency 0.27.2.
- Release/CHI: `clickhouse`; namespace: `openmeter-system`.
- Default Service: `clickhouse-service`.
- Default native port: 9000; secure native port must be explicitly configured as 9440 and exposed.
- Database: `openmeter`; application user: `welkin`.
- Application password Secret: `welkin-clickhouse-auth`, key `password`.
- The chart supports named users with `password_secret_name` and Secret-backed configuration files.

### Kafka contract

- Strimzi 0.45.2; Kafka 3.9.2.
- TLS listener: 9093; SASL/SCRAM-SHA-512 over TLS listener: 9094.
- OpenMeter SCRAM user: `openmeter-kafka`.
- KafkaUser source Secret must exist in `welkin-system`; Kubernetes Secrets cannot be referenced cross-namespace by a pod in `openmeter-system`.
- OpenMeter needs its own namespaced runtime Secret carrying the same generated password.
- Strimzi-generated Kafka CA must be trusted by OpenMeter for SASL_SSL.
- Kafka and ZooKeeper ephemeral storage is acceptable for disposable certification only, not production durability.

### Object storage and Cilium

- T5 uses S3Mock at `s3mock.welkin-system.svc.cluster.local:9090`, bucket `welkin-archive`, region `us-east-1`, Secret `welkin-archive-s3`.
- Production object storage remains external and S3-compatible.
- Use Cilium `toServices` or endpoint identity for in-cluster dependencies; use `toFQDNs` for external hostnames.
- The production topology of managed PostgreSQL/ClickHouse endpoints still needs to be stated explicitly if it is not fronted by Kubernetes Services.

## Stage 3 — Root causes and failure semantics

### OpenMeter configuration

At the time of the original audit, pinned OpenMeter `1.0.0-beta.236` used Viper with `AutomaticEnv()` and a dot/underscore environment key replacer. Environment overrides are supported even though the chart mounts `/etc/openmeter/config.yaml`.

The 2026-12-19 artifact refresh advances OpenMeter and the Collector to `1.0.0-beta.241`. That chart now installs custom CA roots through its native `prepare-ca-bundle` init container and mounts the resulting trust bundle into the application containers. Genus preflight renders this path explicitly. This is a clean-install target; existing persistent OpenMeter deployments must follow the upstream staged upgrade sequence documented in `genus-e2e-runtime-matrix.md`.

This means no custom configuration controller is required:
- `POSTGRES_URL` can override `postgres.url` using CNPG's generated `postgres-app/uri`.
- `AGGREGATION_CLICKHOUSE_PASSWORD` can supply the ClickHouse password.
- `INGEST_KAFKA_SASL_PASSWORD`, `SINK_KAFKA_SASL_PASSWORD`, `BALANCEWORKER_KAFKA_SASL_PASSWORD`, `NOTIFICATION_CONSUMER_KAFKA_SASL_PASSWORD`, and `BILLING_WORKER_KAFKA_SASL_PASSWORD` can supply each OpenMeter Kafka client.
- The existing OpenMeter post-renderer injects the namespaced `welkin-openmeter-runtime` Secret into app Deployments/CronJobs.

Flux HelmRelease `valuesFrom` is also available for native chart-value injection. Welkin already has a `helmValuesFrom` contract for `welkin-openmeter-ca-values`; Genus E2E supplies that ConfigMap with the generated Kafka and ClickHouse trust roots.

### T5 workflow root cause

The old workflow required manually configured GitHub secrets and failed before Flux reconciliation. It also did not install/provision the CNPG and Altinity fixtures expected by the static audit. The static audit and runtime workflow were not testing the same architecture.

Genus E2E is a job inside the build workflow, gated on successful publication and verification of the signed artifact. Keeping it in the same workflow makes the pass/fail dependency explicit and avoids a second workflow trigger. It provisions disposable upstream fixtures, waits for infra reconciliation, creates namespaced test credentials, and only then reconciles apps.

### Cilium root cause

The old policy used FQDN selectors for in-cluster Service destinations and stale PostgreSQL pod labels. The corrected dependency model includes:
- Service identity for `postgres-rw` and `clickhouse-service`.
- CNPG pod identity for PostgreSQL ingress.
- ClickHouse secure native port 9440.
- FQDN rules retained for external managed database endpoints.

### Delivery semantics

- Collector's synchronous response path is designed to return success only after Kafka output acknowledgement.
- Economic and Archive are independent Kafka consumer groups.
- Redpanda Connect's Kafka input commits offsets after downstream output acknowledgement, providing at-least-once delivery with retries/backpressure, not exactly-once processing.
- Archive object keys include timestamp/random identity; ambiguous successful writes followed by lost acknowledgements can create duplicate objects on retry.
- Kafka retention and persistent storage bound the actual recovery guarantee. Ephemeral T5 storage is not a production durability claim.

## Genus E2E acceptance contract

The single Actions gate must:
1. Verify and reconcile the exact signed artifact by digest.
2. Provision CNPG and Altinity database fixtures from pinned upstream charts.
3. Provision Strimzi credentials, trust roots, S3Mock, and app runtime Secrets without manually configured GitHub application secrets.
4. Prove five baseline event IDs across Kafka, OpenMeter, and Parquet with zero Archive lag.
5. Prove OpenMeter egress to S3Mock:9090 and Kafka TLS:9093 is denied and observed as DROPPED by Hubble.
6. Remove S3Mock endpoints before submitting an 80-event burst at concurrency eight.
7. Prove all burst events are accepted by Collector, visible in Kafka and OpenMeter, and held behind non-zero Archive consumer lag.
8. Restore storage, prove every event ID appears in Parquet, and prove Archive lag returns to zero.
9. Fail on every missing assertion; no skip/unverified result can be green.

## Outstanding production questions (not hidden by a green test)

- Configure persistent Kafka and ZooKeeper/KRaft storage appropriate to the production platform; plan Strimzi migration from ZooKeeper before adopting newer operator release lines.
- State the production topology for PostgreSQL and ClickHouse (Kubernetes Service, private IP, or external DNS) and align network policies accordingly.
- Confirm production ClickHouse TLS trust and credential rotation with the actual provider.
- Define object-store lifecycle, encryption, versioning, retention, and recovery objectives.
- Define event idempotency/deduplication expectations for Economic and Archive consumers.
- Define production throughput and retention SLOs; the 80-event Genus E2E burst is a bounded correctness/backpressure test, not a capacity benchmark.
