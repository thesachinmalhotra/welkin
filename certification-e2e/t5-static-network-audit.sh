#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INFRA="$ROOT/platform/infra/resources"
POLICY="$INFRA/cilium"
STRIMZI_KAFKA="$INFRA/strimzi/welkin-system_kafka.strimzi.io_v1beta2_kafka_welkin-kafka.yaml"
OPENMETER_USER="$INFRA/strimzi/welkin-system_kafka.strimzi.io_v1beta2_kafkauser_openmeter-kafka.yaml"
OPENMETER_EGRESS="$POLICY/openmeter-system_cilium.io_v2_ciliumnetworkpolicy_openmeter-egress.yaml"
BUNDLE="$ROOT/platform/welkin.bundle.cue"
FLUX="$ROOT/clusters/dev/kustomization.yaml"
WORKFLOW="$ROOT/.github/workflows/t5-archive-outage.yaml"
T5_ARCHIVE="$ROOT/certification-e2e/t5-archive-outage.sh"
T5_PROBES="$ROOT/certification-e2e/t5-kafka-probes.sh"

fail(){ echo "FAIL: $*" >&2; exit 1; }
has(){ grep -R -Fq -- "$1" "$2" || fail "missing '$1' in ${2#$ROOT/}"; }

# T5-16: workload default-deny excludes Kyverno and covers only Welkin workloads.
DENY="$POLICY/cilium.io_v2_ciliumclusterwidenetworkpolicy_default-deny-welkin-workloads.yaml"
BASE="$POLICY/cilium.io_v2_ciliumclusterwidenetworkpolicy_allow-base-dns-and-api.yaml"
has 'welkin-system' "$DENY"
has 'openmeter-system' "$DENY"
has 'app.kubernetes.io/name' "$DENY"
has 'welkin-system' "$BASE"
has 'openmeter-system' "$BASE"
has 'app.kubernetes.io/name' "$BASE"
if grep -Fq 'endpointSelector: {}' "$BASE"; then
  fail "baseline DNS/API egress policy still selects every cluster endpoint"
fi
if grep -A12 'values:' "$DENY" | grep -Fq 'kyverno'; then
  fail "Kyverno namespace entered workload default-deny scope"
fi
has 'namespace: "kyverno"' "$BUNDLE"

# T5-17: one Strimzi cluster has isolated TLS and SASL_SSL listeners with ACL enforcement.
has 'port: 9093' "$STRIMZI_KAFKA"
has 'port: 9094' "$STRIMZI_KAFKA"
has 'networkPolicyPeers:' "$STRIMZI_KAFKA"
has 'app.kubernetes.io/name: openmeter-collector' "$STRIMZI_KAFKA"
has 'app.kubernetes.io/name: welkin-economic' "$STRIMZI_KAFKA"
has 'app.kubernetes.io/name: welkin-archive' "$STRIMZI_KAFKA"
has 'app.kubernetes.io/name: openmeter' "$STRIMZI_KAFKA"
has 'type: scram-sha-512' "$STRIMZI_KAFKA"
has 'type: simple' "$STRIMZI_KAFKA"
has 'name: om_' "$OPENMETER_USER"
has 'patternType: prefix' "$OPENMETER_USER"
has 'welkin-openmeter-kafka' "$OPENMETER_USER"
has 'name: welkin-economic-kafka' "$INFRA/strimzi/welkin-system_kafka.strimzi.io_v1beta2_kafkauser_welkin-economic-kafka.yaml"
has 'name: welkin-economic' "$INFRA/strimzi/welkin-system_kafka.strimzi.io_v1beta2_kafkauser_welkin-economic-kafka.yaml"
has 'nameOverride: "welkin-economic"' "$BUNDLE"
has 'consumer_group: "welkin-economic"' "$BUNDLE"
has 'consumer_group: "welkin-archive"' "$BUNDLE"
has 'redpanda:' "$BUNDLE"
has 'pattern: "fan_out"' "$BUNDLE"
has 'acks: "all"' "$BUNDLE"
has 'allow_auto_topic_creation: false' "$BUNDLE"
if grep -Fq 'kafka_franz:' "$BUNDLE"; then
  fail "legacy kafka_franz component remains in the product bundle"
