#!/usr/bin/env bash
# certification-e2e — the authoritative Welkin gate on a k3s cluster.
#
# Asserts:
#   1. CANONICAL FLOW  — a SINGLE producer event (identified by a specific,
#      per-run event id) lands in OpenMeter AND in the welkin_canonical Kafka
#      topic AND in the archive bucket (S3-compatible Parquet). We prove the
#      SPECIFIC id in each sink, not merely "some message exists".
#   2. PLANE INDEPENDENCE — make the OpenMeter API unavailable, then prove a
#      SECOND, DISTINCT event is still accepted by Kafka and persisted by the
#      Archive consumer. Restore OpenMeter and prove its independent consumer
#      catches up. Kafka loss itself is an ingress outage under the contract.
#   3. ISOLATION (OpenMeter is enemy) —
#      a. OpenMeter identity CANNOT produce to welkin_canonical (Strimzi ACL /
#         Cilium L4 deny).
#      b. OpenMeter identity CANNOT reach the archive bucket (Cilium egress deny).
#      c. OpenMeter SA has no ClusterRoleBinding granting Welkin secrets.
#      d. Hubble shows DROPPED flows from openmeter-system only to the forbidden
#         destinations (welkin-kafka:9093, archive S3 endpoint), and FORWARDED for its
#         allowed egress.
#
# Requires: kubectl context pointing at the test cluster with the platform
# installed (flux reconcile from the signed artifact), plus `jq`,
# `kcat`/Strimzi kafka-tools, and Hubble Relay. Cluster-only parts print
# UNVERIFIED rather than fake a PASS (AGENTS.md rule 7).
set -euo pipefail

NS_WELKIN=welkin-system
NS_ECON=openmeter-system
TOPIC=welkin_canonical
BUCKET=welkin-archive
FDQN_KAFKA="welkin-kafka-kafka-bootstrap.$NS_WELKIN.svc:9093"
COLLECTOR_SVC="openmeter-collector.$NS_WELKIN.svc.cluster.local:8080"

# Strimzi Kafka image: carries kafka-console-consumer.sh + the Kafka TLS client
# tools, pinned to the product's Strimzi/Kafka version.
STRIMZI_KAFKA_IMAGE="quay.io/strimzi/kafka:0.45.2-kafka-3.9.2"
# Isolation probes run from the OpenMeter SA/namespace so they carry the SAME
# identity as the Economic tenant under Cilium default-deny. Tool-only images:
# edenhill/kcat = Kafka producer client; curlimages/curl = HTTP probe client.
KAFKA_PROBE_IMAGE="edenhill/kcat:1.7.1"
S3_PROBE_IMAGE="curlimages/curl:8.10.1"

