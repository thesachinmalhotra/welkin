#!/usr/bin/env bash
set -euo pipefail

: "${ARTIFACT_DIGEST:?build job must provide the immutable OCI digest}"
: "${ARTIFACT:?build job must provide the OCI artifact URL}"
: "${GITHUB_ACTOR:?GitHub actor is required for GHCR authentication}"
: "${GITHUB_TOKEN:?GitHub token is required for GHCR authentication}"
[[ "$ARTIFACT_DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]
[[ "$ARTIFACT" == oci://* ]]

helm repo add cilium https://helm.cilium.io/ --force-update
helm repo update
api_server_ip="$(kubectl get node welkin-genus-e2e-control-plane -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
test -n "$api_server_ip"
helm upgrade --install cilium cilium/cilium --version 1.19.12 --namespace kube-system \
  --set ipam.mode=kubernetes --set kubeProxyReplacement=true \
  --set k8sServiceHost="$api_server_ip" --set k8sServicePort=6443 \
  --set hubble.enabled=true --set hubble.relay.enabled=true \
  --set encryption.enabled=true --set encryption.type=wireguard
kubectl -n kube-system wait --for=condition=Ready pod -l k8s-app=cilium --timeout=300s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
kubectl -n kube-system rollout status deployment/hubble-relay --timeout=180s
kubectl wait --for=condition=Ready nodes --all --timeout=300s

flux install --version=v2.8.0 --components=source-controller,helm-controller,kustomize-controller,notification-controller
kubectl -n flux-system wait --for=condition=Available \
  deployment/source-controller deployment/helm-controller \
  deployment/kustomize-controller deployment/notification-controller --timeout=180s

kubectl -n flux-system create secret docker-registry ghcr-auth \
  --docker-server=ghcr.io --docker-username="$GITHUB_ACTOR" --docker-password="$GITHUB_TOKEN" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f clusters/dev/runtime-config.yaml
awk -v digest="$ARTIFACT_DIGEST" '
  /digest: REPLACE_WITH_PINNED_DIGEST/ { sub("REPLACE_WITH_PINNED_DIGEST", digest) }
  /^  url:/ { print; print "  secretRef:"; print "    name: ghcr-auth"; next }
  { print }
' clusters/dev/ocirepo.yaml >/tmp/ocirepo.yaml
kubectl apply -f /tmp/ocirepo.yaml
kubectl -n flux-system wait --for=condition=Ready ocirepository/welkin --timeout=180s

# Pull the exact immutable artifact under test. Flux build then applies the
# in-cluster Kustomization's real postBuild substitutions to these local files.
mkdir -p /tmp/welkin-artifact
flux pull artifact "${ARTIFACT}@${ARTIFACT_DIGEST}" \
  --creds "$GITHUB_ACTOR:$GITHUB_TOKEN" --output /tmp/welkin-artifact

apply_flux_stage() {
  local target="$1" suspend="$2"
  awk -v target="$target" -v suspend="$suspend" '
    /^---$/ { document++; if (document == target) print; next }
    document == target && suspend == "true" && /^spec:/ {
      print
      print "  suspend: true"
      next
    }
    document == target {
      print
    }
  ' clusters/dev/kustomization.yaml | kubectl apply -f -
}

validate_flux_stage() {
  local name="$1" path="$2" reconcile="${3:-true}"
  echo "==> Flux render + Kubernetes server-side schema validation: $name"
  flux build kustomization "$name" --path "/tmp/welkin-artifact/$path" --strict-substitute |
    kubectl apply --server-side --dry-run=server --field-manager=kustomize-controller --validate=strict -f -
  if [[ "$reconcile" == "true" ]]; then
    kubectl -n flux-system patch kustomization "$name" --type=merge -p '{"spec":{"suspend":false}}'
  fi
}

# Validate each stage against the API server after its required CRDs exist,
# before allowing Flux to reconcile that stage for real.
apply_flux_stage 1 true
# Server-side dry-run validates Namespace objects but does not persist them.
# Apply the signed artifact's namespace prerequisites first so namespaced
# HelmReleases in this same foundation stage can be validated by the API.
kubectl apply --server-side --field-manager=kustomize-controller -k /tmp/welkin-artifact/foundation/namespaces
validate_flux_stage welkin-foundation foundation
kubectl -n flux-system wait --for=condition=Ready kustomization/welkin-foundation --timeout=900s

# Strimzi needs this externally supplied SCRAM password before reconciling the
# KafkaUser. Keep it outside the signed artifact, as the runtime contract requires.
kubectl -n welkin-system create secret generic welkin-openmeter-kafka \
  --from-literal=password="$(openssl rand -hex 32)" --dry-run=client -o yaml | kubectl apply -f -

apply_flux_stage 2 true
validate_flux_stage welkin-infra infra

apply_flux_stage 3 true
# Validate the app payload now, but don't reconcile it until its external
# databases, object-store credentials, and runtime ConfigMaps have been provisioned.
validate_flux_stage welkin-apps apps false