fi
has 'openmeter: {' "$BUNDLE"
has 'IdempotentWrite' "$INFRA/strimzi/welkin-system_kafka.strimzi.io_v1beta2_kafkauser_welkin-collector-kafka.yaml"
[[ ! -e "$POLICY/welkin-system_cilium.io_v2_ciliumnetworkpolicy_kafka-ingress.yaml" ]] || fail "duplicate Cilium Kafka ingress policy remains"
has 'app.kubernetes.io/name: openmeter-collector' "$POLICY"
has 'app.kubernetes.io/name: welkin-archive' "$POLICY"
has 'app.kubernetes.io/name: welkin-economic' "$POLICY"
if grep -Fq 'app.kubernetes.io/name: openmeter-collector' "$OPENMETER_EGRESS"; then
  fail "ingress still permits the producer-facing Collector to call OpenMeter directly"
fi
if grep -Eq 'http_client:|sqlite:' "$BUNDLE"; then
  fail "ingress still couples planes or acknowledges from a local buffer"
fi
has 'sync_response: {}' "$BUNDLE"

# T5-18: production database ownership stays external; T5 provisions disposable upstream fixtures.
has 'kafka: {enabled: false}' "$BUNDLE"
has 'enabled: false' "$BUNDLE"
has 'operator: install: false' "$BUNDLE"
has 'postgres:' "$BUNDLE"
has 'aggregation:' "$BUNDLE"
if grep -Fq 'url:         ""' "$BUNDLE"; then fail "OpenMeter PostgreSQL URL is still an empty configured value"; fi
has 'dependsOn: [{name: "strimzi", namespace: runtime.welkinNamespace}]' "$BUNDLE"
has 'dependsOn: [{name: "openmeter", namespace: runtime.economicNamespace}, {name: "strimzi", namespace: runtime.welkinNamespace}]' "$BUNDLE"
has 'name: openmeter-egress' "$POLICY"
has 'name: postgres-ingress' "$POLICY"
has 'name: clickhouse-ingress' "$POLICY"
has 'cnpg.io/cluster: postgres' "$POLICY"
has 'toServices:' "$OPENMETER_EGRESS"
has 'serviceName: postgres-rw' "$OPENMETER_EGRESS"
has 'serviceName: clickhouse-service' "$OPENMETER_EGRESS"
has 'matchName: "${POSTGRES_HOST}"' "$POLICY"
has 'matchName: "${CLICKHOUSE_HOST}"' "$POLICY"
has 'matchName: "${ARCHIVE_S3_HOST}"' "$POLICY"

# T5-19: native Flux OCIRepository + staged Kustomizations; no extensions or custom digest mutator.
if grep -Eq 'ArtifactGenerator|ExternalArtifact|source-watcher' "$FLUX" "$WORKFLOW"; then
  fail "Flux extension/source-watcher dependency remains"
fi
[[ ! -e "$ROOT/platform/pin-helm-chart-digests.sh" ]] || fail "custom chart digest mutator remains"
has 'kind: OCIRepository' "$ROOT/clusters/dev/ocirepo.yaml"
has 'name: welkin-foundation' "$FLUX"
has 'name: welkin-infra' "$FLUX"
has 'name: welkin-apps' "$FLUX"
has 'postBuild:' "$FLUX"
has 'name: welkin-runtime' "$ROOT/clusters/dev/runtime-config.yaml"
has 'postRenderers:' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"
has 'kubectl apply -f clusters/dev/runtime-config.yaml' "$WORKFLOW"
has 'helm upgrade --install cnpg cnpg/cloudnative-pg --version 0.29.2' "$WORKFLOW"
has 'helm upgrade --install clickhouse altinity/clickhouse --version 0.3.13' "$WORKFLOW"
has 'kubectl apply -f certification-e2e/fixtures/postgres.yaml' "$WORKFLOW"
has 'certification-e2e/fixtures/clickhouse-values.yaml' "$WORKFLOW"
has 'create secret generic welkin-openmeter-token' "$WORKFLOW"
if grep -Eq 'secrets\.(OPENMETER_API_KEY|STRIPE_API_KEY|POSTGRES_USERNAME|POSTGRES_PASSWORD|POSTGRES_DATABASE|POSTGRES_ADMIN_PASSWORD)' "$WORKFLOW"; then
  fail "T5 still depends on manually provisioned GitHub database/billing secrets"
