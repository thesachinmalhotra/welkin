#!/usr/bin/env bash
set -euo pipefail
NS_WELKIN=welkin-system
NS_ECON=openmeter-system
COLLECTOR_URL=http://127.0.0.1:18080/api/v1/events
EVENT_COUNT=80
CONCURRENCY=8
GENUS_E2E_ARTIFACT_DIR="${GENUS_E2E_ARTIFACT_DIR:-/tmp/genus-e2e}"
mkdir -p "$GENUS_E2E_ARTIFACT_DIR"
source "$(dirname "$BASH_SOURCE")/probes.sh"

PASS=0
COLLECTOR_PID=0
OPENMETER_PID=0
S3_PID=0
OUTAGE_ACTIVE=0
RUN_ID="$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
RUN_STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)"
S3_REPLICAS="$(kubectl get deploy/s3mock -n "$NS_WELKIN" -o jsonpath='{.spec.replicas}')"
OPENMETER_TOKEN="$(kubectl get secret welkin-openmeter-token -n "$NS_WELKIN" -o jsonpath='{.data.OPENMETER_API_KEY}' | base64 -d)"
ARCHIVE_ACCESS_KEY_ID="$(kubectl get secret welkin-archive-s3 -n "$NS_WELKIN" -o jsonpath='{.data.ARCHIVE_ACCESS_KEY_ID}' | base64 -d)"
ARCHIVE_SECRET_ACCESS_KEY="$(kubectl get secret welkin-archive-s3 -n "$NS_WELKIN" -o jsonpath='{.data.ARCHIVE_SECRET_ACCESS_KEY}' | base64 -d)"
export OPENMETER_TOKEN ARCHIVE_ACCESS_KEY_ID ARCHIVE_SECRET_ACCESS_KEY
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1" >&2; exit 1; }
timestamp() { date -u +%Y-%m-%dT%H:%M:%S.%NZ; }

