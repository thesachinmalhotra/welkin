#!/usr/bin/env bash
set -euo pipefail

kubectl -n welkin-system apply -f genus-e2e/fixtures/kafka-probe-user.yaml

kafka_ca="$(kubectl get secret welkin-kafka-cluster-ca-cert -n welkin-system -o jsonpath='{.data.ca\.crt}' | base64 -d)"
clickhouse_ca="$(kubectl get secret welkin-clickhouse-tls -n openmeter-system -o jsonpath='{.data.tls\.crt}' | base64 -d)"
validate_ca_certificate() {
  local name="$1" certificate="$2"
  [[ -n "$certificate" ]] || {
    echo "$name CA certificate is empty or its Secret key is missing" >&2
    return 1
  }
  printf '%s\n' "$certificate" | openssl x509 -noout -checkend 0 >/dev/null 2>&1 || {
    echo "$name CA certificate is invalid or expired" >&2
    return 1
  }
  printf '%s\n' "$certificate" | openssl x509 -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE' || {
    echo "$name certificate is not marked as a CA" >&2
    return 1
  }
}
validate_ca_certificate Kafka "$kafka_ca"
validate_ca_certificate ClickHouse "$clickhouse_ca"
{
  echo 'caRootCertificates:'
  echo '  kafka: |'
  printf '%s\n' "$kafka_ca" | sed 's/^/    /'
  echo '  clickhouse: |'
  printf '%s\n' "$clickhouse_ca" | sed 's/^/    /'
} >/tmp/openmeter-ca-values.yaml
kubectl -n openmeter-system create configmap welkin-openmeter-ca-values \
  --from-file=values.yaml=/tmp/openmeter-ca-values.yaml --dry-run=client -o yaml | kubectl apply -f -
rm -f /tmp/openmeter-ca-values.yaml

postgres_url="$(kubectl get secret postgres-app -n openmeter-system -o jsonpath='{.data.uri}' | base64 -d)"
clickhouse_password="$(kubectl get secret welkin-clickhouse-auth -n openmeter-system -o jsonpath='{.data.password}' | base64 -d)"
kafka_password="$(kubectl get secret welkin-openmeter-kafka -n welkin-system -o jsonpath='{.data.password}' | base64 -d)"
test -n "$postgres_url" && test -n "$clickhouse_password" && test -n "$kafka_password"
kubectl -n openmeter-system create secret generic welkin-openmeter-runtime \
  --from-literal=POSTGRES_URL="$postgres_url" \
  --from-literal=AGGREGATION_CLICKHOUSE_PASSWORD="$clickhouse_password" \
  --from-literal=INGEST_KAFKA_SASL_PASSWORD="$kafka_password" \
  --from-literal=SINK_KAFKA_SASL_PASSWORD="$kafka_password" \
  --from-literal=BALANCEWORKER_KAFKA_SASL_PASSWORD="$kafka_password" \
  --from-literal=NOTIFICATION_CONSUMER_KAFKA_SASL_PASSWORD="$kafka_password" \
  --from-literal=BILLING_WORKER_KAFKA_SASL_PASSWORD="$kafka_password" \
  --dry-run=client -o yaml | kubectl apply -f -

# All app-stage dependencies and runtime inputs now exist; only now let Flux
# reconcile OpenMeter, Collector, Economic, and Archive HelmReleases.
kubectl -n flux-system patch kustomization welkin-apps --type=merge -p '{"spec":{"suspend":false}}'
