#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat >"$TMP/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail

if [[ " $* " == *" describe kustomization "* ]]; then
  echo "mock Flux Kustomization diagnostics"
elif [[ " $* " == *" get kustomization "* ]]; then
  case "${MOCK_MODE:-retry}" in
    retry)
      count=0
      [[ ! -f "$MOCK_COUNT_FILE" ]] || count="$(cat "$MOCK_COUNT_FILE")"
      printf '%s' "$((count + 1))" >"$MOCK_COUNT_FILE"
      if (( count == 0 )); then
        printf '%s\n' '{"status":{"conditions":[{"type":"Ready","status":"False","reason":"HealthCheckFailed","message":"health check is still retrying"}]}}'
      else
        printf '%s\n' '{"status":{"conditions":[{"type":"Ready","status":"True","reason":"ReconciliationSucceeded","message":"applied successfully"}]}}'
      fi
      ;;
    stalled)
      printf '%s\n' '{"status":{"conditions":[{"type":"Ready","status":"False","reason":"HealthCheckFailed","message":"terminal failure"},{"type":"Stalled","status":"True","reason":"Invalid","message":"spec is invalid"}]}}'
      ;;
    *)
      echo "unexpected mock mode: $MOCK_MODE" >&2
      exit 2
      ;;
  esac
else
  echo "unexpected kubectl invocation: $*" >&2
  exit 2
fi
MOCK

cat >"$TMP/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$TMP/kubectl" "$TMP/sleep"

export PATH="$TMP:$PATH"
export MOCK_COUNT_FILE="$TMP/count"

bash "$ROOT/genus-e2e/scripts/wait-for-flux-kustomization.sh" retry-test 5

if output="$(MOCK_MODE=stalled bash "$ROOT/genus-e2e/scripts/wait-for-flux-kustomization.sh" stalled-test 5 2>&1)"; then
  echo "FAIL: Stalled Kustomization unexpectedly passed" >&2
  exit 1
fi
grep -Fq 'is Stalled (Invalid): spec is invalid' <<<"$output" || {
  printf '%s\n' "$output" >&2
  echo "FAIL: Stalled Kustomization did not report its terminal condition" >&2
  exit 1
}

echo "PASS: Flux wait honors retryable Ready=False and terminal Stalled conditions"
