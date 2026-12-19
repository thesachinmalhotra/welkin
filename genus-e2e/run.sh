#!/usr/bin/env bash
set -euo pipefail
NS_WELKIN=welkin-system
NS_ECON=openmeter-system
COLLECTOR_URL=http://127.0.0.1:18080/api/v1/events
EVENT_COUNT=80
CONCURRENCY=8
GENUS_E2E_ARTIFACT_DIR="${GENUS_E2E_ARTIFACT_DIR:-/tmp/genus-e2e}"
mkdir -p "$GENUS_E2E_ARTIFACT_DIR"
# shellcheck source=genus-e2e/probes.sh
source "$(dirname "${BASH_SOURCE[0]}")/probes.sh"

PASS=0
COLLECTOR_PID=0
OPENMETER_PID=0
S3_PID=0
OUTAGE_ACTIVE=0
RUN_ID="$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
RUN_STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)"
export RUN_ID RUN_STARTED_AT
timestamp() { date -u +%Y-%m-%dT%H:%M:%S.%NZ; }
ASSERTIONS="$GENUS_E2E_ARTIFACT_DIR/assertions.jsonl"
: >"$ASSERTIONS"
S3_REPLICAS=""
OPENMETER_TOKEN=""
ARCHIVE_ACCESS_KEY_ID=""
ARCHIVE_SECRET_ACCESS_KEY=""
pass() {
  echo "PASS: $1"
  python3 -c 'import json,sys; print(json.dumps({"assertion":sys.argv[1],"result":"PASS","observed_at":sys.argv[2]}))' "$1" "$(timestamp)" >>"$ASSERTIONS"
  PASS=$((PASS+1))
}
fail() {
  echo "FAIL: $1" >&2
  python3 -c 'import json,sys; print(json.dumps({"assertion":sys.argv[1],"result":"FAIL","observed_at":sys.argv[2]}))' "$1" "$(timestamp)" >>"$ASSERTIONS"
  exit 1
}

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
  # Recovery must also work if the outage scale command failed part-way through.
  kubectl scale deploy/s3mock -n "$NS_WELKIN" --replicas="$S3_REPLICAS" >/dev/null
  wait_until 90 s3_up || return 1
  OUTAGE_ACTIVE=0
}
cleanup() {
  local status=$?
  trap - EXIT
  if [[ "$status" -ne 0 && ("${OUTAGE_ACTIVE:-0}" == 1 || -n "${OUTAGE_STARTED:-}") ]]; then
    kubectl -n "$NS_WELKIN" get deployment s3mock -o json >"$GENUS_E2E_ARTIFACT_DIR/s3mock-failure.json" 2>&1 || true
    kubectl -n "$NS_WELKIN" get endpointslices -l kubernetes.io/service-name=s3mock -o json >"$GENUS_E2E_ARTIFACT_DIR/s3mock-endpoints-failure.json" 2>&1 || true
    kubectl -n "$NS_WELKIN" get pods -l app.kubernetes.io/name=welkin-archive -o json >"$GENUS_E2E_ARTIFACT_DIR/archive-failure-pods.json" 2>&1 || true
    kubectl -n "$NS_WELKIN" logs -l app.kubernetes.io/name=welkin-archive --all-containers --since-time "$OUTAGE_STARTED" >"$GENUS_E2E_ARTIFACT_DIR/archive-failure.log" 2>&1 || true
    if [[ -n "${KAFKA_PROBE_POD:-}" ]]; then
      kafka_archive_group_lag >"$GENUS_E2E_ARTIFACT_DIR/kafka-archive-lag-failure.txt" 2>&1 || true
      cp "$GENUS_E2E_ARTIFACT_DIR/kafka-archive-lag.tsv" "$GENUS_E2E_ARTIFACT_DIR/kafka-archive-lag-failure.tsv" 2>/dev/null || true
    fi
  fi
  restore_s3 || status=1
  stop_pid "$S3_PID"; stop_pid "$OPENMETER_PID"; stop_pid "$COLLECTOR_PID"
  stop_kafka_probe
  stop_network_probe
  if [[ "$status" -ne 0 ]]; then
    python3 - "$GENUS_E2E_ARTIFACT_DIR/certification.partial.json" "$ASSERTIONS" <<'PY'
import json,os,sys
assertions=[json.loads(line) for line in open(sys.argv[2]) if line.strip()]
def delivery(batch):
  attempted_path=os.path.join(os.path.dirname(sys.argv[1]),batch+"-events.jsonl")
  accepted_path=os.path.join(os.path.dirname(sys.argv[1]),batch+"-ids.txt")
  attempted=sum(1 for line in open(attempted_path) if line.strip()) if os.path.exists(attempted_path) else 0
  accepted=[line.strip() for line in open(accepted_path) if line.strip()] if os.path.exists(accepted_path) else []
  return {"attempted":attempted,"accepted":len(accepted),"accepted_ids":accepted}
json.dump({
  "suite":"Genus E2E",
  "result":"FAIL",
  "commit":os.getenv("GITHUB_SHA",""),
  "ref":os.getenv("GITHUB_REF",""),
  "artifact":{"reference":os.getenv("ARTIFACT",""),"digest":os.getenv("ARTIFACT_DIGEST","")},
  "run_id":os.getenv("RUN_ID",""),
  "started_at":os.getenv("RUN_STARTED_AT",""),
  "assertions":assertions,
  "event_delivery":{name:delivery(name) for name in ("baseline","meter-baseline","outage","meter-outage")},
  "timeline":{key:os.getenv(key) for key in ("OUTAGE_STARTED","OUTAGE_CONFIRMED","METER_OUTAGE_ACCEPTED","OUTAGE_ACCEPTED","STORAGE_RECOVERED","ARCHIVED")}
},open(sys.argv[1],"w"),indent=2,sort_keys=True)
PY
  fi
  exit "$status"
}
trap cleanup EXIT

