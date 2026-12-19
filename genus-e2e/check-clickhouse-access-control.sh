#!/usr/bin/env bash
set -euo pipefail

rendered="${1:?usage: check-clickhouse-access-control.sh <rendered-helm-output>}"
[[ -s "$rendered" ]] || { echo "FAIL: rendered ClickHouse chart is empty: $rendered" >&2; exit 1; }

awk '
  /^[[:space:]]+[[:alnum:]_.-]+\/access_management:/ {
    path = $1
    sub(/\/access_management:.*/, "", path)
    access_management[path] = 1
  }
  /^[[:space:]]+[[:alnum:]_.-]+\/grants\/query:/ {
    path = $1
    sub(/\/grants\/query:.*/, "", path)
    grants[path] = 1
  }
  END {
    failed = 0
    for (user in access_management) {
      if (grants[user]) {
        printf "FAIL: rendered ClickHouse user %s combines access_management with grants\n", user > "/dev/stderr"
        failed = 1
      }
    }
    exit failed
  }
' "$rendered"

echo "PASS: rendered ClickHouse users have compatible access-control settings"
