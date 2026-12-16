#!/usr/bin/env bash
set -euo pipefail

NS_WELKIN=welkin-system
NS_ECON=openmeter-system
TOPIC=welkin_canonical
BUCKET=welkin-archive
FDQN_KAFKA=welkin-kafka-kafka-bootstrap.welkin-system.svc.cluster.local:9093
KAFKA_PROBE_POD=genus-e2e-kafka-probe
NETWORK_PROBE_POD=genus-e2e-network-probe

wait_until() {
  local timeout_s=$1; shift
  local deadline=$((SECONDS + timeout_s))
  until "$@"; do
    (( SECONDS >= deadline )) && return 1
    sleep 5
  done
}

start_kafka_probe() {
  local broker_pod image_ref image_id image_digest kafka_image
  broker_pod="$(kubectl get pods -n "$NS_WELKIN" -l strimzi.io/name=welkin-kafka-kafka -o jsonpath='{.items[0].metadata.name}')"
  test -n "$broker_pod"
  image_ref="$(kubectl get pod "$broker_pod" -n "$NS_WELKIN" -o jsonpath='{.spec.containers[0].image}')"
  image_id="$(kubectl get pod "$broker_pod" -n "$NS_WELKIN" -o jsonpath='{.status.containerStatuses[?(@.name=="kafka")].imageID}')"
  image_digest="${image_id##*@}"
  if [[ ! "$image_digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then image_digest="sha256:${image_id##*sha256:}"; fi
  [[ "$image_digest" =~ ^sha256:[a-f0-9]{64}$ ]] || { echo "Kafka broker image has no immutable digest: $image_id" >&2; return 1; }
  kafka_image="${image_ref%@*}@$image_digest"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: genus-e2e-kafka-probe
  namespace: welkin-system
  labels:
    app.kubernetes.io/name: welkin-archive
    app.kubernetes.io/part-of: genus-e2e
spec:
  restartPolicy: Never
  containers:
    - name: kafka-tools
      image: $kafka_image
      command: ["/bin/bash", "-lc", "sleep 3600"]
      volumeMounts:
        - name: kafka-tls
          mountPath: /etc/kafka/tls
          readOnly: true
  volumes:
    - name: kafka-tls
      secret:
        secretName: genus-e2e-probe
EOF
  kubectl wait --for=condition=Ready "pod/$KAFKA_PROBE_POD" -n "$NS_WELKIN" --timeout=120s
}

stop_kafka_probe() {
  kubectl delete pod "$KAFKA_PROBE_POD" -n "$NS_WELKIN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

start_network_probe() {
  kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: genus-e2e-network-probe
  namespace: openmeter-system
  labels:
    app.kubernetes.io/name: openmeter
    app.kubernetes.io/part-of: genus-e2e
spec:
  restartPolicy: Never
  containers:
    - name: probe
      image: busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sh", "-c", "sleep 3600"]
EOF
  kubectl wait --for=condition=Ready "pod/$NETWORK_PROBE_POD" -n "$NS_ECON" --timeout=120s
}

stop_network_probe() {
  kubectl delete pod "$NETWORK_PROBE_POD" -n "$NS_ECON" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

kafka_topic_health() {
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
kafka-topics.sh --bootstrap-server welkin-kafka-kafka-bootstrap.welkin-system.svc.cluster.local:9093 --describe --topic welkin_canonical --command-config /tmp/client.properties
')" || return 1
  printf '%s\n' "$output" >"$GENUS_E2E_ARTIFACT_DIR/kafka-topic-description.txt"
  python3 - "$GENUS_E2E_ARTIFACT_DIR/kafka-topic-description.txt" <<'PY'
import re,sys
lines=open(sys.argv[1]).read().splitlines()
summary=next((line for line in lines if "PartitionCount:" in line),"")
partitions=re.findall(r"Partition:\s*(\d+).*?Isr:\s*([0-9, ]+)","\n".join(lines))
if not re.search(r"PartitionCount:\s*12",summary): raise SystemExit("canonical topic does not have 12 partitions")
if not re.search(r"ReplicationFactor:\s*3",summary): raise SystemExit("canonical topic replication factor is not 3")
if len(partitions)!=12: raise SystemExit(f"expected 12 partition assignments, found {len(partitions)}")
if {int(partition) for partition,_ in partitions}!=set(range(12)): raise SystemExit("canonical topic partition IDs are not exactly 0 through 11")
if any(len({replica.strip() for replica in isr.split(",") if replica.strip()})!=3 for _,isr in partitions): raise SystemExit("one or more canonical partitions have fewer than 3 in-sync replicas")
PY
  pass "Kafka canonical topic has 12 partitions, replication factor 3, and full ISR"
}

kafka_has_all_events() {
  local group
  group="genus-e2e-probe-${RUN_ID}-$(date +%s%N)"
  kubectl exec -n "$NS_WELKIN" "$KAFKA_PROBE_POD" -- /bin/bash -lc \
    "kafka-console-consumer.sh --bootstrap-server '$FDQN_KAFKA' --topic '$TOPIC' --group '$group' --from-beginning --timeout-ms 15000 --max-messages 500 \
      --consumer-property security.protocol=SSL --consumer-property ssl.truststore.type=PEM \
      --consumer-property ssl.truststore.certificates=/etc/kafka/tls/ca.crt \
      --consumer-property ssl.keystore.type=PEM --consumer-property ssl.keystore.key=/etc/kafka/tls/user.key \
      --consumer-property ssl.keystore.certificate.chain=/etc/kafka/tls/user.crt" \
    >"$GENUS_E2E_ARTIFACT_DIR/kafka-topic.jsonl" 2>"$GENUS_E2E_ARTIFACT_DIR/kafka-topic.stderr" || return 1
  python3 - "$ALL_EVENT_EVENTS_FILE" "$GENUS_E2E_ARTIFACT_DIR/kafka-topic.jsonl" <<'PY'
import datetime,json,os,sys
expected={}
for line in open(sys.argv[1]):
    if not line.strip(): continue
    event=json.loads(line)
    if not isinstance(event,dict) or not isinstance(event.get("id"),str): raise SystemExit("expected event file contains a record without a string ID")
    if event["id"] in expected: raise SystemExit(f"expected event file contains duplicate ID: {event['id']}")
    expected[event["id"]]=event
found={}; all_ids=set()
for line in open(sys.argv[2]):
    if not line.strip(): continue
    try: obj=json.loads(line)
    except json.JSONDecodeError as error: raise SystemExit(f"Kafka emitted malformed JSON: {error}") from error
    if not isinstance(obj,dict) or not isinstance(obj.get("id"),str):
        raise SystemExit("Kafka emitted a record without a string event ID")
    event_id=obj["id"]
    if event_id in all_ids: raise SystemExit(f"Kafka contains duplicate event ID: {event_id}")
    all_ids.add(event_id)
    if event_id in expected: found[event_id]=obj
missing=set(expected)-set(found)
if missing: raise SystemExit(f"Kafka missing event IDs: {sorted(missing)}")
unexpected=all_ids-set(expected)
if unexpected: raise SystemExit(f"Kafka contains unexpected event IDs: {sorted(unexpected)}")
if os.getenv("INVALID_EVENT_ID") in all_ids: raise SystemExit("invalid event unexpectedly reached Kafka")
for event_id,want in expected.items():
    got=found[event_id]
    for key in ("specversion","id","source","type","subject","data"):
        if got.get(key) != want.get(key): raise SystemExit(f"Kafka payload mismatch for {event_id}.{key}")
    actual=datetime.datetime.fromisoformat(got["time"].replace("Z","+00:00"))
    wanted=datetime.datetime.fromisoformat(want["time"].replace("Z","+00:00"))
    if abs((actual-wanted).total_seconds()) > 1: raise SystemExit(f"Kafka timestamp mismatch for {event_id}")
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
  printf '%s\n' "$output" | awk -v topic="$TOPIC" '
    $2 == topic && $3 ~ /^[0-9]+$/ {
      if ($4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/) {
        print "invalid consumer offset row: " $0 > "/dev/stderr"
        exit 2
      }
      current = $4
      end = $5
      lag = $6
      if (lag < 0 || end < current || lag != end - current) {
        print "inconsistent consumer lag row: " $0 > "/dev/stderr"
        exit 2
      }
      printf "%s\t%s\t%s\t%s\n", $3, current, end, lag
      total += lag
      partitions++
      found = 1
    }
    END { if (!found || partitions != 12) exit 1; printf "TOTAL\t%d\n", total }
  ' | tee "$GENUS_E2E_ARTIFACT_DIR/kafka-archive-lag.tsv" | awk '$1 == "TOTAL" { print $2 }'
}

probe_denied() {
  local label="$1" ips="$2" port="$3" ip output
  local -a ip_list=()
  read -r -a ip_list <<<"$ips"
  ((${#ip_list[@]} > 0)) || fail "no backend IPs found for $label on port $port"
  kubectl exec -n "$NS_ECON" "$NETWORK_PROBE_POD" -- sh -c 'command -v nc >/dev/null' || fail "network probe has no nc client"
  : >"$GENUS_E2E_ARTIFACT_DIR/$label-network.log"
  for ip in "${ip_list[@]}"; do
    if output="$(kubectl exec -n "$NS_ECON" "$NETWORK_PROBE_POD" -- nc -z -w 5 "$ip" "$port" 2>&1)"; then
      fail "OpenMeter identity unexpectedly reached $label backend at $ip:$port"
    fi
    printf '%s\n' "$output" >>"$GENUS_E2E_ARTIFACT_DIR/$label-network.log"
  done
  pass "OpenMeter egress denied to $label backend IPs on port $port"
}

hubble_denies() {
  local cilium_pods pod
  read -r -a cilium_pods <<<"$(kubectl get pods -n kube-system -l k8s-app=cilium -o jsonpath='{.items[*].metadata.name}')"
  [[ "${#cilium_pods[@]}" -gt 0 ]] || fail "Cilium agent pods not found for Hubble CLI"
  : >"$GENUS_E2E_ARTIFACT_DIR/hubble-s3-dropped.jsonl"
  : >"$GENUS_E2E_ARTIFACT_DIR/hubble-kafka-dropped.jsonl"
  for pod in "${cilium_pods[@]}"; do
    kubectl exec -n kube-system "$pod" -c cilium-agent -- hubble status >"$GENUS_E2E_ARTIFACT_DIR/hubble-status-$pod.txt"
    kubectl exec -n kube-system "$pod" -c cilium-agent -- hubble observe --since 5m \
      --from-pod "$NS_ECON/$NETWORK_PROBE_POD" --verdict DROPPED \
      --drop-reason-desc POLICY_DENIED --to-port 9090 -o json \
      >>"$GENUS_E2E_ARTIFACT_DIR/hubble-s3-dropped.jsonl"
    kubectl exec -n kube-system "$pod" -c cilium-agent -- hubble observe --since 5m \
      --from-pod "$NS_ECON/$NETWORK_PROBE_POD" --verdict DROPPED \
      --drop-reason-desc POLICY_DENIED --to-port 9093 -o json \
      >>"$GENUS_E2E_ARTIFACT_DIR/hubble-kafka-dropped.jsonl"
  done
  python3 - "$GENUS_E2E_ARTIFACT_DIR/hubble-s3-dropped.jsonl" "$GENUS_E2E_ARTIFACT_DIR/hubble-kafka-dropped.jsonl" "$S3_BACKEND_IPS" "$KAFKA_BACKEND_IPS" "$NS_ECON" "$NETWORK_PROBE_POD" <<'PY'
import json,sys
expected_source_namespace,expected_source_pod=sys.argv[5:7]
for path,expected_ips,port in ((sys.argv[1],set(sys.argv[3].split(',')),9090),(sys.argv[2],set(sys.argv[4].split(',')),9093)):
    matched_ips=set()
    for line in open(path):
        if not line.strip(): continue
        try: item=json.loads(line)
        except json.JSONDecodeError as error: raise SystemExit(f"{path}: malformed Hubble JSON: {error}") from error
        if not isinstance(item,dict) or not isinstance(item.get("flow"),dict):
            raise SystemExit(f"{path}: Hubble response did not contain a flow object")
        flow=item["flow"]
        source=flow.get("source",{})
        if source.get("namespace") != expected_source_namespace or source.get("pod_name") != expected_source_pod: continue
        ip=flow.get("IP",{})
        l4=flow.get("l4",{})
        tcp=l4.get("TCP",{})
        destination=ip.get("destination")
        if isinstance(destination,list): destinations=set(destination)
        elif isinstance(destination,str): destinations={destination}
        else: destinations=set()
        destination_port=tcp.get("destination_port")
        if (flow.get("verdict") == "DROPPED"
            and flow.get("drop_reason_desc") == "POLICY_DENIED"
            and str(destination_port) == str(port)
            and expected_ips.intersection(destinations)):
            matched_ips.update(expected_ips.intersection(destinations))
    missing=expected_ips-matched_ips
    if missing: raise SystemExit(f"missing Hubble POLICY_DENIED flows from the exact probe pod to {sorted(missing)}:{port}")
PY
  pass "Hubble confirmed exact policy drops to the S3Mock and Kafka backends"
}

openmeter_has_all_events() {
  curl -fsS --max-time 15 -H "Authorization: Bearer $OPENMETER_TOKEN" 'http://127.0.0.1:18888/api/v1/events?limit=500' >"$GENUS_E2E_ARTIFACT_DIR/openmeter-events.json" || return 1
  python3 - "$ALL_EVENT_EVENTS_FILE" "$GENUS_E2E_ARTIFACT_DIR/openmeter-events.json" <<'PY'
import datetime,json,os,sys
expected={}
for line in open(sys.argv[1]):
    if not line.strip(): continue
    event=json.loads(line)
    if not isinstance(event,dict) or not isinstance(event.get("id"),str): raise SystemExit("expected event file contains a record without a string ID")
    if event["id"] in expected: raise SystemExit(f"expected event file contains duplicate ID: {event['id']}")
    expected[event["id"]]=event
payload=json.load(open(sys.argv[2]))
if not isinstance(payload,list): raise SystemExit("OpenMeter response is not an array")
found={}
for item in payload:
    if not isinstance(item,dict) or not isinstance(item.get("event"),dict) or not isinstance(item["event"].get("id"),str):
        raise SystemExit("OpenMeter returned an event without a string ID")
    event_id=item["event"]["id"]
    if event_id in found: raise SystemExit(f"OpenMeter contains duplicate event ID: {event_id}")
    found[event_id]=item["event"]
missing=set(expected)-set(found)
if missing: raise SystemExit(f"OpenMeter missing event IDs: {sorted(missing)}")
unexpected=set(found)-set(expected)
if unexpected: raise SystemExit(f"OpenMeter contains unexpected event IDs: {sorted(unexpected)}")
if os.getenv("INVALID_EVENT_ID") in found: raise SystemExit("invalid event unexpectedly reached OpenMeter")
for event_id,want in expected.items():
    got=found[event_id]
    for key in ("specversion","id","source","type","subject","data"):
        if got.get(key) != want.get(key): raise SystemExit(f"OpenMeter payload mismatch for {event_id}.{key}")
    actual=datetime.datetime.fromisoformat(got["time"].replace("Z","+00:00"))
    wanted=datetime.datetime.fromisoformat(want["time"].replace("Z","+00:00"))
    if abs((actual-wanted).total_seconds()) > 1: raise SystemExit(f"OpenMeter timestamp mismatch for {event_id}")
PY
}

meter_has_expected_sum() {
  curl -fsS --max-time 20 -H "Authorization: Bearer $OPENMETER_TOKEN" --get \
    --data-urlencode "from=$METER_FROM" --data-urlencode "to=$METER_TO" \
    --data-urlencode 'groupBy=pod_namespace' --data-urlencode 'groupBy=pod_name' \
    http://127.0.0.1:18888/api/v1/meters/kubernetes_pod_exec_time/query \
    >"$GENUS_E2E_ARTIFACT_DIR/meter-query.json" || return 1
  python3 - "$GENUS_E2E_ARTIFACT_DIR/meter-query.json" <<'PY'
import json,os,sys
payload=json.load(open(sys.argv[1]))
rows=[row for row in payload.get("data",[]) if row.get("groupBy",{}).get("pod_namespace")=="genus-e2e" and row.get("groupBy",{}).get("pod_name")=="meter-probe"]
observed=sum(float(row["value"]) for row in rows)
print(observed)
expected=float(os.environ.get("METER_EXPECTED_SUM","4.0"))
raise SystemExit(0 if abs(observed-expected)<1e-6 else 1)
PY
}

archive_has_all_events() {
  AWS_ACCESS_KEY_ID="$ARCHIVE_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$ARCHIVE_SECRET_ACCESS_KEY" \
  ARCHIVE_S3_ENDPOINT=http://127.0.0.1:19000 ARCHIVE_S3_BUCKET="$BUCKET" \
  python3 - "$ALL_EVENT_EVENTS_FILE" <<'PY'
import datetime,json,os,sys,tempfile,boto3,duckdb
expected={event["id"]:event for event in map(json.loads,open(sys.argv[1])) if event.get("id")}
found={}; observed_ids=set(); paths=[]
keys=[]
duplicate_rows=0
row_count=0
s3=boto3.client("s3",endpoint_url=os.environ["ARCHIVE_S3_ENDPOINT"],region_name="us-east-1")
with tempfile.TemporaryDirectory(prefix="welkin-parquet-") as temp_dir, duckdb.connect() as db:
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=os.environ["ARCHIVE_S3_BUCKET"],Prefix="events/"):
        for obj in page.get("Contents",[]):
            key=obj["Key"]
            if not key.endswith(".parquet"): continue
            path=os.path.join(temp_dir,f"{len(paths)}.parquet")
            with open(path,"wb") as output:
                output.write(s3.get_object(Bucket=os.environ["ARCHIVE_S3_BUCKET"],Key=key)["Body"].read())
            columns=db.execute("DESCRIBE SELECT * FROM read_parquet(?)",[path]).fetchall()
            names={column[0] for column in columns}
            required={"id","specversion","type","source","time","subject","data"}
            missing=required-names
            if missing: raise SystemExit(f"{key}: missing Parquet columns {sorted(missing)}")
            count,null_ids=db.execute("SELECT count(*), count(*) FILTER (WHERE id IS NULL OR id = '') FROM read_parquet(?)",[path]).fetchone()
            if null_ids: raise SystemExit(f"{key}: {null_ids} rows have missing event IDs")
            paths.append(path)
            keys.append({"key":key,"rows":count,"schema":[{"name":c[0],"type":c[1]} for c in columns]})
            row_count += count
    if paths:
        for row in db.execute("SELECT id,specversion,type,source,time,subject,data FROM read_parquet(?)",[paths]).fetchall():
            event_id,specversion,event_type,source,actual,subject,data=row
            observed_ids.add(event_id)
            if event_id not in expected: continue
            want=expected[event_id]
            if isinstance(data,bytes): data=json.loads(data.decode())
            elif isinstance(data,str): data=json.loads(data)
            for field,value in (("specversion",specversion),("type",event_type),("source",source),("subject",subject)):
                if value != want.get(field): raise SystemExit(f"Parquet payload mismatch for {event_id}.{field}")
            if data != want.get("data"): raise SystemExit(f"Parquet payload mismatch for {event_id}.data")
            if not isinstance(actual,datetime.datetime): raise SystemExit(f"Parquet timestamp has unexpected type for {event_id}: {type(actual).__name__}")
            if actual.tzinfo is None: actual=actual.replace(tzinfo=datetime.timezone.utc)
            wanted=datetime.datetime.fromisoformat(want["time"].replace("Z","+00:00"))
            if abs((actual-wanted).total_seconds()) > 1: raise SystemExit(f"Parquet timestamp mismatch for {event_id}")
            if event_id in found:
                duplicate_rows += 1
                continue
            found[event_id]=row
if set(expected)-set(found): raise SystemExit(f"missing archived event IDs: {sorted(set(expected)-set(found))}")
unexpected=observed_ids-set(expected)
if unexpected: raise SystemExit(f"Parquet archive contains unexpected event IDs: {sorted(unexpected)}")
if duplicate_rows: raise SystemExit(f"Parquet archive contains {duplicate_rows} duplicate event rows")
if row_count != len(expected): raise SystemExit(f"Parquet row count mismatch: expected {len(expected)}, found {row_count}")
if os.getenv("INVALID_EVENT_ID") in observed_ids: raise SystemExit("invalid event unexpectedly reached Parquet archive")
json.dump({"objects":keys,"row_count":row_count,"duplicate_rows":duplicate_rows,"event_ids":sorted(found),"observed_event_ids":sorted(observed_ids)},open(os.path.join(os.path.dirname(sys.argv[1]),"parquet-inspection.json"),"w"),indent=2)
PY
}
