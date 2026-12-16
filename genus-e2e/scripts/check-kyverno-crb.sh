#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
policy="$ROOT/platform/infra/resources/kyverno/policies.kyverno.io_v1_validatingpolicy_restrict-clusterrolebindings.yaml"
resource="$ROOT/genus-e2e/kyverno/crb/resource.yaml"
fixtures="$ROOT/genus-e2e/kyverno/crb"

assert_policy_violation() {
  local actor="$1" output
  if output="$(kyverno apply "$policy" --resource "$resource" --userinfo "$fixtures/userinfo-$actor.yaml" --warnings-as-errors 2>&1)"; then
    echo "FAIL: $actor ServiceAccount did not violate the ClusterRoleBinding policy" >&2
    exit 1
  fi
  if ! grep -Fq 'ClusterRoleBindings may only be created by flux-system / kyverno' <<< "$output"; then
    printf '%s\n' "$output" >&2
    echo "FAIL: $actor policy evaluation failed for an unexpected reason" >&2
    exit 1
  fi
  echo "PASS: non-platform actor $actor violates the ClusterRoleBinding policy"
}

assert_exempt() {
  local actor="$1" output
  output="$(kyverno apply "$policy" --resource "$resource" --userinfo "$fixtures/userinfo-$actor.yaml" --warnings-as-errors 2>&1)"
  grep -Eq 'skip: 1[[:space:]]*$' <<< "$output" || {
    printf '%s\n' "$output" >&2
    echo "FAIL: platform actor $actor was not excluded" >&2
    exit 1
  }
  echo "PASS: platform actor $actor is exempt"
}

assert_policy_violation outsider
assert_exempt flux
assert_exempt kyverno
