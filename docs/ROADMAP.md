# Welkin — Production Roadmap / Continuation Checkpoint

## Current DNA
Welkin is a zero-code substrate/composition layer, not a product implementation.

Core flow: `Welkin → OpenMeter Collector → Canonical CloudEvent → Economic Plane + Archive Plane`

Economic: `Canonical CloudEvent → OpenMeter → native Stripe → Invoice`

Archive: `Canonical CloudEvent → Collector broker fan_out → Kafka durable handoff → Archive consumer → Parquet → Object Storage`

Rules: canonicalize once then fan out; OpenMeter owns economic semantics; Kafka is the durable archive handoff; object storage is archive persistence; Parquet is the archive representation; Flux owns reconciliation; OCI digest is exact production identity; prefer upstream capabilities over custom Welkin runtimes.

## Execution discipline
One active node at a time. Finish → verify → checkpoint → next node. Do not jump ahead.

Truth labels: PASS = fresh evidence; UNVERIFIED = implementation exists but runtime evidence is unavailable; FAIL = evidence demonstrates a defect. Never turn UNVERIFIED into PASS by assumption.

## Current state — 2026-12-03
Branch: `genus`.
Active work: replace the hand-maintained Genus E2E orchestration with Dagger + Chainsaw. The implementation is in progress; no Actions runtime certification has been run for this migration.

Previously completed product composition remains the baseline: canonicalization; Economic + Archive composition; Kafka durable handoff; object-storage archive; and signed immutable OCI artifact publication. Do not modify product composition as part of the E2E migration.

Genus E2E files: `genus-e2e/dagger/`, `genus-e2e/chainsaw/`, `genus-e2e/scripts/`, `.github/workflows/build.yaml`.

## Genus E2E — ACTIVE
Goal: certify the signed Welkin artifact on a fresh Kind cluster, including infrastructure readiness, authenticated PostgreSQL and ClickHouse TLS, Kafka event integrity, the configured OpenMeter meter, Cilium policy enforcement, invalid-event rejection, and Archive recovery after object-storage failure.

Required proof: five baseline events and two meter events reach Kafka, OpenMeter, and Parquet; the configured meter sums to 4.0; invalid CloudEvents are rejected and absent downstream; forbidden egress is denied and correlated to Hubble `POLICY_DENIED` flows; S3Mock becomes unavailable; eighty concurrent stress events and one additional meter event are accepted while Archive lag grows; Archive remains Ready without restarting; storage returns; all 88 valid events are present in readable Parquet and Archive lag returns to zero. The evidence bundle records the artifact digest and actual observations.

Status: Dagger + Chainsaw migration IN PROGRESS / RUNTIME UNVERIFIED. Do not claim PASS until the GitHub Actions run completes and its evidence bundle is reviewed.

Important: Genus E2E uses a test-only S3Mock Deployment scale-to-zero as failure injection. Production Welkin does not deploy or own object storage; operators provide an S3-compatible endpoint and bucket. Kind runs on the GitHub-hosted runner, Dagger supplies the test toolchain, and Chainsaw owns ordered Kubernetes scenarios and assertions. Local execution is not required.

## Road to production — strict order

### Genus E2E — Object Storage outage certification
ACTIVE. Complete the Dagger + Chainsaw migration, then obtain real GitHub Actions runtime evidence. Do not move forward until PASS.

### T6 — Production storage/profile hardening
BLOCKED until Genus E2E PASS.
Finalize production-only composition values: persistent Kafka storage; broker count/replication; storage classes/sizing; PostgreSQL persistence/backup; object-storage endpoint/bucket/retention; resource sizing; availability; production networking/ingress. Keep dev/certification profiles lightweight and do not inherit dev-only ephemeral assumptions.

### T7 — Protected release pipeline
BLOCKED until T6 PASS.
Prove: `Git commit → render → OCI artifact → immutable digest → certification → signature/provenance → promotion`. Never rebuild after certification. Production identity is the exact OCI digest. Keep production secrets protected and out of plaintext artifacts. Establish staging/production environment boundaries as needed.

### T8 — Staging deployment/rehearsal
BLOCKED until T7 PASS.
Deploy the exact candidate digest through Flux into a production-like environment. Run the complete certification suite and operational checks against that exact artifact.

### T9 — Production readiness gate
BLOCKED until T8 PASS.
Verify Flux reconciliation; secrets; TLS/ACL/network policy; Kafka/PostgreSQL/object-storage persistence and backup posture; monitoring/alerting; rollback/recovery procedure.

### T10 — Production promotion
BLOCKED until T9 PASS.
Promote the same certified OCI digest to production. Flux reconciles it. Do not rebuild.

### T11 — Production smoke + observe
BLOCKED until T10 PASS.
Verify canonical ingestion, OpenMeter economic path, Kafka handoff, Parquet archive, consumer lag, Flux/Kubernetes health, and Stripe/invoice path where applicable. Observe before declaring go-live.

## Final algorithm
`CERTIFIED DIGEST → production approval → same digest → Flux → Kubernetes → Economic + Archive → observe/reconcile`

The objective is not to build more Welkin. It is to prove and safely operate the composition already designed.

## New-chat handoff
Paste this into a new ChatGPT session:

> Continue Welkin from `docs/ROADMAP.md` and the current Git state. Treat the roadmap as the execution order and the repo as implementation source of truth. One active node at a time: finish, verify, checkpoint, then move forward. Do not restart the architecture discussion. Current active node is the Genus E2E Dagger + Chainsaw migration. Read Git status and relevant files first. Do not modify product composition. GitHub Actions is the certification authority; local execution is not required. Do not mark Genus E2E PASS without fresh Actions evidence. Do not jump to T6 until Genus E2E is genuinely PASS.

## Git safety
Before switching nodes: `git status --short`; inspect `git diff`; run node-specific verification; commit the node checkpoint; optionally push for remote backup. Never use destructive reset/clean commands without checking what would be lost.