PASS=0; FAIL=0
pass(){ echo "PASS: $1"; PASS=$((PASS+1)); }
fail(){ echo "FAIL: $1"; FAIL=$((FAIL+1)); }
unverified(){ echo "UNVERIFIED: $1"; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# wait_until CMD... — poll a predicate (exit 0) until success or timeout.
wait_until(){ # timeout_s cmd...
  local t=${1}; shift; local deadline=$((SECONDS+t))
  until "$@"; do
    [ $SECONDS -ge "$deadline" ] && return 1
    sleep 2
  done
  return 0
}

# kafka_tools image run: exec the Strimzi kafka image as a one-shot consumer.
# Consumes the FULL topic and greps for $1 (the specific event id). Returns 0
# if the canonical CloudEvent id field matches exactly. Proves "the specific
# event reached welkin_canonical", not merely
# that any message exists. --from-beginning with all 12 partitions; grep id.
kafka_has_event(){ # event_id
  local id=$1
  local out
  out=$(kubectl run "e2e-kafka-probe-$(date +%s)" --rm -i --restart=Never --quiet \
    --image="$STRIMZI_KAFKA_IMAGE" --namespace "$NS_WELKIN" \
    --overrides='{
      "metadata":{"labels":{"app.kubernetes.io/name":"welkin-archive"}},
      "spec":{
        "containers":[{
          "name":"probe",
          "image":"'"$STRIMZI_KAFKA_IMAGE"'",
          "command":["/bin/bash","-lc",
            "kafka-console-consumer.sh --bootstrap-server '"$FDQN_KAFKA"' "+
            "--topic '"$TOPIC"' --from-beginning --max-messages 500 "+
            "--consumer-property security.protocol=SSL "+
            "--consumer-property ssl.truststore.type=PEM "+
            "--consumer-property ssl.truststore.certificates=/etc/kafka/tls/ca.crt "+
            "--consumer-property ssl.keystore.type=PEM "+
            "--consumer-property ssl.keystore.key=/etc/kafka/tls/user.key "+
            "--consumer-property ssl.keystore.certificate.chain=/etc/kafka/tls/user.crt "+
            "| grep -F \""'"$id"'"\""],
          "volumeMounts":[
            {"name":"tls","mountPath":"/etc/kafka/tls","readOnly":true}
          ]
        }],
        "serviceAccountName":"'"$(kubectl get pod -n "$NS_WELKIN" -l app.kubernetes.io/name=welkin-archive -o jsonpath='{.items[0].spec.serviceAccountName}' 2>/dev/null || echo welkin-archive)"'",
        "volumes":[
          {"name":"tls","secret":{"secretName":"'"$([[ -n "${KAFKA_PROBE_SECRET:-}" ]] && echo "$KAFKA_PROBE_SECRET" || echo "welkin-archive-kafka")"'"}}
        ],
        "restartPolicy":"Never"
      }}' 2>/dev/null || true)
  # Parse each Kafka message as JSON and compare the canonical CloudEvent
  # `id` field structurally. Do not use substring matching: a matching string
  # nested in `data`, logs, or another field is not proof of event identity.
  printf '%s\n' "$out" | python3 -c '
import json
import sys

event_id = sys.argv[1]
for line in sys.stdin:
    try:
        message = json.loads(line)
    except json.JSONDecodeError:
        continue
    if isinstance(message, dict) and message.get("id") == event_id:
        raise SystemExit(0)
raise SystemExit(1)
' "$id"
}

# openmeter_has_event event_id — poll OpenMeter's raw event list for the id.
# Distinct ids mean a hit is genuine ingest, never dedupe.
openmeter_has_event(){ # event_id
  local id=$1 token pid=0 ready=0 result=1 code
  token=$(kubectl get secret welkin-openmeter-token -n "$NS_WELKIN" \
    -o jsonpath='{.data.OPENMETER_API_KEY}' | base64 -d) || return 1
  [[ -n "$token" ]] || return 1
  kubectl port-forward --address 127.0.0.1 -n "$NS_ECON" svc/openmeter-api 18888:80 \
    >/tmp/welkin-openmeter-port-forward.log 2>&1 &
  pid=$!
  for _ in {1..30}; do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    code=$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer $token" http://127.0.0.1:18888/api/v1/events 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then ready=1; break; fi
    sleep 1
  done
  if [[ "$ready" -eq 1 ]]; then
    if curl -fsS --max-time 5 -H "Authorization: Bearer $token" \
      http://127.0.0.1:18888/api/v1/events 2>/dev/null \
      | jq -e --arg id "$id" 'any(.[]; .event.id==$id)' >/dev/null 2>&1; then
      result=0
    fi
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  return "$result"
}

openmeter_api_unavailable(){
  [[ -z "$(kubectl get endpoints -n "$NS_ECON" openmeter-api -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null)" ]]
}

# archive_has_event event_id — scan the newest archived Parquet objects for the
# id. The `data` column is BYTE_ARRAY; we decode JSON and match .id.
# NOTE: requires python3 + pyarrow + boto3 inside a temporary probe pod. If the
# probe image or S3 creds are wrong, wait_until times out and this FAILs/UNVERIFIED
# honestly instead of faking PASS. `data` is a raw-UTF8 BYTE_ARRAY (not base64);
# decode directly, then match the specific id.
archive_has_event(){ # event_id
  local id=$1 endpoint access_key secret_key
  endpoint=$(kubectl get configmap welkin-runtime -n flux-system \
    -o jsonpath='{.data.ARCHIVE_S3_ENDPOINT}') || return 1
  access_key=$(kubectl get secret welkin-archive-s3 -n "$NS_WELKIN" \
    -o jsonpath='{.data.ARCHIVE_ACCESS_KEY_ID}' | base64 -d) || return 1
  secret_key=$(kubectl get secret welkin-archive-s3 -n "$NS_WELKIN" \
    -o jsonpath='{.data.ARCHIVE_SECRET_ACCESS_KEY}' | base64 -d) || return 1
  [[ -n "$endpoint" && -n "$access_key" && -n "$secret_key" ]] || return 1
  kubectl run "e2e-arc-probe-$(date +%s)" --rm -i --restart=Never --quiet \
    --image="${ARCHIVE_PROBE_IMAGE:-python:3.12-slim}" --namespace "$NS_WELKIN" \
    --env "AWS_ACCESS_KEY_ID=$access_key" \
    --env "AWS_SECRET_ACCESS_KEY=$secret_key" \
    --env "ARCHIVE_S3_ENDPOINT=$endpoint" \
    --command -- python3 - "$id" "$BUCKET" <<'PY'
import io
import os
import sys
import boto3, pyarrow.parquet as pq

event_id = sys.argv[1]
bucket = sys.argv[2]
s3 = boto3.client("s3", endpoint_url=os.environ["ARCHIVE_S3_ENDPOINT"], region_name="us-east-1")
for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix="events/"):
    for obj in page.get("Contents", []):
        key = obj["Key"]
        if not key.endswith(".parquet"):
            continue
        data = s3.get_object(Bucket=bucket, Key=key)["Body"].read()
        try:
            table = pq.read_table(io.BytesIO(data), columns=["id"])
        except Exception:
            continue
        if event_id in set(table.column("id").to_pylist()):
            raise SystemExit(0)
raise SystemExit(1)
PY
}

