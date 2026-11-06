#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INFRA="$ROOT/platform/infra/resources"
DENY="$INFRA/cilium/cilium.io_v2_ciliumclusterwidenetworkpolicy_default-deny-welkin-workloads.yaml"
POLICY="$INFRA/cilium"
STRIMZI="$INFRA/strimzi"
BUNDLE="$ROOT/platform/welkin.bundle.cue"
FLUX="$ROOT/clusters/dev/kustomization.yaml"
WORKFLOW="$ROOT/.github/workflows/t5-archive-outage.yaml"

fail(){ echo "FAIL: $*" >&2; exit 1; }
has(){ grep -R -Fq -- "$1" "$2" || fail "missing '$1' in ${2#$ROOT/}"; }

# T5-16: workload default-deny excludes Kyverno and covers only Welkin workloads.
has 'values:' "$DENY"
has 'welkin-system' "$DENY"
has 'openmeter-system' "$DENY"
if grep -A12 'values:' "$DENY" | grep -Fq 'kyverno'; then
  fail "Kyverno namespace entered workload default-deny scope"
fi
has 'namespace: "kyverno"' "$BUNDLE"

# T5-17: Strimzi owns the Kafka listener; Cilium constrains the actual clients.
has 'type: internal' "$STRIMZI"
has 'tls: true' "$STRIMZI"
has 'strimzi.io/cluster: welkin-kafka' "$POLICY"
has 'app.kubernetes.io/name: openmeter-collector' "$POLICY"
has 'app.kubernetes.io/name: welkin-archive' "$POLICY"
has 'port: "9093"' "$POLICY"

# T5-18: Timoni owns Helm release composition; Cilium remains bootstrap-only.
if grep -Fq 'dependsOn: [{name: "cilium"}]' "$BUNDLE"; then
  fail "Flux HelmRelease depends on bootstrap-only Cilium"
fi
if grep -Fq $'\tcilium:' "$BUNDLE"; then
  fail "Cilium must not be rendered as a Welkin Timoni bundle instance"
fi
has 'dependsOn: [{name: "postgres"}]' "$BUNDLE"
has 'dependsOn: [{name: "openmeter", namespace: runtime.economicNamespace}, {name: "strimzi"}]' "$BUNDLE"
has 'namespace: runtime.economicNamespace' "$BUNDLE"
has 'dependsOn: [{name: "strimzi"}, {name: "minio"}]' "$BUNDLE"
has 'port: "8080"' "$POLICY"
has 'port: "5432"' "$POLICY"
has 'port: "9000"' "$POLICY"

# T5-19: native Flux OCIRepository + Kustomizations replace ArtifactGenerator/ExternalArtifact.
if grep -Eq 'ArtifactGenerator|ExternalArtifact|source-watcher' "$FLUX" "$WORKFLOW"; then
  fail "Flux extension/source-watcher dependency remains"
fi
has 'kind: OCIRepository' "$ROOT/clusters/dev/ocirepo.yaml"
has 'name: welkin-foundation' "$FLUX"
has 'name: welkin-infra' "$FLUX"
has 'name: welkin-apps' "$FLUX"
has 'path: "./foundation"' "$FLUX"
has 'path: "./infra"' "$FLUX"
has 'path: "./apps"' "$FLUX"
has 'kustomization/welkin-foundation' "$WORKFLOW"
has 'kustomization/welkin-infra' "$WORKFLOW"
has 'kustomization/welkin-apps' "$WORKFLOW"

# T5-20: Kafka probe structurally compares the top-level CloudEvent id.
has 'message.get("id") == event_id' "$ROOT/certification-e2e/run.sh"
if grep -Fq 'grep -qF ""id":"$id""' "$ROOT/certification-e2e/run.sh"; then
  fail "Kafka identity probe regressed to substring matching"
fi

T5_ARCHIVE="$ROOT/certification-e2e/t5-archive-outage.sh"
T5_PROBES="$ROOT/certification-e2e/t5-kafka-probes.sh"
# T5-21: archive lookup must enumerate every object page and inspect only the canonical id column.
has 'get_paginator("list_objects_v2")' "$T5_PROBES"
has 'columns=["id"]' "$T5_PROBES"

# T5-22: preserve the explicit limits of the existing storage-boundary evidence.
has 'not queried in storage during the outage' "$ROOT/docs/t5-evidence-contract.md"
has 'untested alternate write path' "$ROOT/docs/t5-evidence-contract.md"

# T5-23: collector readiness exercises the real POST-only endpoint without producing an event.
has '[[ "$http_code" == "405" ]]' "$T5_ARCHIVE"
has '--address 127.0.0.1' "$T5_ARCHIVE"

# T5-24: outage confirmation requires zero replicas and no EndpointSlice addresses.
has '[[ "$desired" == "0" ]]' "$T5_ARCHIVE"
has '[[ -z "$endpoints" ]]' "$T5_ARCHIVE"
has 'wait_until 30 minio_down' "$T5_ARCHIVE"

# T5-25: recovery releases Flux suspension and proves HelmRelease + endpoint health.
has 'patch helmrelease/minio' "$T5_ARCHIVE"
has 'wait --for=condition=Ready helmrelease/minio' "$T5_ARCHIVE"
has 'wait_until 30 minio_up' "$T5_ARCHIVE"
has 'trap cleanup EXIT' "$T5_ARCHIVE"

# T5-26: custom Timoni infra renderer and vendored Timoni core are gone.
[[ ! -e "$ROOT/platform/infra/cue.mod" ]] || fail "vendored Timoni schemas remain"
[[ ! -e "$ROOT/platform/infra/timoni.cue" ]] || fail "custom Timoni infra module remains"
has 'fluxModuleDigest' "$BUNDLE"
has 'helmValuesFrom:' "$BUNDLE"

# Destination-side ingress permissions are part of the native Cilium policy set.
has 'name: kafka-ingress' "$POLICY"
has 'name: minio-ingress' "$POLICY"
has 'name: economic-kafka-ingress' "$POLICY"
has 'name: economic-postgres-ingress' "$POLICY"

echo "PASS: T5 static network/dependency audit"