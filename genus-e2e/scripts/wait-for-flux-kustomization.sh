#!/usr/bin/env bash
set -euo pipefail

name="${1:?usage: wait-for-flux-kustomization.sh NAME [TIMEOUT_SECONDS]}"
timeout_seconds="${2:-900}"
[[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]]
deadline=$((SECONDS + timeout_seconds))
last_status=""
last_reason=""
last_message=""

while (( SECONDS < deadline )); do
  condition="$(kubectl -n flux-system get kustomization "$name" -o json | jq -r '
    (.metadata.generation // -1 | tostring) as $generation |
    (.status.observedGeneration // -1 | tostring) as $observed_generation |
    (.status.conditions // []) as $conditions |
    ([$conditions[] | select(.type == "Ready")][0] // {}) as $ready |
    ([$conditions[] | select(.type == "Stalled")][0] // {}) as $stalled |
    [$ready.status // "", $ready.reason // "", $ready.message // "",
     $stalled.status // "", $stalled.reason // "", $stalled.message // "",
     $generation, $observed_generation] | join("\u001f")
  ')"
  IFS=$'\x1f' read -r status reason message stalled_status stalled_reason stalled_message generation observed_generation <<< "$condition"
  last_status="$status"
  last_reason="$reason"
  last_message="$message"

  if [[ "$stalled_status" == True && "$observed_generation" == "$generation" ]]; then
    printf 'Flux Kustomization %s is Stalled (%s): %s\n' "$name" "$stalled_reason" "$stalled_message" >&2
    exit 1
  fi

  if [[ "$status" == True && "$observed_generation" == "$generation" ]]; then
    echo "Flux Kustomization $name is Ready"
    exit 0
  fi
  sleep 5
done

kubectl -n flux-system describe kustomization "$name" >&2 ||
  kubectl -n flux-system get kustomization "$name" -o yaml >&2 || true
printf 'Timed out waiting for Flux Kustomization %s after %ss (last Ready: %s/%s): %s\n' \
  "$name" "$timeout_seconds" "${last_status:-unknown}" "${last_reason:-unknown}" \
  "${last_message:-no Ready condition observed}" >&2
exit 1