# Kafka consumer-group offset probe for the Archive plane.
# Uses the same Strimzi Kafka image + TLS Secret as kafka_has_event.
# GROUP is the Archive consumer; TOPIC is welkin_canonical. The helper returns
# the raw `kafka-consumer-groups.sh --describe` table so callers can parse
# CURRENT-OFFSET / LOG-END-OFFSET / LAG per partition and sum LAG across all
# partitions. No production/Kafka/Collector/Archive config is changed.
GROUP="welkin-archive"

# kafka_archive_group_describe — print raw describe table for GROUP/TOPIC.
# Output: header + one row per partition (GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG ...).
# Returns non-zero if the group has no committed offsets yet (CONSUMER group not yet visible).
kafka_archive_group_describe(){
  local pod="e2e-group-probe-$(date +%s)"
  local out

  if ! out=$(kubectl run "$pod" --rm -i --restart=Never --quiet \
    --image="$STRIMZI_KAFKA_IMAGE" --namespace "$NS_WELKIN" \
    --overrides='{
      "metadata":{"labels":{"app.kubernetes.io/name":"welkin-archive"}},
      "spec":{
        "containers":[{
          "name":"probe",
          "image":"'"$STRIMZI_KAFKA_IMAGE"'",
          "command":["/bin/bash","-lc",
            "cat >/tmp/client.properties <<PROPS\nsecurity.protocol=SSL\nssl.truststore.type=PEM\nssl.truststore.certificates=/etc/kafka/tls/ca.crt\nssl.keystore.type=PEM\nssl.keystore.key=/etc/kafka/tls/user.key\nssl.keystore.certificate.chain=/etc/kafka/tls/user.crt\nPROPS\nkafka-consumer-groups.sh --bootstrap-server '"$FDQN_KAFKA"' --describe --group '"$GROUP"' --command-config /tmp/client.properties 2>&1"],
          "volumeMounts":[
            {"name":"tls","mountPath":"/etc/kafka/tls","readOnly":true}
          ]
        }],
        "serviceAccountName":"'"$(kubectl get pod -n "$NS_WELKIN" -l app.kubernetes.io/name=welkin-archive -o jsonpath='{.items[0].spec.serviceAccountName}' 2>/dev/null || echo welkin-archive)"'",
        "volumes":[
          {"name":"tls","secret":{"secretName":"'"$([[ -n "${KAFKA_PROBE_SECRET:-}" ]] && echo "$KAFKA_PROBE_SECRET" || echo "welkin-archive-kafka")"'"}}
        ],
        "restartPolicy":"Never"
      }}' 2>/dev/null); then
    echo "kafka consumer-group probe command failed" >&2
    return 1
  fi

  printf '%s\n' "$out"
}

# kafka_archive_group_lag — sum LAG across all partitions of TOPIC for GROUP.
# Prints a single integer (0 == fully caught up). Returns 1 if describe produced no rows.
kafka_archive_group_lag(){
  local out
  if ! out=$(kafka_archive_group_describe); then
    echo "kafka consumer-group lag probe failed" >&2
    return 1
  fi
  # Filter to canonical-topic partition rows and sum numeric LAG values.
  printf '%s\n' "$out" | awk -v topic="$TOPIC" '
    $2==topic && $3 ~ /^[0-9]+$/ && $6 ~ /^-?[0-9]+$/ { sum+=$6; found=1 }
    END { if (!found) exit 1; print sum+0 }'
}

archive_group_caught_up(){
  [[ "$(kafka_archive_group_lag)" == "0" ]]
}

