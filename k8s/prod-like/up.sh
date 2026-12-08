#!/usr/bin/env bash
# Create the prod-like minikube cluster that the production overlay (#131)
# is verified against, then deploy onto it with:
#
#   skaffold run --kube-context prod-like
#
# It is a second minikube profile, separate from the default "minikube"
# one the dev loop uses, so the overlay never lands on the dev cluster.
# What it adds over a stock minikube:
#
#   Calico         minikube's default CNI ignores NetworkPolicy (#56); Calico
#                  enforces it.
#   Envoy Gateway  a Gateway API implementation, plus the Gateway API CRDs,
#                  for TLS at the edge (#52).
#   cert-manager   issues the certificates for that edge (#52).
#
# Safe to re-run: an existing cluster is started rather than recreated, and
# the add-ons are upgraded in place. Tear it all down with:
#
#   minikube delete -p prod-like
#
# Resources can be overridden: CPUS=4 MEMORY=10g k8s/prod-like/up.sh
set -euo pipefail

PROFILE=prod-like
# Same version as the dev cluster and the Helm guardrail's kubeconform
# schemas (.github/workflows/helm-guardrail.yml).
KUBERNETES_VERSION=v1.35.1
ENVOY_GATEWAY_VERSION=v1.10.0
CERT_MANAGER_VERSION=v1.21.3
CPUS=${CPUS:-6}
MEMORY=${MEMORY:-12g}

# A second cluster on one host commonly exhausts the kernel's inotify limits
# (the Linux default of 128 instances is the usual one), and the symptom is
# far from the cause: kube-proxy exits with "too many open files", Service
# IPs never route, and Calico's install-cni times out reaching 10.96.0.1.
# Check up front instead; these are the values kind recommends.
if [ "$(uname -s)" = Linux ]; then
  instances=$(sysctl -n fs.inotify.max_user_instances)
  watches=$(sysctl -n fs.inotify.max_user_watches)
  if [ "$instances" -lt 512 ] || [ "$watches" -lt 524288 ]; then
    echo "error: inotify limits too low for a second cluster" \
      "(max_user_instances=$instances, max_user_watches=$watches). Raise them:" >&2
    echo "  sudo sysctl -w fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288" >&2
    echo "(add both to /etc/sysctl.d/ to keep them across reboots)" >&2
    exit 1
  fi
fi

# `minikube start -p` makes the new cluster kubectl's current context, which
# would silently point the dev loop (skaffold dev, plain kubectl) at this
# cluster. Put the previous context back on the way out; the prod-like
# Skaffold profile names its context explicitly and doesn't need it.
previous_context=$(kubectl config current-context 2>/dev/null || true)
restore_context() {
  if [ -n "$previous_context" ] && [ "$previous_context" != "$PROFILE" ]; then
    kubectl config use-context "$previous_context" >/dev/null
  fi
}
trap restore_context EXIT

# --cni only applies at creation; an existing profile keeps whatever it was
# created with, so refuse one that was created without Calico.
if minikube profile list -o json 2>/dev/null | grep -q "\"Name\":\"$PROFILE\""; then
  minikube start -p "$PROFILE"
  if ! kubectl --context "$PROFILE" get daemonset calico-node -n kube-system >/dev/null 2>&1; then
    echo "error: minikube profile '$PROFILE' exists without Calico." >&2
    echo "Recreate it: minikube delete -p $PROFILE && $0" >&2
    exit 1
  fi
else
  minikube start -p "$PROFILE" --cni=calico \
    --kubernetes-version="$KUBERNETES_VERSION" --cpus="$CPUS" --memory="$MEMORY"
fi

kubectl --context "$PROFILE" rollout status daemonset/calico-node -n kube-system --timeout=5m

helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --kube-context "$PROFILE" --version "$ENVOY_GATEWAY_VERSION" \
  --namespace envoy-gateway-system --create-namespace --wait --timeout 5m

helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --kube-context "$PROFILE" --version "$CERT_MANAGER_VERSION" \
  --namespace cert-manager --create-namespace --set crds.enabled=true \
  --wait --timeout 5m

echo
echo "prod-like cluster ready. Deploy with: skaffold run --kube-context prod-like"
