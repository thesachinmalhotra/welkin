#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail(){ echo "FAIL: $*" >&2; exit 1; }
require_cmd(){ command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"; }
has(){ grep -R -Fq -- "$1" "$2" || fail "missing '$1' in ${2#"$ROOT"/}"; }

ARTIFACT_DIR=""
KUBERNETES_VERSION="1.32.8"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --artifact-dir)
      [[ $# -ge 2 ]] || fail "--artifact-dir requires a path"
      ARTIFACT_DIR="$2"
      shift 2
      ;;
    *) fail "unknown argument: $1" ;;
  esac
done

for cmd in bash git timoni cue kustomize helm actionlint jq sha256sum; do require_cmd "$cmd"; done
require_cmd python3

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if [[ -z "$ARTIFACT_DIR" ]]; then
  ARTIFACT_DIR="$TMP/artifact"
else
  [[ ! -e "$ARTIFACT_DIR" ]] || fail "artifact output path already exists: $ARTIFACT_DIR"
  mkdir -p "$ARTIFACT_DIR"
fi

# Avoid machine-specific Docker credential helpers when pulling public OCI charts.
export DOCKER_CONFIG="$TMP/docker-config"
mkdir -p "$DOCKER_CONFIG"
printf '{"auths":{}}\n' > "$DOCKER_CONFIG/config.json"

git diff --check
actionlint .github/workflows/*.yaml
bash genus-e2e/static-contract.sh
python3 genus-e2e/event-accounting.py --self-test
while IFS= read -r script; do bash -n "$script" || fail "shell syntax failed: $script"; done \
  < <(find genus-e2e -type f -name '*.sh' -print | sort)

printf '== Timoni native validation and render ==\n'
timoni bundle vet -f platform/welkin.bundle.cue
timoni bundle build -f platform/welkin.bundle.cue --output-dir "$TMP/render"

for instance in kyverno strimzi openmeter collector economic archive; do
  [[ -d "$TMP/render/$instance" ]] || fail "missing rendered Timoni instance: $instance"
done
[[ ! -e "$TMP/render/postgres" ]] || fail "product still renders bundled PostgreSQL"

printf '== Verify upstream chart digests and chart values ==\n'
cue export -f platform/welkin.bundle.cue -e product.charts --out json > "$TMP/charts.json"

verify_chart_digest(){
  local repo="$1" chart="$2" version="$3" lock="$4" expected actual
  expected="$(grep -Eo 'sha256:[0-9a-f]{64}' "$lock" | head -n1)"
  [[ -n "$expected" ]] || fail "missing immutable chart digest in $lock"
  actual="$(timoni artifact digest "${repo}/${chart}:${version}" --output json | jq -er '.digest')"
  [[ "$actual" == "$expected" ]] || fail "chart digest mismatch for ${repo}/${chart}:${version}: expected $expected, got $actual"
}

OPENMETER_REPO="$(jq -er '.openmeterRepository' "$TMP/charts.json")"
OPENMETER_CHART="$(jq -er '.openmeterChartName' "$TMP/charts.json")"
OPENMETER_VERSION="$(jq -er '.openmeterVersion' "$TMP/charts.json")"
COLLECTOR_REPO="$(jq -er '.collectorRepository' "$TMP/charts.json")"
COLLECTOR_CHART="$(jq -er '.collectorChartName' "$TMP/charts.json")"
COLLECTOR_VERSION="$(jq -er '.collectorVersion' "$TMP/charts.json")"
STRIMZI_REPO="$(jq -er '.strimziRepository' "$TMP/charts.json")"
STRIMZI_CHART="$(jq -er '.strimziChartName' "$TMP/charts.json")"
STRIMZI_VERSION="$(jq -er '.strimziVersion' "$TMP/charts.json")"
KYVERNO_REPO="$(jq -er '.kyvernoRepository' "$TMP/charts.json")"
KYVERNO_CHART="$(jq -er '.kyvernoChartName' "$TMP/charts.json")"
KYVERNO_VERSION="$(jq -er '.kyvernoVersion' "$TMP/charts.json")"

verify_chart_digest "$OPENMETER_REPO" "$OPENMETER_CHART" "$OPENMETER_VERSION" platform/release/apps/patches/openmeter-chart-digest.yaml
verify_chart_digest "$COLLECTOR_REPO" "$COLLECTOR_CHART" "$COLLECTOR_VERSION" platform/release/apps/patches/collector-chart-digest.yaml
verify_chart_digest "$COLLECTOR_REPO" "$COLLECTOR_CHART" "$COLLECTOR_VERSION" platform/release/apps/patches/economic-chart-digest.yaml
verify_chart_digest "$COLLECTOR_REPO" "$COLLECTOR_CHART" "$COLLECTOR_VERSION" platform/release/apps/patches/archive-chart-digest.yaml
verify_chart_digest "$STRIMZI_REPO" "$STRIMZI_CHART" "$STRIMZI_VERSION" platform/release/foundation/patches/strimzi-chart-digest.yaml
verify_chart_digest "$KYVERNO_REPO" "$KYVERNO_CHART" "$KYVERNO_VERSION" platform/release/foundation/patches/kyverno-chart-digest.yaml

cue export -f platform/welkin.bundle.cue -e openmeterValues.helmValues --out yaml > "$TMP/openmeter-values.yaml"
cue export -f platform/welkin.bundle.cue -e collectorValues.helmValues --out yaml > "$TMP/collector-values.yaml"
cue export -f platform/welkin.bundle.cue -e economicValues.helmValues --out yaml > "$TMP/economic-values.yaml"
cue export -f platform/welkin.bundle.cue -e archiveValues.helmValues --out yaml > "$TMP/archive-values.yaml"
cue export -f platform/welkin.bundle.cue -e kyvernoValues.helmValues --out yaml > "$TMP/kyverno-values.yaml"

# Exercise the chart's native custom-CA path with a render-only certificate
# sentinel. The runtime supplies the real generated certificate through
# helmValuesFrom; this catches charts that create a ConfigMap but never mount it.
cat > "$TMP/openmeter-ca-values.yaml" <<'YAML'
caRootCertificates:
  welkin-clickhouse: |
    -----BEGIN CERTIFICATE-----
    RENDER_ONLY_NOT_A_REAL_CERTIFICATE
    -----END CERTIFICATE-----
YAML

helm template openmeter "${OPENMETER_REPO}/${OPENMETER_CHART}" --version "$OPENMETER_VERSION" \
  --kube-version "$KUBERNETES_VERSION" --namespace openmeter-system \
  -f "$TMP/openmeter-values.yaml" -f "$TMP/openmeter-ca-values.yaml" > "$TMP/openmeter-chart.yaml"
helm template collector "${COLLECTOR_REPO}/${COLLECTOR_CHART}" --version "$COLLECTOR_VERSION" \
  --kube-version "$KUBERNETES_VERSION" --namespace welkin-system -f "$TMP/collector-values.yaml" > "$TMP/collector-chart.yaml"
helm template economic "${COLLECTOR_REPO}/${COLLECTOR_CHART}" --version "$COLLECTOR_VERSION" \
  --kube-version "$KUBERNETES_VERSION" --namespace welkin-system -f "$TMP/economic-values.yaml" > "$TMP/economic-chart.yaml"
helm template archive "${COLLECTOR_REPO}/${COLLECTOR_CHART}" --version "$COLLECTOR_VERSION" \
  --kube-version "$KUBERNETES_VERSION" --namespace welkin-system -f "$TMP/archive-values.yaml" > "$TMP/archive-chart.yaml"
helm template strimzi "${STRIMZI_REPO}/${STRIMZI_CHART}" --version "$STRIMZI_VERSION" \
  --kube-version "$KUBERNETES_VERSION" --namespace welkin-system > "$TMP/strimzi-chart.yaml"
helm template kyverno "${KYVERNO_REPO}/${KYVERNO_CHART}" --version "$KYVERNO_VERSION" \
  --kube-version "$KUBERNETES_VERSION" --namespace kyverno -f "$TMP/kyverno-values.yaml" > "$TMP/kyverno-chart.yaml"

# Disposable operators are installed through Flux because their charts create
# cluster-scoped RBAC. Render the exact pinned charts before cluster creation so
# their privileged resources and the values consumed by their HelmReleases are checked.
helm repo add altinity https://helm.altinity.com --force-update >/dev/null
helm repo add cnpg https://cloudnative-pg.github.io/charts --force-update >/dev/null
helm template clickhouse altinity/clickhouse --version 0.3.13 \
  --kube-version "$KUBERNETES_VERSION" --namespace openmeter-system \
  -f genus-e2e/fixtures/clickhouse-values.yaml > "$TMP/clickhouse-chart.yaml"
bash genus-e2e/check-clickhouse-access-control.sh "$TMP/clickhouse-chart.yaml"
has 'serviceTemplate: clickhouse-service' "$TMP/clickhouse-chart.yaml"
has '- name: "clickhouse-service"' "$TMP/clickhouse-chart.yaml"
has 'name: tcp-secure' "$TMP/clickhouse-chart.yaml"
has 'port: 9440' "$TMP/clickhouse-chart.yaml"
has 'targetPort: 9440' "$TMP/clickhouse-chart.yaml"
helm template cnpg cnpg/cloudnative-pg --version 0.29.2 \
  --kube-version "$KUBERNETES_VERSION" --namespace cnpg-system > "$TMP/cnpg-chart.yaml"

has 'app.kubernetes.io/instance: collector' "$TMP/collector-chart.yaml"
has 'app.kubernetes.io/instance: economic' "$TMP/economic-chart.yaml"
has 'app.kubernetes.io/instance: archive' "$TMP/archive-chart.yaml"
has 'app.kubernetes.io/instance: openmeter' "$TMP/openmeter-chart.yaml"
has 'name: prepare-ca-bundle' "$TMP/openmeter-chart.yaml"
has 'mountPath: /etc/ssl/certs/ca-certificates.crt' "$TMP/openmeter-chart.yaml"
has 'name: openmeter-ca-certificates' "$TMP/openmeter-chart.yaml"
has 'name: validatingpolicies.policies.kyverno.io' "$TMP/kyverno-chart.yaml"
has 'name: mutatingpolicies.policies.kyverno.io' "$TMP/kyverno-chart.yaml"
has 'kind: ClusterRoleBinding' "$TMP/clickhouse-chart.yaml"
has 'kind: ClusterRoleBinding' "$TMP/cnpg-chart.yaml"
has '"helm.sh/hook": pre-install,pre-upgrade' "$TMP/clickhouse-chart.yaml"
has 'app.kubernetes.io/version: "0.27.2"' "$TMP/clickhouse-chart.yaml"
has 'app.kubernetes.io/name: operator' "$TMP/clickhouse-chart.yaml"
has 'app.kubernetes.io/instance: clickhouse' "$TMP/clickhouse-chart.yaml"
has 'version: "0.3.13"' genus-e2e/fixtures/clickhouse-operator.yaml
has 'version: "0.29.2"' genus-e2e/fixtures/cnpg-operator.yaml

if grep -E -i 'bitnami|altinity|bitnamilegacy' "$TMP/openmeter-chart.yaml"; then
  fail "OpenMeter chart still renders bundled or legacy stateful dependencies"
fi
if grep -q 'kind: StatefulSet' "$TMP/openmeter-chart.yaml"; then
  fail "OpenMeter chart still renders a bundled stateful dependency"
fi

printf '== Assemble the exact Flux Kustomize artifact ==\n'
mkdir -p "$ARTIFACT_DIR/foundation" "$ARTIFACT_DIR/infra" "$ARTIFACT_DIR/apps"
cp -R "$TMP/render/kyverno" "$TMP/render/strimzi" "$ARTIFACT_DIR/foundation/"
cp -R "$TMP/render/openmeter" "$TMP/render/collector" "$TMP/render/economic" "$TMP/render/archive" "$ARTIFACT_DIR/apps/"
cp -R platform/infra/foundation/. "$ARTIFACT_DIR/foundation/"
mkdir -p "$ARTIFACT_DIR/infra/resources"
cp -R platform/infra/resources/. "$ARTIFACT_DIR/infra/resources/"

for stage in foundation infra apps; do
  # Timoni emits plain YAML files in one directory per instance. Kustomize's
  # recursive autodetect only discovers paths; create a Kustomization in each
  # leaf directory before composing the stage-level resources.
  while IFS= read -r dir; do
    [[ "$dir" == "$ARTIFACT_DIR/$stage" ]] && continue
    (cd "$dir" && kustomize create --autodetect)
  done < <(find "$ARTIFACT_DIR/$stage" -type f \( -name '*.yaml' -o -name '*.yml' \) -printf '%h\n' | sort -u)
  (cd "$ARTIFACT_DIR/$stage" && kustomize create --autodetect)
  cp "platform/release/$stage/kustomization.yaml" "$ARTIFACT_DIR/$stage/kustomization.yaml"
  if [[ -d "platform/release/$stage/patches" ]]; then
    cp -R "platform/release/$stage/patches" "$ARTIFACT_DIR/$stage/"
  fi
done

for stage in foundation infra apps; do
  kustomize build "$ARTIFACT_DIR/$stage" > "$TMP/$stage.yaml"
done

mapfile -t chart_sources < <(find "$ARTIFACT_DIR" -type f -name 'source.toolkit.fluxcd.io_v1_ocirepository_*.yaml' | sort)
[[ "${#chart_sources[@]}" -eq 6 ]] || fail "expected six immutable chart sources, found ${#chart_sources[@]}"
if grep -Eq 'semver:|tag:' "$TMP/foundation.yaml" "$TMP/apps.yaml"; then
  fail "mutable Helm chart selector remains in release artifact"
fi
digest_count="$(grep -hEc '^    digest: sha256:[0-9a-f]{64}$' "$TMP/foundation.yaml" "$TMP/apps.yaml" | awk '{sum += $1} END {print sum+0}')"
[[ "$digest_count" -eq 6 ]] || fail "expected six digest-pinned chart sources, found $digest_count"

for ns in kyverno welkin-system openmeter-system; do
  grep -A2 -q "^  name: $ns$" "$TMP/foundation.yaml" || fail "foundation artifact missing namespace $ns"
done
has 'welkin-openmeter-ca-values' "$ARTIFACT_DIR/apps"
has 'welkin-openmeter-runtime' "$ARTIFACT_DIR/apps"
has 'saslPassword: ""' "$ARTIFACT_DIR/apps"
if grep -R -Fq 'dev-key' "$ARTIFACT_DIR"; then
  fail "development API key fallback leaked into artifact"
fi
if grep -R -E -i 'minio|s3mock|bitnamilegacy|bitnami/' "$ARTIFACT_DIR"; then
  fail "test-only object storage fixture or legacy Bitnami dependency leaked into release artifact"
fi

printf '== Deterministic Timoni OCI artifact build ==\n'
timoni artifact build -f "$ARTIFACT_DIR" -t preflight -o "$TMP/one.oci.tar"
timoni artifact build -f "$ARTIFACT_DIR" -t preflight -o "$TMP/two.oci.tar"
cmp -s "$TMP/one.oci.tar" "$TMP/two.oci.tar" || fail "identical release inputs produced different OCI archives"
sha256sum "$TMP/one.oci.tar"

echo "PASS: native Timoni render, upstream chart validation, immutable Kustomize composition and reproducible OCI artifact"
echo "Artifact directory: $ARTIFACT_DIR"