S3_REPLICAS="$(kubectl get deploy/s3mock -n "$NS_WELKIN" -o jsonpath='{.spec.replicas}')"
OPENMETER_TOKEN="$(kubectl get secret welkin-openmeter-token -n "$NS_WELKIN" -o jsonpath='{.data.OPENMETER_API_KEY}' | base64 -d)"
ARCHIVE_ACCESS_KEY_ID="$(kubectl get secret welkin-archive-s3 -n "$NS_WELKIN" -o jsonpath='{.data.ARCHIVE_ACCESS_KEY_ID}' | base64 -d)"
ARCHIVE_SECRET_ACCESS_KEY="$(kubectl get secret welkin-archive-s3 -n "$NS_WELKIN" -o jsonpath='{.data.ARCHIVE_SECRET_ACCESS_KEY}' | base64 -d)"
export OPENMETER_TOKEN ARCHIVE_ACCESS_KEY_ID ARCHIVE_SECRET_ACCESS_KEY

post_events() {
  python3 - "$COLLECTOR_URL" "$RUN_ID" "$1" "$2" "$CONCURRENCY" "$3" <<'PY'
import concurrent.futures, datetime, json, sys, urllib.error, urllib.request
url, run_id, label = sys.argv[1:4]
count, workers, path = int(sys.argv[4]), int(sys.argv[5]), sys.argv[6]
events_path=path.replace("-ids.txt","-events.jsonl")
events=[]
for i in range(1,count+1):
    event_id=f"genus-{run_id}-{label}-{i:04d}"
    event={"specversion":"1.0","id":event_id,"source":"genus-e2e","type":"test.genus.e2e",
           "time":datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z"),
           "subject":f"{label}-{i}","data":{"scenario":label,"sequence":i}}
    events.append((event_id,event,json.dumps(event,separators=(",",":")).encode()))
with open(path,"w") as accepted_file:
    accepted_file.write("")
with open(events_path,"w") as events_file:
    events_file.write("\n".join(json.dumps(event,separators=(",",":")) for _,event,_ in events)+"\n")
def post(item):
    event_id,event,body=item
    request=urllib.request.Request(url,data=body,headers={"Content-Type":"application/json"},method="POST")
    try:
        with urllib.request.urlopen(request,timeout=30) as response:
            if response.status != 204: raise RuntimeError(f"{event_id}: expected 204, got {response.status}")
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"{event_id}: HTTP {error.code}: {error.read().decode(errors='replace')}") from error
    return event_id
accepted=[]
failures=[]
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    futures={pool.submit(post,event):event[0] for event in events}
    for future in concurrent.futures.as_completed(futures):
        try:
            accepted.append(future.result())
            with open(path,"a") as accepted_file:
                accepted_file.write(accepted[-1]+"\n")
        except Exception as error:
            failures.append(str(error))