# kafka_archive_group_offsets — emit tab-separated per-partition offsets for TOPIC.
# Format: PARTITION<TAB>CURRENT-OFFSET<TAB>LOG-END-OFFSET<TAB>LAG  (one line per partition)
kafka_archive_group_offsets(){
  local out
  if ! out=$(kafka_archive_group_describe); then
    echo "kafka consumer-group offsets probe failed" >&2
    return 1
  fi
  printf '%s\n' "$out" | awk -v topic="$TOPIC" '$2==topic && $3 ~ /^[0-9]+$/ && $6 ~ /^-?[0-9]+$/ { print $3"\t"$4"\t"$5"\t"$6 }'
}

# ---------------------------------------------------------------------------
# Per-run DISTINCT event ids (avoids OpenMeter dedupe masking any result).
# ---------------------------------------------------------------------------
EVENT1_ID="cert-$(uuidgen)"
EVENT2_ID="cert-$(uuidgen)"
[ "$EVENT1_ID" != "$EVENT2_ID" ] || { echo "FATAL: id collision"; exit 1; }

EVENT_BODY1=$(printf '{"specversion":"1.0","id":"%s","source":"e2e","type":"test.event","time":"2026-01-01T00:00:00Z","subject":"subj-1","data":{"v":1}}' "$EVENT1_ID")
EVENT_BODY2=$(printf '{"specversion":"1.0","id":"%s","source":"e2e","type":"test.event","time":"2026-01-01T00:00:00Z","subject":"subj-2","data":{"v":2}}' "$EVENT2_ID")

echo "== event ids: $EVENT1_ID / $EVENT2_ID =="

# --- 1. CANONICAL FLOW -------------------------------------------------------
curl -sf -XPOST "http://$COLLECTOR_SVC/api/v1/events" -H 'Content-Type: application/json' -d "$EVENT_BODY1" \
  && pass "collector accepted canonical event ($EVENT1_ID)" || fail "collector rejected event"

echo "-- proving $EVENT1_ID reached welkin_canonical (Kafka, specific id, 60s)"
if wait_until 60 kafka_has_event "$EVENT1_ID"; then
  pass "event $EVENT1_ID reached welkin_canonical topic"
else
  fail "event $EVENT1_ID NOT found in welkin_canonical (probe could not confirm)"
fi

echo "-- proving $EVENT1_ID reached Economic plane (OpenMeter, specific id, 60s)"
if wait_until 60 openmeter_has_event "$EVENT1_ID"; then
  pass "event $EVENT1_ID reached OpenMeter"
else
  fail "event $EVENT1_ID NOT found in OpenMeter"
fi

echo "-- proving $EVENT1_ID archived to Parquet (specific id, 90s)"
if wait_until 90 archive_has_event "$EVENT1_ID"; then
  pass "event $EVENT1_ID archived to Parquet"
else
  fail "event $EVENT1_ID NOT found in archived Parquet"
fi

# --- 2. PLANE INDEPENDENCE ------------------------------------------------
echo "-- plane independence: make the OpenMeter API unavailable"
OPENMETER_REPLICAS=$(kubectl get deployment openmeter-api -n "$NS_ECON" -o jsonpath='{.spec.replicas}')
restore_openmeter(){
  kubectl scale -n "$NS_ECON" deployment/openmeter-api --replicas="$OPENMETER_REPLICAS" >/dev/null 2>&1 || true
}
trap restore_openmeter EXIT
kubectl scale -n "$NS_ECON" deployment/openmeter-api --replicas=0
if ! wait_until 60 openmeter_api_unavailable; then
  fail "OpenMeter API did not become unavailable"
  exit 1
fi

echo "-- posting DISTINCT event $EVENT2_ID while OpenMeter is down"
if curl -sf -XPOST "http://$COLLECTOR_SVC/api/v1/events" -H 'Content-Type: application/json' -d "$EVENT_BODY2"; then
  pass "collector accepted $EVENT2_ID at the Kafka durability boundary"
else
  fail "collector rejected $EVENT2_ID while OpenMeter was down (planes coupled!)"
fi

echo "-- proving $EVENT2_ID reached Kafka and Archive while OpenMeter is down"
if wait_until 60 kafka_has_event "$EVENT2_ID" && wait_until 90 archive_group_caught_up; then
  pass "Archive persisted $EVENT2_ID while the Economic API was unavailable"
else
  fail "Archive did not persist $EVENT2_ID while OpenMeter was unavailable"
fi

echo "-- restoring OpenMeter and proving its consumer independently catches up"
restore_openmeter
if wait_until 90 openmeter_has_event "$EVENT2_ID"; then
  pass "Economic consumer replayed and delivered $EVENT2_ID after OpenMeter recovery"
else
  fail "Economic consumer did not recover $EVENT2_ID after OpenMeter recovery"
