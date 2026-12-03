#!/usr/bin/env bash
set -euo pipefail

name="${1:?usage: wait-for-flux-kustomization.sh NAME [TIMEOUT_SECONDS]}"
timeout_seconds="${2:-900}"
[[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]]
deadline=$((SECONDS + timeout_seconds))

while (( SECONDS < deadline )); do
  condition="$(kubectl -n flux-system get kustomization "$name" -o json | jq -r '
    (.status.conditions // []) as $conditions |
    ([$conditions[] | select(.type == "Ready")][0] // {}) as $ready |
    ([$conditions[] | select(.type == "Stalled")][0] // {}) as $stalled |
    [$ready.status // "", $ready.reason // "", $ready.message // "",
     $stalled.status // "", $stalled.reason // "", $stalled.message // ""] | @tsv
  ')"
  IFS=$'\t' read -r status reason message stalled_status stalled_reason stalled_message <<< "$condition"

  if [[ "$stalled_status" == True ]]; then
    printf 'Flux Kustomization %s is Stalled (%s): %s\n' "$name" "$stalled_reason" "$stalled_message" >&2
    exit 1
  fi

  case "$status:$reason" in
    True:*)
      echo "Flux Kustomization $name is Ready"
      exit 0
      ;;
    False:Progressing|False:ProgressingWithRetry|:)
      ;;
    False:*)
      printf 'Flux Kustomization %s failed (%s): %s\n' "$name" "$reason" "$message" >&2
      exit 1
      ;;
  esac
  sleep 5
done

kubectl -n flux-system get kustomization "$name" -o yaml >&2
echo "Timed out waiting for Flux Kustomization $name after ${timeout_seconds}s" >&2
exit 1
