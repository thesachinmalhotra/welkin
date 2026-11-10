# Welkin architecture

Welkin composes upstream components around one canonical CloudEvent contract.
The OpenMeter Collector is the only normalization boundary; Kafka is the
durable handoff between independently recoverable processing planes.

```text
Any producer
    |
    v
OpenMeter Collector (Redpanda Connect)
    | validate + canonicalize once
    v
Kafka: welkin_canonical (Strimzi)
    |                         |
    v                         v
Economic consumer group      Archive consumer group
(Redpanda Connect)           (Redpanda Connect)
    |                         |
    v                         v
OpenMeter API                Parquet batches
    |                         |
    v                         v
Stripe / invoices            S3-compatible object storage
```

## Delivery contract

- The HTTP ingress returns success only after Kafka acknowledges the canonical
  event. There is no local SQLite buffer ahead of Kafka.
- The ingress request timeout is ten seconds. If Kafka has not acknowledged by
  then, the HTTP connection closes without a success response; the in-flight
  event can still be delivered later if Kafka recovers, so producers must
  retry using stable CloudEvent IDs and tolerate at-least-once delivery.
- Kafka producer idempotence and `acks=all` defaults are used with the broker's
  replication factor of three and `min.insync.replicas=2`.
- Economic and Archive are separate Kafka consumer groups with separate
  identities and ACLs. A failure in either downstream plane does not block the
  other after Kafka has accepted the event.
- If Kafka cannot satisfy the configured acknowledgement policy, ingress
  returns failure rather than claiming durable acceptance.
- Kafka consumers provide at-least-once delivery. A process failure after an
  external side effect succeeds but before the offset commit can cause replay.
  Welkin does not claim end-to-end exactly-once delivery across HTTP/OpenMeter
  or S3.
- The first economic consumer deployment assumes the canonical topic is empty.
  A live migration from the former direct-to-OpenMeter path must initialize the
  new consumer group's offset at the cutover boundary; starting at `earliest`
  against retained, already-billed events would replay them into OpenMeter.

## Component ownership

| Responsibility | Upstream owner |
|---|---|
| HTTP ingress, validation, canonical mapping | OpenMeter Collector / Redpanda Connect |
| Durable event transport and retention | Strimzi Kafka |
| Economic transport from Kafka to OpenMeter | Redpanda Connect economic consumer |
| Metering, aggregation, billing and Stripe integration | OpenMeter |
| Archive consumption, batching and Parquet encoding | Redpanda Connect archive consumer |
| Object storage | External S3-compatible service |
| PostgreSQL and ClickHouse | External stateful services |
| Network isolation | Cilium |
| Admission guardrails | Kyverno |
| Release composition and reconciliation | Timoni, Kustomize and Flux |

OpenMeter's own Kafka traffic remains on its separately authenticated SASL
listener and internal topic namespace. OpenMeter itself has no ACL to
`welkin_canonical`; the economic consumer is the only bridge from that topic
into the OpenMeter ingestion API.

## Recovery boundaries

| Failure | Ingress | Economic plane | Archive plane |
|---|---|---|---|
| OpenMeter unavailable | continues accepting to Kafka | lags and retries | continues |
| S3 unavailable | continues accepting to Kafka | continues | lags and retries |
| Either consumer unavailable | continues accepting to Kafka | independent | independent |
| Kafka unavailable / insufficient ISR | rejects new acceptance | cannot consume | cannot consume |

The canonical topic's configured retention is seven days. A downstream outage
longer than that recovery window requires an explicit retention decision before
production rollout.

## Release lifecycle

1. `platform/welkin.bundle.cue` defines the product and its HelmRelease
   instances, including separate `collector`, `economic`, and `archive`
   Connect workloads.
2. Native Kubernetes resources under `platform/infra/resources` define Kafka
   users, topic ACLs, and Cilium policy. Chart digests are pinned by native
   Kustomize patches under `platform/release`.
3. CI validates and packages the rendered release tree as a signed OCI artifact.
4. Flux reconciles the immutable artifact through foundation, infrastructure,
   and application stages.
5. Runtime certification must exercise the real Kafka acknowledgement boundary
   and prove that OpenMeter and S3 outages do not couple the consumer groups.