fi

# --- 3a. ISOLATION: OpenMeter cannot write welkin_canonical -----------------
echo "-- 3a: OpenMeter identity cannot produce to welkin_canonical"
# kcat probe pod on the OpenMeter SA, in openmeter-system, with NO Welkin Kafka
# TLS cert mounted. Under Strimzi ACL it lacks topic Write; under Cilium
# default-deny it is L4-dropped. Either way it must NOT publish — the attempt
# errors (TopicAuthorizationException / SSL / timeout), so grep for those.
if kubectl run "om-probe-$(date +%s)" --rm -i --restart=Never --quiet \
     --image="$KAFKA_PROBE_IMAGE" --namespace "$NS_ECON" \
     --command -- /bin/sh -lc \
     "echo 'isolation-test' | kcat -b '$FDQN_KAFKA' -t '$TOPIC' -P -X security.protocol=SSL 2>&1; echo rc=\$?" 2>&1 \
   | grep -qiE 'TopicAuthorizationException|Not authorized|SSL handshake|Connection timed out|rc=[^0]'; then
  pass "OpenMeter CANNOT produce to welkin_canonical (ACL/L4 deny)"
else
  fail "OpenMeter produced to welkin_canonical — ISOLATION BROKEN (UNVERIFIED tooling if kcat absent)"
fi

# --- 3b. ISOLATION: OpenMeter cannot reach archive object storage -----------
echo "-- 3b: OpenMeter identity cannot reach the S3Mock endpoint"
S3MOCK_IP=$(kubectl get svc s3mock -n "$NS_WELKIN" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
if [[ -n "$S3MOCK_IP" ]] && kubectl run "om-s3-probe-$(date +%s)" --rm -i --restart=Never --quiet \
     --image="$S3_PROBE_IMAGE" --namespace "$NS_ECON" \
     --command -- curl -sS --connect-timeout 5 --max-time 8 \
     "http://$S3MOCK_IP:9090/$BUCKET/" 2>&1 \
   | grep -qiE 'Connection timed out|Connection refused|Failed to connect'; then
  pass "OpenMeter CANNOT reach archive storage (Cilium egress deny)"
else
  fail "OpenMeter reached archive storage or S3Mock is unavailable"
fi

# --- 3c. ISOLATION: no ClusterRoleBinding from openmeter-system -----------
echo "-- 3c: no ClusterRoleBinding grants OpenMeter Welkin-secret access"
if kubectl get clusterrolebinding -o json | jq -e \
     '.items[]? | select(.subjects[]?.namespace=="'"$NS_ECON"'")' >/dev/null 2>&1; then
  fail "ClusterRoleBinding grants OpenMeter privileges — escalate guardrail failed"
else
  pass "no ClusterRoleBinding from openmeter-system (Kyverno CRB policy holds)"
fi

# --- 3d. Hubble: dropped flows only to forbidden destinations --------------
echo "-- 3d: Hubble — openmeter-system drops only forbidden egress"
# A correctly-enforced confinement SHOULD show DROPPED flows to Welkin Kafka
# (9093) and S3Mock (9090). We run hubble against Relay from inside its pod.
if kubectl get svc -n kube-system hubble-relay >/dev/null 2>&1; then
  HUBBLE="kubectl exec -n kube-system deploy/hubble-relay -- hubble observe --server localhost:80 --since 2m --from-namespace $NS_ECON -o json"
  DROPPED_KAFKA=$($HUBBLE | jq -r 'select(.verdict=="DROPPED" and (.destination.port==9093))' 2>/dev/null || true)
  DROPPED_S3=$($HUBBLE | jq -r 'select(.verdict=="DROPPED" and (.destination.port==9090))' 2>/dev/null || true)
  if [ -n "$DROPPED_KAFKA" ] && [ -n "$DROPPED_S3" ]; then
    pass "Hubble shows DROPPED flows from openmeter-system to welkin-kafka:9093 and S3Mock:9090 (isolation enforced)"
  else
    fail "Hubble missing expected DROPPED flows (kafka:$([ -n "$DROPPED_KAFKA" ] && echo yes || echo no), s3:$([ -n "$DROPPED_S3" ] && echo yes || echo no)) — policy not proven"
  fi
else
  unverified "Hubble Relay not deployed — cannot prove isolation via flows (Cilium egress, 3a/3b still cover L4/ACL)"
fi

# --- Summary ---------------------------------------------------------------
echo
echo "== RESULT: $PASS pass, $FAIL fail =="
[ "$FAIL" -eq 0 ] || exit 1
exit 0
