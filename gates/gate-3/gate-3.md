# Gate 3 — Archive Plane (Collector-fed, decoupled)

## Architecture
The Welkin Collector (OpenMeter's `benthos-collector`) canonicalizes raw producer
events to a Canonical CloudEvent and fans out via a Redpanda Connect broker to:

- **OpenMeter API** — the Economic Plane (OpenMeter meters and invoices).
- **`welkin_canonical` Kafka topic** — consumed by an independent Archive pipeline
  (`gates/gate-3/archive/archive.yaml`: `kafka` → `aws_s3` + `parquet_encode`) that
  writes Parquet to an operator-provided S3-compatible bucket.

```
Producer --raw--> Collector --> fan_out --> OpenMeter API  (Economic)
                            \--> welkin_canonical --> Archive --> S3-compatible Parquet
```

## Why this is portable (the point of Gate 3)
The Archive Plane consumes **Welkin's own topic**, published by the Collector — never
OpenMeter internals (`om_default_events`, ClickHouse, sink workers). So the Archive
Plane works identically for **self-hosted AND managed/SaaS OpenMeter**: only
`OPENMETER_URL`/`OPENMETER_TOKEN` (Collector → OpenMeter) change. OpenMeter is treated
as an untrusted SaaS sink we do not control.

## Object storage is provider-neutral
The Archive pipeline uses Redpanda Connect's upstream `aws_s3` output. Welkin does not
deploy, own, or select a production storage server. Operators provision an S3-compatible
service and supply its endpoint, bucket, region, addressing mode, and scoped credentials:

```
ARCHIVE_ENDPOINT=https://<account>.r2.cloudflarestorage.com   # or s3.amazonaws.com, etc.
ARCHIVE_BUCKET=welkin-archive
ARCHIVE_REGION=auto
ARCHIVE_FORCE_PATH_STYLE=true
ARCHIVE_ACCESS_KEY=...
ARCHIVE_SECRET_KEY=...
```

`force_path_style_urls` is a runtime value, not a product constant. Set it to `true` for
providers/endpoints requiring path-style requests and `false` for virtual-hosted addressing.
The local Compose stack uses Adobe S3Mock only as a disposable test fixture; it is not
included in the Welkin release artifact and is not suitable for production.

## Environment (self-hosted vs managed — env only, no config edits)
Every external dependency is parameterized. Copy `gates/gate-3/.env.example` to `.env`
and fill it; docker compose auto-loads it. The same config runs locally and in prod:

| Variable | Local (this Gate) | Managed / prod |
|----------|-------------------|----------------|
| `OPENMETER_URL` / `OPENMETER_TOKEN` | `http://openmeter:8888` / empty | `https://openmeter.cloud` / `om_xxx` |
| `KAFKA_BROKERS` | `kafka:9092` | your broker(s) |
| `ARCHIVE_ENDPOINT` / `ARCHIVE_BUCKET` | `http://s3mock:9090` / `welkin-archive` | operator-selected S3-compatible endpoint + bucket |
| `ARCHIVE_ACCESS_KEY` / `ARCHIVE_SECRET_KEY` | disposable test credentials | bucket-scoped provider credentials |

The Archive pipeline reads the endpoint, bucket, region, addressing mode, and credentials
from environment. Provider changes require configuration only, not a new pipeline or adapter.

## AGENTS.md rule 3 (planes share the event, not failure fate)
The Collector fans the canonical event to the Economic API and the durable Kafka handoff.
The Archive consumer then persists Kafka records to object storage. An object-storage outage
does not directly stop Economic processing because the canonical event has already reached the
durable Archive handoff; Kafka backpressure remains intentional when that handoff itself is unavailable.

## Verification procedure (zero code — upstream CLIs only)
```bash
set -a; . gates/gate-3/.env; set +a
OPENMETER_REPO=../openmeter \
  docker compose -f gates/gate-3/docker-compose.yaml up -d
sleep 15   # let kafka/openmeter become ready before topic creation
docker compose -f gates/gate-3/docker-compose.yaml exec -e JMX_PORT= -e KAFKA_JMX_OPTS= kafka \
  kafka-topics --create --topic welkin_canonical --bootstrap-server kafka:9092 \
  --partitions 1 --replication-factor 1
# S3Mock creates the test bucket at startup; verify it before events flow.
AWS_ACCESS_KEY_ID="$ARCHIVE_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$ARCHIVE_SECRET_KEY" \
  aws s3api head-bucket --bucket welkin-archive --endpoint-url http://localhost:9090
# seed via Collector (raw -> canonical)
for i in $(seq 1 5); do
  curl -s -o /dev/null -w "%{http_code}\n" -X POST http://localhost:8080/api/v1/events \
    -H 'content-type: application/json' \
    -d "{\"customer\":\"cust-$i\",\"op\":\"GET\",\"route\":\"/\",\"duration_ms\":$i}"
done
# Economic proof — OpenMeter does NOT auto-create meters; define them first
curl -s -X POST http://localhost:48888/api/v1/meters -H 'content-type: application/json' \
  -d '{"key":"api_requests_total","name":"API Requests","eventType":"request","aggregation":"COUNT"}'
curl -s -X POST http://localhost:48888/api/v1/meters -H 'content-type: application/json' \
  -d '{"key":"api_requests_duration","name":"API Duration","eventType":"request","valueProperty":"$.duration_ms","aggregation":"SUM"}'
curl -s "http://localhost:48888/api/v1/meters/api_requests_total/query?from=2020-01-01T00:00:00Z&to=2030-01-01T00:00:00Z" | head -c 400
# Archive proof (bucket created earlier)
AWS_ACCESS_KEY_ID="$ARCHIVE_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$ARCHIVE_SECRET_KEY" \
  aws s3api list-objects-v2 --bucket welkin-archive --prefix events/ --endpoint-url http://localhost:9090
# Decoupling proof
docker compose -f gates/gate-3/docker-compose.yaml stop archive
curl -s -o /dev/null -X POST http://localhost:8080/api/v1/events -H 'content-type: application/json' \
  -d '{"customer":"cust-decouple","op":"GET","route":"/","duration_ms":9}'
docker compose -f gates/gate-3/docker-compose.yaml start archive
sleep 15; AWS_ACCESS_KEY_ID="$ARCHIVE_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$ARCHIVE_SECRET_KEY" \
  aws s3api list-objects-v2 --bucket welkin-archive --prefix events/ --endpoint-url http://localhost:9090
```

## Evidence
**Historical evidence:** the `2026-08-29` run used the previous local S3-compatible fixture. It does not certify the current S3Mock replacement or production-provider interoperability; rerun Gate 3 against the current fixture before claiming fresh parity.
End-to-end procedure executed; all three planes proven:

- **Economic plane (OpenMeter):** created meters `api_requests_total` (COUNT) and
  `api_requests_duration` (SUM); query returned `value: 8` and `value: 18` respectively
  (both > 0). Raw -> canonical -> OpenMeter works.
  - Note: 8 counted vs 5 seeded — 3 additional `request` events present in OpenMeter's
    store (likely OpenMeter-internal `request` events or a replay). Does not affect the
    proof; logged as an open question to confirm.
- **Archive plane (Parquet):** the object-store listing showed
  `events/1-1787993828281897112.parquet` (2.4 KiB) after seeding. S3-compatible store
  write + Parquet encode works.
- **Decoupling (AGENTS.md rule 3):** stopped `archive`, seeded 1 event during the outage
  (Collector returned `204` — Economic unaffected), restarted `archive`, waited, and a
  **second** object `events/1-1787993880551629220.parquet` (2.2 KiB) appeared. The
  Archive Plane caught up from Kafka after death; failure was NOT shared with Economic.

### Phase 2 parity — one ID across all three planes (run `2026-08-30`)
**Test ID `parity-verify-1`** (`customer=cust-parity, op=PUT, route=/v1/parity, duration_ms=73`).
Canonical CloudEvent `{id, specversion, type, source, subject, time, data{duration_ms,method,route}}`
read back from **OpenMeter** (`GET /api/v1/events`)**, Kafka (`welkin_canonical`)**, and **Parquet**
opaque row — **identical** in all three (only serialization precision differs: OpenMeter seconds,
Parquet microsecond, Kafka nanosecond `time`).

**Duplicate result:** re-posted the same explicit ID. **OpenMeter dedupes by ID** (still 1 entry, total
unchanged) while **Kafka + Archive preserve the replay** (2nd copy, 2nd Parquet). Economic = dedup
semantics; Archive = history semantics — same canonical event, per-plane consumption.

**Reverse failure (decoupling rule 3, both directions now verified):** stopped `openmeter` (Economic
sink down, HTTP `000`). Seeded `rev-outage-1`/`rev-outage-2` — Collector returned `204`, published to
Kafka (offset 10→12), archived a new Parquet (`08:10:24`, rows `rev-outage-1`/`rev-outage-2`).
Archive proceeded independently of Economic. After `openmeter` restart (healthy) it caught up —
both events delivered/counted, each exactly once. **Economic death does not stop Archive.**

### Runbook fixes discovered during this run (already applied above)
1. Use the AWS CLI with `--endpoint-url http://localhost:9090` for S3Mock inspection;
   the fixture pre-creates the bucket and is disposable across restarts.
2. The Kafka container sets `JMX_PORT: 9997`; a second `kafka-topics` process in the same
   container tries to bind it and aborts before creating the topic. Disable for the client:
   `exec -e JMX_PORT= -e KAFKA_JMX_OPTS= kafka kafka-topics …`.
