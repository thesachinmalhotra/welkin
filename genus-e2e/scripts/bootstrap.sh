#!/usr/bin/env bash
set -euo pipefail

: "${ARTIFACT_DIGEST:?build job must provide the immutable OCI digest}"
: "${GITHUB_ACTOR:?GitHub actor is required for GHCR authentication}"
: "${GITHUB_TOKEN:?GitHub token is required for GHCR authentication}"
[[ "$ARTIFACT_DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]

helm repo add cilium https://helm.cilium.io/ --force-update
helm repo update
api_server_ip="$(kubectl get node welkin-genus-e2e-control-plane -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
test -n "$api_server_ip"
helm upgrade --install cilium cilium/cilium --version 1.17.16 --namespace kube-system \
  --set ipam.mode=kubernetes --set kubeProxyReplacement=true \
  --set k8sServiceHost="$api_server_ip" --set k8sServicePort=6443 \
  --set hubble.relay.enabled=true --set encryption.enabled=true --set encryption.type=wireguard
kubectl -n kube-system wait --for=condition=Ready pod -l k8s-app=cilium --timeout=300s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
kubectl wait --for=condition=Ready nodes --all --timeout=300s

flux install --version=v2.7.5 --components=source-controller,helm-controller,kustomize-controller,notification-controller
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
kubectl apply -f clusters/dev/kustomization.yaml
kubectl -n flux-system wait --for=condition=Ready kustomization/welkin-foundation --timeout=900s
