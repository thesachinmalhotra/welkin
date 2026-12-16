#!/usr/bin/env bash
set -euo pipefail

kubectl create namespace openmeter-system --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f genus-e2e/fixtures/cnpg-operator.yaml
kubectl -n flux-system wait --for=condition=Ready helmrepository/cnpg --timeout=180s
kubectl -n flux-system wait --for=condition=Ready helmrelease/cnpg --timeout=600s
kubectl apply -f genus-e2e/fixtures/postgres.yaml
kubectl wait --for=condition=Ready cluster/postgres -n openmeter-system --timeout=600s

postgres_pod="$(kubectl get pods -n openmeter-system -l cnpg.io/cluster=postgres -o jsonpath='{.items[0].metadata.name}')"
postgres_image_ref="$(kubectl get pod "$postgres_pod" -n openmeter-system -o jsonpath='{.spec.containers[0].image}')"
postgres_image_id="$(kubectl get pod "$postgres_pod" -n openmeter-system -o jsonpath='{.status.containerStatuses[0].imageID}')"
postgres_image_digest="${postgres_image_id##*@}"
if [[ ! "$postgres_image_digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then postgres_image_digest="sha256:${postgres_image_id##*sha256:}"; fi
[[ "$postgres_image_digest" =~ ^sha256:[a-f0-9]{64}$ ]] || { echo "PostgreSQL image has no immutable digest: $postgres_image_id" >&2; exit 1; }
postgres_image="${postgres_image_ref%@*}@$postgres_image_digest"
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: genus-e2e-postgres-query
  namespace: openmeter-system
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        app.kubernetes.io/name: openmeter
        app.kubernetes.io/part-of: genus-e2e
    spec:
      restartPolicy: Never
      containers:
        - name: postgres-client
          image: $postgres_image
          command: ["/bin/sh", "-c", "psql -tA \"\$POSTGRES_URL\" -c 'SELECT 1'"]
          env:
            - name: POSTGRES_URL
              valueFrom:
                secretKeyRef:
                  name: postgres-app
                  key: uri
EOF
kubectl -n openmeter-system wait --for=condition=Complete job/genus-e2e-postgres-query --timeout=180s
kubectl -n openmeter-system logs job/genus-e2e-postgres-query | tee "$GENUS_E2E_ARTIFACT_DIR/postgres-query.log" | grep -qx '1'
kubectl -n openmeter-system delete job genus-e2e-postgres-query --wait=false

clickhouse_password="$(openssl rand -hex 32)"
openssl req -x509 -nodes -newkey rsa:2048 -sha256 -days 2 \
  -keyout /tmp/clickhouse-tls.key -out /tmp/clickhouse-tls.crt \
  -subj "/CN=clickhouse-service.openmeter-system.svc.cluster.local" \
  -addext "subjectAltName=DNS:clickhouse-service.openmeter-system.svc.cluster.local,DNS:clickhouse-service.openmeter-system.svc" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign"
kubectl -n openmeter-system create secret tls welkin-clickhouse-tls \
  --cert=/tmp/clickhouse-tls.crt --key=/tmp/clickhouse-tls.key --dry-run=client -o yaml | kubectl apply -f -
kubectl -n openmeter-system create secret generic welkin-clickhouse-auth \
  --from-literal=password="$clickhouse_password" --dry-run=client -o yaml | kubectl apply -f -
rm -f /tmp/clickhouse-tls.key
rm -f /tmp/clickhouse-tls.crt
kubectl apply -f genus-e2e/fixtures/clickhouse-init.yaml
kubectl -n flux-system create configmap clickhouse-values \
  --from-file=values.yaml=genus-e2e/fixtures/clickhouse-values.yaml \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f genus-e2e/fixtures/clickhouse-operator.yaml
kubectl -n flux-system wait --for=condition=Ready helmrepository/altinity --timeout=180s
kubectl -n flux-system wait --for=condition=Ready helmrelease/clickhouse --timeout=600s
kubectl -n openmeter-system wait \
  --for=jsonpath='{.status.status}'=Completed \
  clickhouseinstallations.clickhouse.altinity.com/clickhouse --timeout=600s

clickhouse_pod="$(kubectl get pods -n openmeter-system \
  -l clickhouse.altinity.com/chi=clickhouse \
  -o jsonpath='{.items[0].metadata.name}')"
[[ -n "$clickhouse_pod" ]] || {
  echo "ClickHouseInstallation completed without a ClickHouse pod" >&2
  kubectl -n openmeter-system get clickhouseinstallations.clickhouse.altinity.com/clickhouse -o yaml >&2
  kubectl -n openmeter-system get statefulsets,pods -o wide >&2
  exit 1
}
kubectl -n openmeter-system wait --for=condition=Ready "pod/$clickhouse_pod" --timeout=600s
clickhouse_image_ref="$(kubectl get pod "$clickhouse_pod" -n openmeter-system -o jsonpath='{.spec.containers[0].image}')"
clickhouse_image_id="$(kubectl get pod "$clickhouse_pod" -n openmeter-system -o jsonpath='{.status.containerStatuses[0].imageID}')"
clickhouse_image_digest="${clickhouse_image_id##*@}"
if [[ ! "$clickhouse_image_digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then clickhouse_image_digest="sha256:${clickhouse_image_id##*sha256:}"; fi
[[ "$clickhouse_image_digest" =~ ^sha256:[a-f0-9]{64}$ ]] || { echo "ClickHouse image has no immutable digest: $clickhouse_image_id" >&2; exit 1; }
clickhouse_image="${clickhouse_image_ref%@*}@$clickhouse_image_digest"
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: genus-e2e-clickhouse-client
  namespace: openmeter-system
data:
  config.xml: |
    <clickhouse>
      <openSSL>
        <client>
          <loadDefaultCAFile>false</loadDefaultCAFile>
          <caConfig>/tmp/clickhouse-tls/tls.crt</caConfig>
          <invalidCertificateHandler>
            <name>RejectCertificateHandler</name>
          </invalidCertificateHandler>
        </client>
      </openSSL>
    </clickhouse>
EOF
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: genus-e2e-clickhouse-tls
  namespace: openmeter-system
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        app.kubernetes.io/name: openmeter
        app.kubernetes.io/part-of: genus-e2e
    spec:
      restartPolicy: Never
      containers:
        - name: clickhouse-client
          image: $clickhouse_image
          command: ["/bin/sh", "-c"]
          args:
            - >-
              clickhouse-client
              --config-file=/tmp/clickhouse-client-config.xml
              --host=clickhouse-service.openmeter-system.svc.cluster.local
              --port=9440 --secure --user=welkin
              --password="\$CLICKHOUSE_PASSWORD"
              --query="SELECT 1"
          env:
            - name: CLICKHOUSE_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: welkin-clickhouse-auth
                  key: password
          volumeMounts:
            - name: client-config
              mountPath: /tmp/clickhouse-client-config.xml
              subPath: config.xml
              readOnly: true
            - name: ca
              mountPath: /tmp/clickhouse-tls
              readOnly: true
      volumes:
        - name: client-config
          configMap:
            name: genus-e2e-clickhouse-client
        - name: ca
          secret:
            secretName: welkin-clickhouse-tls
EOF
kubectl -n openmeter-system wait --for=condition=Complete job/genus-e2e-clickhouse-tls --timeout=180s
kubectl -n openmeter-system logs job/genus-e2e-clickhouse-tls | tee "$GENUS_E2E_ARTIFACT_DIR/clickhouse-tls-query.log" | grep -qx '1'
kubectl -n openmeter-system delete job genus-e2e-clickhouse-tls --wait=false

kubectl -n welkin-system create secret generic welkin-openmeter-token \
  --from-literal=OPENMETER_API_KEY="$(openssl rand -hex 32)" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n welkin-system create secret generic welkin-archive-s3 \
  --from-literal=ARCHIVE_ACCESS_KEY_ID=genus-e2e \
  --from-literal=ARCHIVE_SECRET_ACCESS_KEY="$(openssl rand -hex 32)" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f genus-e2e/fixtures/storage.yaml
kubectl -n welkin-system wait --for=jsonpath='{.status.phase}'=Bound pvc/s3mock-data --timeout=180s
kubectl -n welkin-system rollout status deployment/s3mock --timeout=180s
