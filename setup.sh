#!/usr/bin/env bash
# One-command setup for the take-home:
#   1. create (or reuse) a kind cluster called "demo"
#   2. install the ingress-nginx controller
#   3. build the service image and load it into the cluster
#   4. install ./chart as release "demo" in namespace "demo"
#
# Idempotent: every step either checks first or uses an "upgrade --install"
# style command, so running it again just re-applies the same state.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-demo}"
NAMESPACE="${NAMESPACE:-demo}"
RELEASE="${RELEASE:-demo}"
IMAGE_REPO="${IMAGE_REPO:-demo-service}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"
INGRESS_CHART_VERSION="${INGRESS_CHART_VERSION:-4.15.1}"   # latest on 4 Dec 2026 (controller v1.15.1)
HTTP_PORT="${HTTP_PORT:-80}"     # host port that reaches the ingress controller

KCTX="kind-${CLUSTER_NAME}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${IMAGE_REPO}:${IMAGE_TAG}"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---- 0. prerequisites ------------------------------------------------------
for cmd in docker kind kubectl helm; do
  command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' is not installed or not on PATH"
done
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon (is Docker running?)"

# ---- 1. kind cluster -------------------------------------------------------
# grep without -q: with pipefail, `grep -q` exiting early can kill `kind` with
# SIGPIPE and make the whole test false even though the cluster exists.
if kind get clusters 2>/dev/null | grep -x "$CLUSTER_NAME" >/dev/null; then
  log "kind cluster '$CLUSTER_NAME' already exists, reusing it"
  # Re-write the kubeconfig entry and make it the current context, in case it
  # was deleted or switched since the cluster was created.
  kind export kubeconfig --name "$CLUSTER_NAME"
else
  log "creating kind cluster '$CLUSTER_NAME'"
  # Map host port -> node port 80 so the ingress controller (which binds
  # hostPort 80 on the node) is reachable from this machine.
  kind create cluster --name "$CLUSTER_NAME" --wait 120s --config - <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 80
        hostPort: ${HTTP_PORT}
        protocol: TCP
EOF
fi

# Label the node so the ingress controller is scheduled where port 80 is
# mapped. --overwrite keeps it idempotent.
kubectl --context "$KCTX" label nodes --all ingress-ready=true --overwrite >/dev/null

# ---- 2. ingress-nginx ------------------------------------------------------
log "installing ingress-nginx (chart ${INGRESS_CHART_VERSION})"
helm upgrade --install ingress-nginx ingress-nginx \
  --repo https://kubernetes.github.io/ingress-nginx \
  --version "$INGRESS_CHART_VERSION" \
  --kube-context "$KCTX" \
  --namespace ingress-nginx --create-namespace \
  --wait --timeout 5m \
  -f - <<'EOF'
controller:
  # Bind 80 on the kind node itself; kind's extraPortMappings forwards the
  # host port to it. No cloud LoadBalancer exists in kind.
  hostPort:
    enabled: true
  service:
    type: NodePort
  nodeSelector:
    ingress-ready: "true"
  tolerations:
    - key: node-role.kubernetes.io/control-plane
      operator: Exists
      effect: NoSchedule
  publishService:
    enabled: false
  extraArgs:
    publish-status-address: localhost
EOF

# ---- 3. build and load the image -------------------------------------------
log "building image ${IMAGE}"
# --provenance/--sbom off: attestation manifests make `kind load` fail with
# Docker's containerd image store ("content digest not found").
docker build --provenance=false --sbom=false -t "$IMAGE" "$ROOT_DIR/service"

log "loading ${IMAGE} into kind cluster '$CLUSTER_NAME'"
if ! kind load docker-image "$IMAGE" --name "$CLUSTER_NAME"; then
  # Fallback: import straight into the node's containerd.
  log "kind load failed, importing with ctr instead"
  docker save "$IMAGE" | docker exec -i "${CLUSTER_NAME}-control-plane" \
    ctr --namespace k8s.io images import -
fi

# ---- 4. the application chart ----------------------------------------------
log "installing chart as release '$RELEASE' in namespace '$NAMESPACE'"
# Retry: right after ingress-nginx starts, its admission webhook can briefly
# refuse connections, which makes creating the Ingress fail.
for attempt in 1 2 3; do
  if helm upgrade --install "$RELEASE" "$ROOT_DIR/chart" \
       --kube-context "$KCTX" \
       --namespace "$NAMESPACE" --create-namespace \
       --set image.repository="$IMAGE_REPO" \
       --set image.tag="$IMAGE_TAG" \
       --wait --timeout 3m; then
    break
  fi
  [ "$attempt" -eq 3 ] && die "helm install of '$RELEASE' failed 3 times"
  log "attempt $attempt failed, retrying in 10s"
  sleep 10
done

# ---- 5. smoke test (informational) -----------------------------------------
# helm --wait above already guarantees the pods are Ready. This just shows the
# end-to-end path through the ingress; it warns instead of failing because the
# host port can be unreachable in some CI setups.
log "smoke test: GET http://localhost:${HTTP_PORT}/ with Host: demo.local"
for _ in $(seq 1 30); do
  if body="$(curl -fsS -H 'Host: demo.local' "http://localhost:${HTTP_PORT}/" 2>/dev/null)"; then
    echo "$body"
    log "done"
    exit 0
  fi
  sleep 2
done
echo "WARNING: ingress did not answer yet; pods are Ready, see README to verify." >&2