start_collector() {
  kubectl port-forward --address 127.0.0.1 -n "$NS_WELKIN" svc/openmeter-collector 18080:8080 >"$GENUS_E2E_ARTIFACT_DIR/collector.log" 2>&1 &
  COLLECTOR_PID=$!
  for _ in {1..30}; do
    kill -0 "$COLLECTOR_PID" 2>/dev/null || return 1
    [[ "$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "$COLLECTOR_URL" 2>/dev/null || true)" == 405 ]] && return 0
    sleep 1
  done
  return 1
}
start_openmeter() {
  kubectl port-forward --address 127.0.0.1 -n "$NS_ECON" svc/openmeter-api 18888:80 >"$GENUS_E2E_ARTIFACT_DIR/openmeter.log" 2>&1 &
  OPENMETER_PID=$!
  for _ in {1..30}; do
    kill -0 "$OPENMETER_PID" 2>/dev/null || return 1
    [[ "$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $OPENMETER_TOKEN" http://127.0.0.1:18888/api/v1/events 2>/dev/null || true)" == 200 ]] && return 0
    sleep 1
  done
  return 1
}
start_s3() {
  kubectl port-forward --address 127.0.0.1 -n "$NS_WELKIN" svc/s3mock 19000:9090 >"$GENUS_E2E_ARTIFACT_DIR/s3mock.log" 2>&1 &
  S3_PID=$!
  for _ in {1..30}; do
    kill -0 "$S3_PID" 2>/dev/null || return 1
    curl -fsS --max-time 3 http://127.0.0.1:19000/actuator/health >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
stop_pid() { if [[ "$1" -gt 0 ]]; then kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; fi; }
s3_up() {
  local desired ready endpoints
  desired="$(kubectl get deploy/s3mock -n "$NS_WELKIN" -o jsonpath='{.spec.replicas}')" || return 1
  ready="$(kubectl get deploy/s3mock -n "$NS_WELKIN" -o jsonpath='{.status.readyReplicas}')" || return 1
  endpoints="$(kubectl get endpointslice -n "$NS_WELKIN" -l kubernetes.io/service-name=s3mock -o jsonpath='{.items[*].endpoints[*].addresses[*]}')" || return 1
  [[ "$desired" =~ ^[1-9][0-9]*$ && "$ready" == "$desired" && -n "$endpoints" ]]
}
s3_down() {
  local replicas endpoints
  replicas="$(kubectl get deploy/s3mock -n "$NS_WELKIN" -o jsonpath='{.spec.replicas}')" || return 1
  endpoints="$(kubectl get endpointslice -n "$NS_WELKIN" -l kubernetes.io/service-name=s3mock -o jsonpath='{.items[*].endpoints[*].addresses[*]}')" || return 1
  [[ "$replicas" == 0 && -z "$endpoints" ]]
}
restore_s3() {
  [[ "$OUTAGE_ACTIVE" == 1 ]] || return 0
  kubectl scale deploy/s3mock -n "$NS_WELKIN" --current-replicas=0 --replicas="$S3_REPLICAS" >/dev/null
  wait_until 90 s3_up || return 1
  OUTAGE_ACTIVE=0
}
cleanup() {
  local status=$?
  trap - EXIT
  restore_s3 || status=1
  stop_pid "$S3_PID"; stop_pid "$OPENMETER_PID"; stop_pid "$COLLECTOR_PID"
  stop_kafka_probe
  exit "$status"
}
trap cleanup EXIT

post_events() {
  python3 - "$COLLECTOR_URL" "$RUN_ID" "$1" "$2" "$CONCURRENCY" "$3" <<'PY'
import concurrent.futures, datetime, json, sys, urllib.error, urllib.request
url, run_id, label = sys.argv[1:4]
count, workers, path = int(sys.argv[4]), int(sys.argv[5]), sys.argv[6]
events=[]
for i in range(1,count+1):
    event_id=f"genus-{run_id}-{label}-{i:04d}"
    event={"specversion":"1.0","id":event_id,"source":"genus-e2e","type":"test.genus.e2e",
           "time":datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z"),
           "subject":f"{label}-{i}","data":{"scenario":label,"sequence":i}}
    events.append((event_id,json.dumps(event,separators=(",",":")).encode()))
def post(item):
    event_id,body=item
    request=urllib.request.Request(url,data=body,headers={"Content-Type":"application/json"},method="POST")
    try:
        with urllib.request.urlopen(request,timeout=30) as response:
            if response.status != 204: raise RuntimeError(f"{event_id}: expected 204, got {response.status}")
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"{event_id}: HTTP {error.code}: {error.read().decode(errors='replace')}") from error
    return event_id
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    accepted=list(pool.map(post,events))
open(path,"w").write("\n".join(accepted)+"\n")
print(f"accepted {len(accepted)} events at concurrency {workers}")
PY
}
probe_denied() {
  local label=$1 ips=$2 port=$3 pod output cmd
  pod="genus-deny-$label-$(date +%s)"
  cmd="echo PROBE_STARTED; for ip in $ips; do if nc -z -w 5 \"\$ip\" '$port'; then echo PROBE_CONNECTED:\$ip; exit 0; fi; done; echo PROBE_BLOCKED; exit 42"
  if output="$(kubectl run "$pod" --rm -i --quiet --restart=Never -n "$NS_ECON" \
      --labels=app.kubernetes.io/name=openmeter --image=busybox:1.36.1 --command -- sh -c "$cmd" 2>&1)"; then
    fail "OpenMeter unexpectedly reached $label backend on port $port"
  fi
  echo "$output" >"$GENUS_E2E_ARTIFACT_DIR/$label-network.log"
  grep -q PROBE_BLOCKED <<<"$output" || fail "network probe did not reach its policy assertion"
  pass "OpenMeter egress denied to $label backend IPs on port $port"
}
hubble_denies() {
  local cilium_pods pod
  read -r -a cilium_pods <<<"$(kubectl get pods -n kube-system -l k8s-app=cilium -o jsonpath='{.items[*].metadata.name}')"
  [[ "${#cilium_pods[@]}" -gt 0 ]] || fail "Cilium agent pods not found for Hubble CLI"
  : >"$GENUS_E2E_ARTIFACT_DIR/hubble-s3-dropped.jsonl"
  : >"$GENUS_E2E_ARTIFACT_DIR/hubble-kafka-dropped.jsonl"
  for pod in "${cilium_pods[@]}"; do
    kubectl exec -n kube-system "$pod" -- hubble observe --since 5m \
      --from-namespace "$NS_ECON" --verdict DROPPED --port 9090 -o json >>"$GENUS_E2E_ARTIFACT_DIR/hubble-s3-dropped.jsonl"
    kubectl exec -n kube-system "$pod" -- hubble observe --since 5m \
      --from-namespace "$NS_ECON" --verdict DROPPED --port 9093 -o json >>"$GENUS_E2E_ARTIFACT_DIR/hubble-kafka-dropped.jsonl"
  done
  python3 - "$GENUS_E2E_ARTIFACT_DIR/hubble-s3-dropped.jsonl" "$GENUS_E2E_ARTIFACT_DIR/hubble-kafka-dropped.jsonl" "$S3_BACKEND_IPS" "$KAFKA_BACKEND_IPS" <<'PY'
import json,sys
for path,ips,port in ((sys.argv[1],set(sys.argv[3].split(',')),9090),(sys.argv[2],set(sys.argv[4].split(',')),9093)):
    matched=False
    for line in open(path):
        try: item=json.loads(line)
        except json.JSONDecodeError: continue
        flow=item.get("flow",item)
        dest=flow.get("destination") or flow.get("Destination") or {}
        dest_ip=dest.get("ip") or dest.get("IP") or []
        if isinstance(dest_ip,str): dest_ip=[dest_ip]
        dest_port=dest.get("port") or dest.get("Port")
        verdict=flow.get("verdict") or flow.get("Verdict")
        if str(dest_port) == str(port) and ips.intersection(dest_ip) and verdict == "DROPPED":
            matched=True
            break
    if not matched: raise SystemExit(f"no Hubble DROPPED flow to expected backend IP(s) {sorted(ips)} on port {port}")
PY
  pass "Hubble confirmed policy drops to the S3Mock and Kafka backends"
}
write_evidence() {
  python3 - "$GENUS_E2E_ARTIFACT_DIR/certification.json" <<'PY'
import json,os,sys,subprocess
def ids(path): return [x.strip() for x in open(path) if x.strip()]
data={
 "suite":"Genus E2E","result":"PASS","artifact_sha":os.getenv("GITHUB_SHA",""),
 "run_id":os.environ["RUN_ID"],"started_at":os.environ["RUN_STARTED_AT"],
 "cluster_context":subprocess.check_output(["kubectl","config","current-context"],text=True).strip(),
 "environment":{"kubernetes":"1.32.8","cilium":"1.17.16","flux":"2.7.5","strimzi":"0.45.2","kafka":"3.9.2","cnpg_chart":"0.29.2","clickhouse_chart":"0.3.13"},
 "load":{"baseline":len(ids(os.environ["BASELINE_IDS"])),"outage":len(ids(os.environ["OUTAGE_IDS"])),"concurrency":8},
 "event_ids":{"baseline":ids(os.environ["BASELINE_IDS"]),"outage":ids(os.environ["OUTAGE_IDS"])},
 "archive_lag":{"baseline":int(os.environ["BASELINE_LAG"]),"during_outage":int(os.environ["LAG_DURING"]),"after_recovery":int(os.environ["LAG_AFTER"])},
 "timeline":{"outage_started":os.environ["OUTAGE_STARTED"],"outage_confirmed":os.environ["OUTAGE_CONFIRMED"],"events_accepted":os.environ["OUTAGE_ACCEPTED"],"storage_recovered":os.environ["STORAGE_RECOVERED"],"archived":os.environ["ARCHIVED"]},
 "checks":{"collector_204":True,"all_ids_in_kafka":True,"all_ids_in_openmeter":True,"all_ids_in_parquet":True,
 "archive_lag_zero_before_and_after":True,"archive_lag_at_least_outage_count":True,"storage_endpoints_empty_before_stress":True,
 "openmeter_s3_and_kafka_9093_denied":True,"hubble_drops_observed":True}
}
json.dump(data,open(sys.argv[1],"w"),indent=2,sort_keys=True)
PY
}

[[ "$S3_REPLICAS" =~ ^[1-9][0-9]*$ ]] || fail "S3Mock must start with positive replicas"
[[ -n "$OPENMETER_TOKEN" && -n "$ARCHIVE_ACCESS_KEY_ID" && -n "$ARCHIVE_SECRET_ACCESS_KEY" ]] || fail "runtime credentials missing"
s3_up || fail "S3Mock not healthy"
start_kafka_probe
start_collector || fail "Collector not reachable"
start_openmeter || fail "OpenMeter API not reachable"
start_s3 || fail "S3Mock not reachable"
pass "all service preconditions ready"

S3_BACKEND_IPS="$(kubectl get endpointslice -n "$NS_WELKIN" -l kubernetes.io/service-name=s3mock -o json | jq -r '.items[].endpoints[]?.addresses[]?' | sort -u | paste -sd, -)"
KAFKA_BACKEND_IPS="$(kubectl get endpointslice -n "$NS_WELKIN" -l kubernetes.io/service-name=welkin-kafka-kafka-bootstrap -o json | jq -r '.items[].endpoints[]?.addresses[]?' | sort -u | paste -sd, -)"
[[ -n "$S3_BACKEND_IPS" && -n "$KAFKA_BACKEND_IPS" ]] || fail "cannot resolve backend IPs for denied destinations"
probe_denied s3mock "${S3_BACKEND_IPS//,/ }" 9090
probe_denied kafka "${KAFKA_BACKEND_IPS//,/ }" 9093
hubble_denies
if kubectl get clusterrolebinding -o json | jq -e --arg ns "$NS_ECON" 'any(.items[]; any(.subjects[]?; .namespace==$ns))' >/dev/null; then
  fail "OpenMeter namespace has a ClusterRoleBinding"
fi
pass "OpenMeter has no ClusterRoleBinding"

BASELINE_IDS="$GENUS_E2E_ARTIFACT_DIR/baseline-ids.txt"
OUTAGE_IDS="$GENUS_E2E_ARTIFACT_DIR/outage-ids.txt"
ALL_EVENT_IDS_FILE="$GENUS_E2E_ARTIFACT_DIR/all-ids.txt"
export RUN_ID RUN_STARTED_AT BASELINE_IDS OUTAGE_IDS
post_events baseline 5 "$BASELINE_IDS"
ALL_EVENT_IDS_FILE="$BASELINE_IDS"; export ALL_EVENT_IDS_FILE
wait_until 60 kafka_has_all_events || fail "baseline events missing from Kafka"
wait_until 60 openmeter_has_all_events || fail "baseline events missing from OpenMeter"
wait_until 120 archive_has_all_events || fail "baseline events missing from Parquet"
BASELINE_LAG="$(kafka_archive_group_lag)" || fail "cannot read baseline consumer lag"
[[ "$BASELINE_LAG" == 0 ]] || fail "Archive not caught up before outage: $BASELINE_LAG"
pass "baseline events reached all three planes"

stop_pid "$S3_PID"; S3_PID=0
OUTAGE_STARTED="$(timestamp)"
kubectl scale deploy/s3mock -n "$NS_WELKIN" --current-replicas="$S3_REPLICAS" --replicas=0 >/dev/null
OUTAGE_ACTIVE=1
wait_until 30 s3_down || fail "S3Mock outage not established"
OUTAGE_CONFIRMED="$(timestamp)"
[[ "$(kubectl get deploy/s3mock -n "$NS_WELKIN" -o jsonpath='{.spec.replicas}')" == 0 ]] || fail "S3Mock replicas not zero"

post_events outage "$EVENT_COUNT" "$OUTAGE_IDS"
OUTAGE_ACCEPTED="$(timestamp)"
cat "$BASELINE_IDS" "$OUTAGE_IDS" >"$ALL_EVENT_IDS_FILE"
export ALL_EVENT_IDS_FILE
wait_until 90 kafka_has_all_events || fail "outage batch missing from Kafka"
wait_until 90 openmeter_has_all_events || fail "Economic did not process outage batch"
lag_at_least_target() { [[ "$(kafka_archive_group_lag)" -ge "$EVENT_COUNT" ]]; }
wait_until 90 lag_at_least_target || fail "Archive lag did not reach the 80-event backlog"
LAG_DURING="$(kafka_archive_group_lag)" || fail "cannot read outage lag"
[[ "$LAG_DURING" -ge "$EVENT_COUNT" ]] || fail "Archive lag below stress backlog"
s3_down || fail "S3Mock unexpectedly recovered during stress"
pass "80 events accepted and processed while Archive backpressured"

restore_s3 || fail "S3Mock recovery failed"
STORAGE_RECOVERED="$(timestamp)"
start_s3 || fail "S3Mock Service unavailable after recovery"
wait_until 240 archive_has_all_events || fail "not all 85 events archived"
ARCHIVED="$(timestamp)"
caught_up() { [[ "$(kafka_archive_group_lag)" == 0 ]]; }
wait_until 180 caught_up || fail "Archive did not drain after recovery"
LAG_AFTER="$(kafka_archive_group_lag)" || fail "cannot read final lag"
[[ "$LAG_AFTER" == 0 ]] || fail "Archive lag after recovery is $LAG_AFTER"
[[ "$OUTAGE_CONFIRMED" < "$OUTAGE_ACCEPTED" && "$STORAGE_RECOVERED" < "$ARCHIVED" ]] || fail "event/storage timeline invalid"

export BASELINE_LAG LAG_DURING LAG_AFTER OUTAGE_STARTED OUTAGE_CONFIRMED OUTAGE_ACCEPTED STORAGE_RECOVERED ARCHIVED
write_evidence
pass "all 85 events archived after recovery; consumer group returned to zero lag"
echo "== Genus E2E RESULT: $PASS checks passed =="
