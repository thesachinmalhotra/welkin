#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail(){ echo "FAIL: $*" >&2; exit 1; }
require_cmd(){ command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"; }
has(){ grep -R -Fq -- "$1" "$2" || fail "missing '$1' in ${2#$ROOT/}"; }
not_has(){ grep -R -Fq -- "$1" "$2" && fail "forbidden '$1' found in ${2#$ROOT/}" || true; }

for cmd in bash git timoni kustomize actionlint; do require_cmd "$cmd"; done
not_has 'archive_has_event(){' certification-e2e/t5-archive-outage.sh
git diff --check
for f in certification-e2e/t5-archive-outage.sh certification-e2e/t5-kafka-probes.sh certification-e2e/t5-static-network-audit.sh; do
  bash -n "$f" || fail "shell syntax failed: $f"
done
actionlint .github/workflows/build.yaml .github/workflows/t5-archive-outage.yaml

WORKFLOW=.github/workflows/t5-archive-outage.yaml
T5=certification-e2e/t5-archive-outage.sh
PROBES=certification-e2e/t5-kafka-probes.sh
has 'workflow_dispatch:' "$WORKFLOW"
not_has 'source-watcher' "$WORKFLOW"
not_has 'ExternalArtifact' "$WORKFLOW"
not_has 'ArtifactGenerator' "$WORKFLOW"
has 'timoni artifact digest' "$WORKFLOW"
has 'layerSelector:' clusters/dev/ocirepo.yaml
has 'ref:' clusters/dev/ocirepo.yaml
has 'digest: REPLACE_WITH_PINNED_DIGEST' clusters/dev/ocirepo.yaml

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

printf '== Timoni bundle validation and native output-dir render ==\n'
timoni bundle vet -f platform/welkin.bundle.cue --runtime-from-env
timoni bundle build -f platform/welkin.bundle.cue --runtime-from-env --output-dir "$TMP/render"
for instance in kyverno strimzi postgres openmeter collector archive minio; do
  [[ -d "$TMP/render/$instance" ]] || fail "missing rendered Timoni instance: $instance"
done
[[ ! -e "$TMP/render/infra" ]] || fail "custom infra Timoni instance still rendered"

printf '== Build the exact Flux Kustomize stage layout ==\n'
mkdir -p "$TMP/artifact/foundation" "$TMP/artifact/infra" "$TMP/artifact/apps"
cp -R "$TMP/render/kyverno" "$TMP/render/strimzi" "$TMP/render/postgres" "$TMP/render/minio" "$TMP/artifact/foundation/"
cp -R "$TMP/render/openmeter" "$TMP/render/collector" "$TMP/render/archive" "$TMP/artifact/apps/"
cp -R platform/infra/foundation/. "$TMP/artifact/foundation/"
cp -R platform/infra/resources/. "$TMP/artifact/infra/"
cat > "$TMP/artifact/foundation/welkin-secrets.yaml" <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: welkin-preflight-placeholder
  namespace: flux-system
type: Opaque
data: {}
EOF

for stage in foundation infra apps; do
  (cd "$TMP/artifact/$stage" && kustomize create --autodetect --recursive)
  kustomize build "$TMP/artifact/$stage" > "$TMP/$stage.yaml"
done

for ns in kyverno welkin-system openmeter-system; do
  grep -A2 -q "^  name: $ns$" "$TMP/foundation.yaml" || fail "foundation artifact missing namespace $ns"
done
for instance in welkin-postgres-values welkin-openmeter-values; do
  has "$instance" "$TMP/render"
done
not_has 'dev-key' "$TMP/render"
not_has 'password: application' "$TMP/render"

printf '== Native network and dependency contract ==\n'
bash certification-e2e/t5-static-network-audit.sh
printf 'PASS: Timoni output-dir render, native Kustomize stages, and T5 preflight\n'