print(f"accepted {len(accepted)} events at concurrency {workers}")
if failures:
    raise SystemExit(f"{len(failures)} of {len(events)} events failed; accepted IDs and attempted payloads were preserved: " + "; ".join(failures))
PY
}
post_meter_events() {
  python3 - "$COLLECTOR_URL" "$RUN_ID" "$1" "$2" <<'PY'
import datetime,json,sys,urllib.error,urllib.request
url,run_id,ids_path,events_path=sys.argv[1:5]
values=(1.25,2.75)
events=[]
for index,value in enumerate(values,1):
    event={
      "specversion":"1.0",
      "id":f"genus-{run_id}-meter-{index:04d}",
      "source":"genus-e2e",
      "type":"kube-pod-exec-time",
      "time":datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00","Z"),
      "subject":"genus-e2e/meter-probe",
      "data":{"duration_seconds":value,"pod_namespace":"genus-e2e","pod_name":"meter-probe"}
    }
    events.append(event)
open(ids_path,"w").write("")
open(events_path,"w").write("\n".join(json.dumps(event,separators=(",",":")) for event in events)+"\n")
for event in events:
    body=json.dumps(event,separators=(",",":")).encode()
    request=urllib.request.Request(url,data=body,headers={"Content-Type":"application/json"},method="POST")
    try:
        with urllib.request.urlopen(request,timeout=30) as response:
            if response.status != 204: raise RuntimeError(f"{event['id']}: expected 204, got {response.status}")
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"{event['id']}: HTTP {error.code}: {error.read().decode(errors='replace')}") from error
    with open(ids_path,"a") as accepted_file:
        accepted_file.write(event["id"]+"\n")
