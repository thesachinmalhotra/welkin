#!/usr/bin/env bash
set -euo pipefail
NS_WELKIN=welkin-system
TOPIC=welkin_canonical
BUCKET=welkin-archive
FDQN_KAFKA=welkin-kafka-kafka-bootstrap.welkin-system.svc.cluster.local:9093
KAFKA_PROBE_POD=genus-e2e-kafka-probe
wait_until() {
  local timeout_s=$1; shift
  local deadline=$((SECONDS + timeout_s))
  until "$@"; do
    (( SECONDS >= deadline )) && return 1
    sleep 5
  done
}
start_kafka_probe() {
  kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: genus-e2e-kafka-probe
  namespace: welkin-system
  labels:
    app.kubernetes.io/name: welkin-archive
    app.kubernetes.io/part-of: genus-e2e
spec:
  serviceAccountName: welkin-archive
  restartPolicy: Never
  containers:
    - name: kafka-tools
      image: quay.io/strimzi/kafka:0.45.2-kafka-3.9.2
      command: ["/bin/bash", "-lc", "sleep 3600"]
      volumeMounts:
        - name: kafka-tls
          mountPath: /etc/kafka/tls
          readOnly: true
  volumes:
    - name: kafka-tls
      secret:
        secretName: welkin-archive-kafka
EOF
  kubectl wait --for=condition=Ready pod/genus-e2e-kafka-probe -n "$NS_WELKIN" --timeout=120s
}
stop_kafka_probe() { kubectl delete pod "$KAFKA_PROBE_POD" -n "$NS_WELKIN" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
kafka_has_all_events() {
  kubectl exec -n "$NS_WELKIN" "$KAFKA_PROBE_POD" -- /bin/bash -lc \
    "kafka-console-consumer.sh --bootstrap-server '$FDQN_KAFKA' --topic '$TOPIC' --from-beginning --timeout-ms 15000 --max-messages 500 \
      --consumer-property security.protocol=SSL --consumer-property ssl.truststore.type=PEM \
      --consumer-property ssl.truststore.certificates=/etc/kafka/tls/ca.crt \
      --consumer-property ssl.keystore.type=PEM --consumer-property ssl.keystore.key=/etc/kafka/tls/user.key \
      --consumer-property ssl.keystore.certificate.chain=/etc/kafka/tls/user.crt" \
    >"$GENUS_E2E_ARTIFACT_DIR/kafka-topic.jsonl" 2>"$GENUS_E2E_ARTIFACT_DIR/kafka-topic.stderr" || return 1
  python3 - "$ALL_EVENT_IDS_FILE" "$GENUS_E2E_ARTIFACT_DIR/kafka-topic.jsonl" <<'PY'
import json,sys
expected={x.strip() for x in open(sys.argv[1]) if x.strip()}
found=set()
for line in open(sys.argv[2]):
    try: obj=json.loads(line)
    except json.JSONDecodeError: continue
    if isinstance(obj,dict) and isinstance(obj.get("id"),str): found.add(obj["id"])
raise SystemExit(0 if expected <= found else 1)
PY
}
kafka_archive_group_lag() {
  local output
  output="$(kubectl exec -n "$NS_WELKIN" "$KAFKA_PROBE_POD" -- /bin/bash -lc '
cat >/tmp/client.properties <<PROPS
security.protocol=SSL
ssl.truststore.type=PEM
ssl.truststore.certificates=/etc/kafka/tls/ca.crt
ssl.keystore.type=PEM
ssl.keystore.key=/etc/kafka/tls/user.key
ssl.keystore.certificate.chain=/etc/kafka/tls/user.crt
PROPS
kafka-consumer-groups.sh --bootstrap-server welkin-kafka-kafka-bootstrap.welkin-system.svc.cluster.local:9093 --describe --group welkin-archive --command-config /tmp/client.properties
')" || return 1
  printf '%s\n' "$output" | awk -v topic="$TOPIC" '$2==topic && $3~/^[0-9]+$/ && $6~/^-?[0-9]+$/ {sum+=$6; found=1} END {if(!found) exit 1; print sum+0}'
}
openmeter_has_all_events() {
  curl -fsS --max-time 15 -H "Authorization: Bearer $OPENMETER_TOKEN" http://127.0.0.1:18888/api/v1/events >"$GENUS_E2E_ARTIFACT_DIR/openmeter-events.json" || return 1
  python3 - "$ALL_EVENT_IDS_FILE" "$GENUS_E2E_ARTIFACT_DIR/openmeter-events.json" <<'PY'
import json,sys
expected={x.strip() for x in open(sys.argv[1]) if x.strip()}
payload=json.load(open(sys.argv[2]))
if not isinstance(payload,list): raise SystemExit("OpenMeter response is not an array")
found={x.get("event",{}).get("id") for x in payload if isinstance(x,dict)}
raise SystemExit(0 if expected <= found else 1)
PY
}
archive_has_all_events() {
  AWS_ACCESS_KEY_ID="$ARCHIVE_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$ARCHIVE_SECRET_ACCESS_KEY" \
  ARCHIVE_S3_ENDPOINT=http://127.0.0.1:19000 ARCHIVE_S3_BUCKET="$BUCKET" \
  python3 - "$ALL_EVENT_IDS_FILE" <<'PY'
import io,os,sys,boto3,pyarrow.parquet as pq
expected={x.strip() for x in open(sys.argv[1]) if x.strip()}
found=set()
s3=boto3.client("s3",endpoint_url=os.environ["ARCHIVE_S3_ENDPOINT"],region_name="us-east-1")
for page in s3.get_paginator("list_objects_v2").paginate(Bucket=os.environ["ARCHIVE_S3_BUCKET"],Prefix="events/"):
    for obj in page.get("Contents",[]):
        key=obj["Key"]
        if key.endswith(".parquet"):
            try: table=pq.read_table(io.BytesIO(s3.get_object(Bucket=os.environ["ARCHIVE_S3_BUCKET"],Key=key)["Body"].read()),columns=["id"])
            except Exception: continue
            found.update(x for x in table.column("id").to_pylist() if x)
raise SystemExit(0 if expected <= found else 1)
PY
}
