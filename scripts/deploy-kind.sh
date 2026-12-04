#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="${KIND_CLUSTER_NAME:-my-first-cluster}"
IMAGE_NAME="s3-k8s-app:1.0.0"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

run_kubectl() {
  if command -v kubectl >/dev/null 2>&1; then
    kubectl "$@"
  else
    docker exec -i "${CLUSTER_NAME}-control-plane" kubectl "$@"
  fi
}

echo "[1/4] Building Docker image ${IMAGE_NAME}..."
docker build -t "${IMAGE_NAME}" "${ROOT_DIR}"

echo "[2/4] Loading image into kind cluster '${CLUSTER_NAME}'..."
kind load docker-image "${IMAGE_NAME}" --name "${CLUSTER_NAME}"

echo "[3/4] Applying Kubernetes manifests..."
for f in namespace.yaml configmap.yaml deployment.yaml service.yaml; do
  run_kubectl apply -f - < "${ROOT_DIR}/k8s/${f}"
done

echo "[4/4] Waiting for rollout..."
run_kubectl -n s3-app rollout status deployment/s3-file-manager --timeout=90s
run_kubectl -n s3-app get pods,svc -o wide

NODE_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${CLUSTER_NAME}-worker")"
echo ""
echo "App is running! Test from this host with:"
echo "  curl http://${NODE_IP}:30080/healthz"
echo "  curl http://${NODE_IP}:30080/api/s3/status"
echo "Or open http://${NODE_IP}:30080 via SSH port-forward: ssh -L 30080:${NODE_IP}:30080 ubuntu@<EC2_IP>"