fi
runtime_config_line=$(grep -nF 'kubectl apply -f clusters/dev/runtime-config.yaml' "$WORKFLOW" | cut -d: -f1)
flux_config_line=$(grep -nF 'kubectl apply -f clusters/dev/kustomization.yaml' "$WORKFLOW" | cut -d: -f1)
foundation_ready_line=$(grep -nF 'wait --for=condition=Ready kustomization/welkin-foundation' "$WORKFLOW" | cut -d: -f1)
postgres_fixture_line=$(grep -nF 'kubectl apply -f certification-e2e/fixtures/postgres.yaml' "$WORKFLOW" | cut -d: -f1)
apps_ready_line=$(grep -nF 'wait --for=condition=Ready kustomization/welkin-apps' "$WORKFLOW" | cut -d: -f1)
[[ "$runtime_config_line" -lt "$flux_config_line" ]] || fail "runtime ConfigMap is not applied before Flux Kustomizations"
[[ "$foundation_ready_line" -lt "$postgres_fixture_line" && "$postgres_fixture_line" -lt "$apps_ready_line" ]] || fail "upstream database fixtures are not ready before application reconciliation"
if grep -Eq 'sops-age|SOPS_AGE_KEY|SOPS_AGE_RECIPIENT|decryption:' "$WORKFLOW" "$FLUX"; then
  fail "unused SOPS bootstrap remains without encrypted resources or Flux decryption"
fi

# T5-20: Kafka probe structurally compares the top-level CloudEvent id.
has 'message.get("id") == event_id' "$ROOT/certification-e2e/run.sh"
if grep -Fq 'grep -qF ""id":"$id""' "$ROOT/certification-e2e/run.sh"; then
  fail "Kafka identity probe regressed to substring matching"
fi

# T5-21: archive lookup enumerates every object page and inspects only the canonical id column.
has 'get_paginator("list_objects_v2")' "$T5_PROBES"
has 'columns=["id"]' "$T5_PROBES"

# T5-22: preserve the explicit limits of the existing storage-boundary evidence.
has 'not queried in storage during the outage' "$ROOT/docs/t5-evidence-contract.md"
has 'untested alternate write path' "$ROOT/docs/t5-evidence-contract.md"

# T5-23: collector readiness exercises the real POST-only endpoint without producing an event.
has '[[ "$http_code" == "405" ]]' "$T5_ARCHIVE"
has '--address 127.0.0.1' "$T5_ARCHIVE"

# T5-24/25: outage injection and recovery use a test-only S3Mock Deployment, not a HelmRelease.
has 'wait_until 30 s3mock_down' "$T5_ARCHIVE"
has 'wait_until 90 s3mock_up' "$T5_ARCHIVE"
has 'OUTAGE_ENDPOINTS_EMPTY=true' "$T5_ARCHIVE"
has 'storage_service_endpoints_empty_before_event_acceptance' "$T5_ARCHIVE"
has 'trap cleanup EXIT' "$T5_ARCHIVE"
if grep -Eq 'helmrelease/|suspend' "$T5_ARCHIVE"; then
  fail "test-only object storage outage still mutates Flux desired state"