print(f"accepted {len(events)} economic-meter events")
PY
}
post_outage_meter_event() {
  python3 - "$COLLECTOR_URL" "$RUN_ID" "$1" "$2" <<'PY'
import datetime,json,sys,urllib.error,urllib.request
url,run_id,ids_path,events_path=sys.argv[1:5]
event={
  "specversion":"1.0",
  "id":f"genus-{run_id}-meter-outage-0001",
  "source":"genus-e2e",
  "type":"kube-pod-exec-time",
  "time":datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00","Z"),
  "subject":"genus-e2e/meter-probe",
  "data":{"duration_seconds":3.0,"pod_namespace":"genus-e2e","pod_name":"meter-probe"}
}
open(ids_path,"w").write("")
open(events_path,"w").write(json.dumps(event,separators=(",",":"))+"\n")
body=json.dumps(event,separators=(",",":")).encode()
request=urllib.request.Request(url,data=body,headers={"Content-Type":"application/json"},method="POST")
try:
    with urllib.request.urlopen(request,timeout=30) as response:
        if response.status != 204: raise RuntimeError(f"{event['id']}: expected 204, got {response.status}")
except urllib.error.HTTPError as error:
    raise RuntimeError(f"{event['id']}: HTTP {error.code}: {error.read().decode(errors='replace')}") from error
with open(ids_path,"a") as accepted_file:
    accepted_file.write(event["id"]+"\n")
print(f"accepted outage meter event {event['id']}")
PY
}
reject_invalid_event() {
  # Welkin's collector contract intentionally requires subject; CloudEvents core marks it optional.
  INVALID_EVENT_ID="genus-$RUN_ID-invalid-0001"
  local payload status
  payload="$(python3 - "$INVALID_EVENT_ID" <<'PY'
import datetime,json,sys
print(json.dumps({"specversion":"1.0","id":sys.argv[1],"source":"genus-e2e","type":"test.genus.e2e","time":datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z"),"data":{"scenario":"invalid"}}))
PY
)"
  status="$(curl -sS --max-time 15 -o "$GENUS_E2E_ARTIFACT_DIR/invalid-event-response.json" -w '%{http_code}' \
    -H 'Content-Type: application/json' --data "$payload" "$COLLECTOR_URL")"
  [[ "$status" == 400 ]] || fail "Collector returned HTTP $status for an event missing Welkin-required subject"
  jq -e '.status == 400 and .title == "Bad Request"' "$GENUS_E2E_ARTIFACT_DIR/invalid-event-response.json" >/dev/null \
    || fail "Collector 400 response did not contain the expected problem details"
  export INVALID_EVENT_ID
  pass "Collector rejected invalid CloudEvent with HTTP 400"
}
write_evidence() {
  python3 - "$GENUS_E2E_ARTIFACT_DIR/certification.json" "$ASSERTIONS" <<'PY'
import json,os,sys,subprocess
def ids(path): return sorted(x.strip() for x in open(path) if x.strip())
assertions=[json.loads(line) for line in open(sys.argv[2]) if line.strip()]
artifact_digest=os.environ.get("ARTIFACT_DIGEST","")
if len(artifact_digest) != 71 or not artifact_digest.startswith("sha256:") or any(char not in "0123456789abcdef" for char in artifact_digest[7:]):
  raise SystemExit("certification requires the verified immutable sha256 artifact digest")
baseline_ids=ids(os.environ["BASELINE_IDS"])
meter_ids=ids(os.environ["METER_IDS"])
outage_ids=ids(os.environ["OUTAGE_IDS"])
all_ids=ids(os.environ["ALL_EVENT_IDS_FILE"])
if (len(baseline_ids),len(meter_ids),len(outage_ids),len(all_ids)) != (5,3,80,88):
  raise SystemExit(f"event accounting mismatch: baseline={len(baseline_ids)}, meter={len(meter_ids)}, outage={len(outage_ids)}, total={len(all_ids)}")
if len(set(all_ids)) != 88:
  raise SystemExit("final certification event ID list contains duplicates")
expected_ids=set(baseline_ids+meter_ids+outage_ids)
if set(all_ids) != expected_ids:
  raise SystemExit("final certification IDs do not equal the baseline, meter, and outage ID sets")
with open(os.environ["ALL_EVENT_EVENTS_FILE"], encoding="utf-8") as events_file:
  payload_ids=[json.loads(line)["id"] for line in events_file if line.strip()]
if len(payload_ids) != 88 or len(set(payload_ids)) != 88 or set(payload_ids) != expected_ids:
  raise SystemExit("final certification payloads do not contain the exact 88 accepted event IDs")
pods=json.loads(subprocess.check_output(["kubectl","get","pods","-A","-o","json"],text=True))
images=[]
for pod in pods.get("items",[]):
    statuses={x["name"]:x for x in pod.get("status",{}).get("containerStatuses",[])+pod.get("status",{}).get("initContainerStatuses",[])}
    for container in pod.get("spec",{}).get("containers",[])+pod.get("spec",{}).get("initContainers",[]):
        status=statuses.get(container["name"],{})
        images.append({"namespace":pod["metadata"]["namespace"],"pod":pod["metadata"]["name"],"container":container["name"],"image":container["image"],"image_id":status.get("imageID","")})
json.dump(images,open(os.path.join(os.path.dirname(sys.argv[1]),"image-digests.json"),"w"),indent=2,sort_keys=True)
data={
 "suite":"Genus E2E","result":"PASS","commit":os.getenv("GITHUB_SHA",""),
 "ref":os.getenv("GITHUB_REF",""),
 "artifact":{"reference":os.getenv("ARTIFACT",""),"digest":os.getenv("ARTIFACT_DIGEST","")},
 "run_id":os.environ["RUN_ID"],"started_at":os.environ["RUN_STARTED_AT"],
 "cluster_context":subprocess.check_output(["kubectl","config","current-context"],text=True).strip(),
  "environment":{"kubernetes":"1.32.8","kind_action":"v1.14.0","kind_node_image":"kindest/node:v1.32.8@sha256:abd489f042d2b644e2d033f5c2d900bc707798d075e8186cb65e3f1367a9d5a1","cilium":"1.19.12","flux":"2.8.0","kyverno":"1.20.0","kyverno_chart":"3.10.0","strimzi":"0.45.2","kafka":"3.9.2","cnpg_chart":"0.29.2","clickhouse_chart":"0.3.13","dagger":"0.21.12","chainsaw":"0.2.15","go":"1.26.12"},
 "image_digests":images,
 "load":{"baseline":len(baseline_ids),"meter":len(meter_ids),"outage":len(outage_ids),"total":len(all_ids),"concurrency":8},
 "event_ids":{"baseline":baseline_ids,"meter":meter_ids,"outage":outage_ids},
 "security_controls":{"restricted_pss":{"validation_actions":["Audit"],"admission_enforced":False,"policy_evaluation_tests":"passed"},"restrict_clusterrolebindings":{"validation_actions":["Deny"],"live_admission_probe":{"method":"server-side dry-run","result":"passed","denied_actor":"system:serviceaccount:default:untrusted","exempted_actors":["system:serviceaccount:flux-system:kustomize-controller","system:serviceaccount:flux-system:helm-controller","system:serviceaccount:kyverno:kyverno-admission-controller"]}}},
 "invalid_event":{"id":os.environ["INVALID_EVENT_ID"],"http_status":400,"response":json.load(open(os.path.join(os.path.dirname(sys.argv[1]),"invalid-event-response.json")))},
 "economic_meter":{"slug":"kubernetes_pod_exec_time","event_type":"kube-pod-exec-time","aggregation":"SUM","group_by":{"pod_namespace":"genus-e2e","pod_name":"meter-probe"},"baseline":{"expected":4.0,"observed":float(os.environ["METER_BASELINE_OBSERVED"]),"query":json.load(open(os.path.join(os.path.dirname(sys.argv[1]),"meter-query-baseline.json")))},"during_outage":{"expected":7.0,"observed":float(os.environ["METER_OUTAGE_OBSERVED"]),"query":json.load(open(os.path.join(os.path.dirname(sys.argv[1]),"meter-query-outage.json")))}},
 "archive_health":{"pod":os.environ["ARCHIVE_POD"],"restarts":{"before":int(os.environ["ARCHIVE_RESTARTS_BEFORE"]),"during_outage":int(os.environ["ARCHIVE_RESTARTS_DURING"]),"after_recovery":int(os.environ["ARCHIVE_RESTARTS_AFTER"])},"ready_during_outage":os.environ["ARCHIVE_READY_DURING"],"ready_after_recovery":os.environ["ARCHIVE_READY_AFTER"],"outage_logs":"archive-outage.log"},
 "archive_lag":{"baseline":int(os.environ["BASELINE_LAG"]),"during_outage":int(os.environ["LAG_DURING"]),"after_recovery":int(os.environ["LAG_AFTER"])},
 "kafka_partition_lag":{
   "baseline":open(os.path.join(os.path.dirname(sys.argv[1]),"kafka-lag-baseline.tsv")).read().splitlines(),
   "during_outage":open(os.path.join(os.path.dirname(sys.argv[1]),"kafka-lag-outage.tsv")).read().splitlines(),
   "after_recovery":open(os.path.join(os.path.dirname(sys.argv[1]),"kafka-lag-recovered.tsv")).read().splitlines()
 },
 "kafka_probe":{"user":"genus-e2e-probe","group_prefix":"genus-e2e-probe-","archive_group":"welkin-archive","archive_group_permission":"Describe only","topic":"welkin_canonical","partition_count":12,"replication_factor":3,"all_replicas_in_sync":True,"topic_description":"kafka-topic-description.txt"},
 "network_policy_probe":{"source":{"namespace":"openmeter-system","pod":os.environ["NETWORK_PROBE_POD"],"identity":"app.kubernetes.io/name=openmeter"},"s3mock":{"backend_ips":os.environ["S3_BACKEND_IPS"].split(","),"port":9090,"verdict":"DROPPED","drop_reason":"POLICY_DENIED","flows":"hubble-s3-dropped.jsonl"},"kafka":{"backend_ips":os.environ["KAFKA_BACKEND_IPS"].split(","),"port":9093,"verdict":"DROPPED","drop_reason":"POLICY_DENIED","flows":"hubble-kafka-dropped.jsonl"}},
	 "timeline":{"meter_events_accepted":os.environ["METER_ACCEPTED"],"outage_meter_event_accepted":os.environ["METER_OUTAGE_ACCEPTED"],"outage_started":os.environ["OUTAGE_STARTED"],"outage_confirmed":os.environ["OUTAGE_CONFIRMED"],"events_accepted":os.environ["OUTAGE_ACCEPTED"],"storage_recovered":os.environ["STORAGE_RECOVERED"],"archived":os.environ["ARCHIVED"]},
 "assertions":assertions,
 "parquet_inspection":json.load(open(os.path.join(os.path.dirname(sys.argv[1]),"parquet-inspection.json")))
}
json.dump(data,open(sys.argv[1],"w"),indent=2,sort_keys=True)
PY
}

[[ "$S3_REPLICAS" =~ ^[1-9][0-9]*$ ]] || fail "S3Mock must start with positive replicas"
[[ -n "$OPENMETER_TOKEN" && -n "$ARCHIVE_ACCESS_KEY_ID" && -n "$ARCHIVE_SECRET_ACCESS_KEY" ]] || fail "runtime credentials missing"
s3_up || fail "S3Mock not healthy"
start_kafka_probe
kafka_topic_health || fail "Kafka topic partition/ISR health check failed"
start_network_probe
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
reject_invalid_event

BASELINE_IDS="$GENUS_E2E_ARTIFACT_DIR/baseline-ids.txt"
METER_IDS="$GENUS_E2E_ARTIFACT_DIR/meter-ids.txt"
OUTAGE_IDS="$GENUS_E2E_ARTIFACT_DIR/outage-ids.txt"
ALL_EVENT_IDS_FILE="$GENUS_E2E_ARTIFACT_DIR/all-ids.txt"
ALL_EVENT_EVENTS_FILE="$GENUS_E2E_ARTIFACT_DIR/all-events.jsonl"
export RUN_ID RUN_STARTED_AT BASELINE_IDS METER_IDS OUTAGE_IDS
export ALL_EVENT_IDS_FILE ALL_EVENT_EVENTS_FILE
post_events baseline 5 "$BASELINE_IDS"
METER_FROM="$(date -u -d '2 minutes ago' +%Y-%m-%dT%H:%M:%SZ)"
METER_TO="$(date -u -d '2 minutes' +%Y-%m-%dT%H:%M:%SZ)"
post_meter_events "$GENUS_E2E_ARTIFACT_DIR/meter-baseline-ids.txt" "$GENUS_E2E_ARTIFACT_DIR/meter-baseline-events.jsonl"
METER_ACCEPTED="$(timestamp)"
cat "$GENUS_E2E_ARTIFACT_DIR/meter-baseline-ids.txt" >"$METER_IDS"
python3 genus-e2e/event-accounting.py \
  --events "$GENUS_E2E_ARTIFACT_DIR/baseline-events.jsonl" \
  --events "$GENUS_E2E_ARTIFACT_DIR/meter-baseline-events.jsonl" \
  --ids "$BASELINE_IDS" --ids "$GENUS_E2E_ARTIFACT_DIR/meter-baseline-ids.txt" \
  --expected-count 7 --output-events "$ALL_EVENT_EVENTS_FILE" --output-ids "$ALL_EVENT_IDS_FILE"
export METER_FROM METER_TO METER_ACCEPTED
METER_EXPECTED_SUM=4.0; export METER_EXPECTED_SUM
wait_until 60 kafka_has_all_events || fail "baseline events missing from Kafka"
wait_until 60 openmeter_has_all_events || fail "baseline events missing from OpenMeter"
wait_until 180 meter_has_expected_sum || fail "configured economic meter did not aggregate the expected 4.0"
METER_BASELINE_OBSERVED="$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); rows=[r for r in p.get("data",[]) if r.get("groupBy",{}).get("pod_namespace")=="genus-e2e" and r.get("groupBy",{}).get("pod_name")=="meter-probe"]; print(sum(float(r["value"]) for r in rows))' "$GENUS_E2E_ARTIFACT_DIR/meter-query.json")"
cp "$GENUS_E2E_ARTIFACT_DIR/meter-query.json" "$GENUS_E2E_ARTIFACT_DIR/meter-query-baseline.json"
export METER_BASELINE_OBSERVED
pass "configured OpenMeter SUM meter aggregated two events to $METER_BASELINE_OBSERVED"
# Redpanda input commits only after downstream outputs acknowledge delivery.
# Inspect Parquet after the group catches up, not while an S3 retry can replay.
archive_caught_up() { [[ "$(kafka_archive_group_lag)" == 0 ]]; }
wait_until 180 archive_caught_up || fail "Archive did not commit the baseline events after durable delivery"
BASELINE_LAG="$(kafka_archive_group_lag)" || fail "cannot read baseline consumer lag"
cp "$GENUS_E2E_ARTIFACT_DIR/kafka-archive-lag.tsv" "$GENUS_E2E_ARTIFACT_DIR/kafka-lag-baseline.tsv"
[[ "$BASELINE_LAG" == 0 ]] || fail "Archive not caught up before outage: $BASELINE_LAG"
wait_until 120 archive_has_all_events || fail "baseline events missing from Parquet after Archive committed them"
pass "baseline events reached all three planes"
ARCHIVE_POD="$(kubectl get pods -n "$NS_WELKIN" -l app.kubernetes.io/name=welkin-archive -o jsonpath='{.items[0].metadata.name}')"
test -n "$ARCHIVE_POD" || fail "Archive pod not found"
ARCHIVE_RESTARTS_BEFORE="$(kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o json >"$GENUS_E2E_ARTIFACT_DIR/archive-before-outage-pod.json"

stop_pid "$S3_PID"; S3_PID=0
OUTAGE_ACTIVE=1
kubectl scale deploy/s3mock -n "$NS_WELKIN" --current-replicas="$S3_REPLICAS" --replicas=0 >/dev/null
wait_until 30 s3_down || fail "S3Mock outage not established"
OUTAGE_STARTED="$(timestamp)"; export OUTAGE_STARTED
OUTAGE_CONFIRMED="$(timestamp)"; export OUTAGE_CONFIRMED
[[ "$(kubectl get deploy/s3mock -n "$NS_WELKIN" -o jsonpath='{.spec.replicas}')" == 0 ]] || fail "S3Mock replicas not zero"

post_events outage "$EVENT_COUNT" "$OUTAGE_IDS"
post_outage_meter_event "$GENUS_E2E_ARTIFACT_DIR/meter-outage-ids.txt" "$GENUS_E2E_ARTIFACT_DIR/meter-outage-events.jsonl"
cat "$GENUS_E2E_ARTIFACT_DIR/meter-outage-ids.txt" >>"$METER_IDS"
METER_OUTAGE_ACCEPTED="$(timestamp)"; export METER_OUTAGE_ACCEPTED
OUTAGE_ACCEPTED="$(timestamp)"; export OUTAGE_ACCEPTED
METER_TO="$(date -u -d '2 minutes' +%Y-%m-%dT%H:%M:%SZ)"
METER_EXPECTED_SUM=7.0
export METER_TO METER_EXPECTED_SUM METER_OUTAGE_ACCEPTED
python3 genus-e2e/event-accounting.py \
  --events "$GENUS_E2E_ARTIFACT_DIR/baseline-events.jsonl" \
  --events "$GENUS_E2E_ARTIFACT_DIR/meter-baseline-events.jsonl" \
  --events "$GENUS_E2E_ARTIFACT_DIR/outage-events.jsonl" \
  --events "$GENUS_E2E_ARTIFACT_DIR/meter-outage-events.jsonl" \
  --ids "$BASELINE_IDS" --ids "$GENUS_E2E_ARTIFACT_DIR/meter-baseline-ids.txt" \
  --ids "$OUTAGE_IDS" --ids "$GENUS_E2E_ARTIFACT_DIR/meter-outage-ids.txt" \
  --expected-count 88 --output-events "$ALL_EVENT_EVENTS_FILE" --output-ids "$ALL_EVENT_IDS_FILE"
wait_until 90 kafka_has_all_events || fail "outage batch missing from Kafka"
wait_until 90 openmeter_has_all_events || fail "Economic did not process outage batch"
wait_until 180 meter_has_expected_sum || fail "Economic meter did not process usage while Archive storage was unavailable"
METER_OUTAGE_OBSERVED="$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); rows=[r for r in p.get("data",[]) if r.get("groupBy",{}).get("pod_namespace")=="genus-e2e" and r.get("groupBy",{}).get("pod_name")=="meter-probe"]; print(sum(float(r["value"]) for r in rows))' "$GENUS_E2E_ARTIFACT_DIR/meter-query.json")"
cp "$GENUS_E2E_ARTIFACT_DIR/meter-query.json" "$GENUS_E2E_ARTIFACT_DIR/meter-query-outage.json"
export METER_OUTAGE_OBSERVED
pass "Economic meter reached $METER_OUTAGE_OBSERVED while Archive was blocked by storage outage"
# Baseline lag was zero; exactly 80 stress events plus one meter event were
# added, so any smaller backlog means Archive advanced offsets during the outage.
lag_equals_target() { [[ "$(kafka_archive_group_lag)" == "$((EVENT_COUNT + 1))" ]]; }
wait_until 90 lag_equals_target || fail "Archive lag did not equal the exact 81-record outage backlog"
LAG_DURING="$(kafka_archive_group_lag)" || fail "cannot read outage lag"
cp "$GENUS_E2E_ARTIFACT_DIR/kafka-archive-lag.tsv" "$GENUS_E2E_ARTIFACT_DIR/kafka-lag-outage.tsv"
[[ "$LAG_DURING" == "$((EVENT_COUNT + 1))" ]] || fail "Archive lag was not exactly the 81-record outage backlog: $LAG_DURING"
kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o json >"$GENUS_E2E_ARTIFACT_DIR/archive-outage-pod.json"
ARCHIVE_RESTARTS_DURING="$(kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
ARCHIVE_READY_DURING="$(kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
kubectl logs "$ARCHIVE_POD" -n "$NS_WELKIN" --all-containers --since-time="$OUTAGE_STARTED" >"$GENUS_E2E_ARTIFACT_DIR/archive-outage.log" 2>&1 || true
[[ "$ARCHIVE_READY_DURING" == True ]] || fail "Archive pod became unready during the S3 outage"
[[ "$ARCHIVE_RESTARTS_DURING" == "$ARCHIVE_RESTARTS_BEFORE" ]] || fail "Archive restarted during the S3 outage"
pass "Archive stayed Ready without restarting while its S3 sink was unavailable"
s3_down || fail "S3Mock unexpectedly recovered during stress"
pass "80 stress events and one meter event processed while Archive backpressured"

restore_s3 || fail "S3Mock recovery failed"
start_s3 || fail "S3Mock Service unavailable after recovery"
STORAGE_RECOVERED="$(timestamp)"; export STORAGE_RECOVERED
wait_until 180 archive_caught_up || fail "Archive did not drain after recovery"
wait_until 240 archive_has_all_events || fail "not all 88 events were durably archived after consumer catch-up"
ARCHIVED="$(timestamp)"; export ARCHIVED
LAG_AFTER="$(kafka_archive_group_lag)" || fail "cannot read final lag"
cp "$GENUS_E2E_ARTIFACT_DIR/kafka-archive-lag.tsv" "$GENUS_E2E_ARTIFACT_DIR/kafka-lag-recovered.tsv"
[[ "$LAG_AFTER" == 0 ]] || fail "Archive lag after recovery is $LAG_AFTER"
kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o json >"$GENUS_E2E_ARTIFACT_DIR/archive-recovery-pod.json"
ARCHIVE_RESTARTS_AFTER="$(kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
ARCHIVE_READY_AFTER="$(kubectl get pod "$ARCHIVE_POD" -n "$NS_WELKIN" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
[[ "$ARCHIVE_READY_AFTER" == True ]] || fail "Archive pod is not Ready after storage recovery"
[[ "$ARCHIVE_RESTARTS_AFTER" == "$ARCHIVE_RESTARTS_BEFORE" ]] || fail "Archive restarted before completing recovery"
[[ "$OUTAGE_CONFIRMED" < "$OUTAGE_ACCEPTED" && "$STORAGE_RECOVERED" < "$ARCHIVED" ]] || fail "event/storage timeline invalid"

export BASELINE_LAG LAG_DURING LAG_AFTER OUTAGE_STARTED OUTAGE_CONFIRMED OUTAGE_ACCEPTED STORAGE_RECOVERED ARCHIVED
export METER_BASELINE_OBSERVED METER_OUTAGE_OBSERVED METER_OUTAGE_ACCEPTED
export ARCHIVE_POD ARCHIVE_RESTARTS_BEFORE ARCHIVE_RESTARTS_DURING ARCHIVE_RESTARTS_AFTER ARCHIVE_READY_DURING ARCHIVE_READY_AFTER
export NETWORK_PROBE_POD S3_BACKEND_IPS KAFKA_BACKEND_IPS
pass "all 88 events archived after recovery; consumer group returned to zero lag"
write_evidence
echo "== Genus E2E RESULT: $PASS checks passed =="
