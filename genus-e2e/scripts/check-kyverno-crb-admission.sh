#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
resource="$ROOT/genus-e2e/kyverno/crb/resource.yaml"
message='ClusterRoleBindings may only be created by flux-system / kyverno'

assert_denied() {
  local actor="$1" output
  if output="$(kubectl --as="$actor" --as-group=system:masters create --dry-run=server -f "$resource" 2>&1)"; then
    echo "FAIL: live admission allowed non-platform actor $actor to create a ClusterRoleBinding" >&2
    exit 1
  fi
  grep -Fq "$message" <<<"$output" || {
    printf '%s\n' "$output" >&2
    echo "FAIL: live admission denied $actor for a reason other than the intended policy" >&2
    exit 1
  }
  echo "PASS: live admission denied non-platform actor $actor"
}

assert_exempt() {
  local actor="$1"
  kubectl --as="$actor" --as-group=system:masters create --dry-run=server -f "$resource" >/dev/null
  echo "PASS: live admission exempted platform actor $actor"
}

assert_denied system:serviceaccount:default:untrusted
assert_exempt system:serviceaccount:flux-system:kustomize-controller
assert_exempt system:serviceaccount:flux-system:helm-controller
assert_exempt system:serviceaccount:kyverno:kyverno-admission-controller