fi
has 'name: s3mock' "$ROOT/certification-e2e/fixtures/storage.yaml"
has 'name: s3mock-ingress' "$ROOT/certification-e2e/fixtures/storage.yaml"
has 'fromEntities:' "$ROOT/certification-e2e/fixtures/storage.yaml"
has 'image: adobe/s3mock:5.2.3' "$ROOT/certification-e2e/fixtures/storage.yaml"
has 'name: archive-s3mock-egress' "$ROOT/certification-e2e/fixtures/storage.yaml"
has 'k8s:app.kubernetes.io/name: s3mock' "$ROOT/certification-e2e/fixtures/storage.yaml"
if grep -Fq 's3mock' "$BUNDLE"; then
  fail "test-only S3Mock leaked into the product bundle"
fi

# T5-26: native Timoni output and Kustomize composition replace custom renderers.
[[ ! -e "$ROOT/platform/infra/cue.mod" ]] || fail "vendored Timoni schemas remain"
[[ ! -e "$ROOT/platform/infra/timoni.cue" ]] || fail "custom Timoni infra module remains"
has 'fluxModuleDigest' "$BUNDLE"
if grep -Fq 'welkin-openmeter-ca-values' "$BUNDLE"; then fail "OpenMeter references an unprovisioned CA values ConfigMap"; fi
has 'digest: sha256:' "$ROOT/platform/release/foundation/patches"
has 'digest: sha256:' "$ROOT/platform/release/apps/patches"

# T5-27: OpenMeter consumes operator-generated credentials through native Pod Secret references.
has 'POSTGRES_URL' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"
has 'key: uri' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"
has 'AGGREGATION_CLICKHOUSE_PASSWORD' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"
has 'key: password' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"
has 'AGGREGATION_CLICKHOUSE_ADDRESS' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"
has 'AGGREGATION_CLICKHOUSE_TLS' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"
has 'saslPassword:' "$BUNDLE"
if grep -Fq 'welkin-openmeter-runtime' "$ROOT/platform/release/apps/patches/openmeter-post-renderers.yaml"; then
  fail "legacy aggregate runtime Secret injection remains"
fi
has 'POSTGRES_SECRET_NAME: postgres-app' "$ROOT/clusters/dev/runtime-config.yaml"
has 'CLICKHOUSE_SECRET_NAME: welkin-clickhouse-auth' "$ROOT/clusters/dev/runtime-config.yaml"

# T5-29: the certification databases are provisioned by their upstream operators.
has 'apiVersion: postgresql.cnpg.io/v1' "$ROOT/certification-e2e/fixtures/postgres.yaml"
has 'kind: Cluster' "$ROOT/certification-e2e/fixtures/postgres.yaml"
has 'database: openmeter' "$ROOT/certification-e2e/fixtures/postgres.yaml"
has 'owner: openmeter' "$ROOT/certification-e2e/fixtures/postgres.yaml"
has 'password_secret_name: welkin-clickhouse-auth' "$ROOT/certification-e2e/fixtures/clickhouse-values.yaml"
has 'initScripts:' "$ROOT/certification-e2e/fixtures/clickhouse-values.yaml"
has 'CREATE DATABASE IF NOT EXISTS openmeter' "$ROOT/certification-e2e/fixtures/clickhouse-init.yaml"

# T5-28: deprecated object storage and Bitnami legacy images are absent from active product/deployment inputs.
for path in "$ROOT/platform" "$ROOT/clusters" "$ROOT/.github/workflows" \
  "$ROOT/docs/architecture.md" "$ROOT/docs/ROADMAP.md" "$ROOT/docs/handoff.md" \
  "$ROOT/docs/t5-network-dependency-audit.md"; do
  if grep -R -E -i 'minio|bitnamilegacy|bitnami/' "$path"; then
    fail "deprecated MinIO or Bitnami dependency remains in ${path#$ROOT/}"
  fi
done

echo "PASS: T5 static network/dependency audit"
