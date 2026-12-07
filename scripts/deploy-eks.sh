#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT INT TERM

log() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

read_configmap_value() {
  local key="$1"
  awk -F': *' -v k="$key" '$1 ~ "^[[:space:]]*" k "$" { gsub(/"/, "", $2); print $2; exit }' "${ROOT_DIR}/k8s/configmap.yaml"
}

for cmd in aws kubectl docker eksctl; do
  require_cmd "$cmd"
done

AWS_REGION="${AWS_REGION:-$(read_configmap_value AWS_REGION)}"
AWS_REGION="${AWS_REGION:-ap-south-1}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-my-eks-cluster}"
NAMESPACE="${NAMESPACE:-s3-app}"
SA_NAME="${SA_NAME:-s3-app-sa}"
POLICY_NAME="${POLICY_NAME:-eks-s3-file-manager-policy}"
ECR_REPO="${ECR_REPO:-s3-k8s-app}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"
DOCKER_PLATFORM="${DOCKER_PLATFORM:-linux/amd64}"
SKIP_IRSA="${SKIP_IRSA:-false}"

AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
S3_BUCKET_NAME="${S3_BUCKET_NAME:-$(read_configmap_value S3_BUCKET_NAME)}"
if [[ -z "${S3_BUCKET_NAME}" || "${S3_BUCKET_NAME}" == "REPLACE_WITH_YOUR_S3_BUCKET_NAME" ]]; then
  S3_BUCKET_NAME="eks-s3-lab-${AWS_ACCOUNT_ID}-${AWS_REGION}"
fi
S3_PREFIX="${S3_PREFIX:-$(read_configmap_value S3_PREFIX)}"
S3_PREFIX="${S3_PREFIX:-eks-lab}"

ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
ECR_URI="${ECR_REGISTRY}/${ECR_REPO}:${IMAGE_TAG}"
POLICY_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${POLICY_NAME}"

log "Account: ${AWS_ACCOUNT_ID} | Region: ${AWS_REGION} | Cluster: ${EKS_CLUSTER_NAME}"
log "Bucket: s3://${S3_BUCKET_NAME}/${S3_PREFIX} | Image: ${ECR_URI}"

log "[1/7] Updating kubeconfig for EKS cluster '${EKS_CLUSTER_NAME}'..."
aws eks update-kubeconfig --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" >/dev/null
kubectl get nodes >/dev/null || die "Unable to reach EKS cluster '${EKS_CLUSTER_NAME}'"

log "[2/7] Ensuring S3 bucket 's3://${S3_BUCKET_NAME}' exists..."
if ! aws s3api head-bucket --bucket "${S3_BUCKET_NAME}" 2>/dev/null; then
  if [[ "${AWS_REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${S3_BUCKET_NAME}" --region "${AWS_REGION}" >/dev/null
  else
    aws s3api create-bucket \
      --bucket "${S3_BUCKET_NAME}" \
      --region "${AWS_REGION}" \
      --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
  fi
  log "Created S3 bucket: ${S3_BUCKET_NAME}"
else
  log "Using existing S3 bucket: ${S3_BUCKET_NAME}"
fi

log "[3/7] Ensuring least-privilege IAM policy '${POLICY_NAME}' exists..."
sed -e "s|\${S3_BUCKET_NAME}|${S3_BUCKET_NAME}|g" \
    -e "s|\${S3_PREFIX}|${S3_PREFIX}|g" \
    "${ROOT_DIR}/iam/s3-app-policy.json.template" > "${TMP_DIR}/s3-app-policy.json"

if ! aws iam get-policy --policy-arn "${POLICY_ARN}" >/dev/null 2>&1; then
  aws iam create-policy \
    --policy-name "${POLICY_NAME}" \
    --policy-document "file://${TMP_DIR}/s3-app-policy.json" >/dev/null
  log "Created IAM policy: ${POLICY_ARN}"
else
  log "Using existing IAM policy: ${POLICY_ARN}"
fi

log "[4/7] Building and pushing container image to Amazon ECR..."
if ! aws ecr describe-repositories --repository-names "${ECR_REPO}" --region "${AWS_REGION}" >/dev/null 2>&1; then
  aws ecr create-repository --repository-name "${ECR_REPO}" --region "${AWS_REGION}" >/dev/null
fi

aws ecr get-login-password --region "${AWS_REGION}" \
  | docker login --username AWS --password-stdin "${ECR_REGISTRY}" >/dev/null

docker build --platform "${DOCKER_PLATFORM}" -t "${ECR_URI}" "${ROOT_DIR}"
docker push "${ECR_URI}"

log "[5/7] Applying Namespace and ConfigMap..."
kubectl apply -f "${ROOT_DIR}/k8s/namespace.yaml"

sed -e "s|S3_BUCKET_NAME: .*|S3_BUCKET_NAME: \"${S3_BUCKET_NAME}\"|" \
    -e "s|AWS_REGION: .*|AWS_REGION: \"${AWS_REGION}\"|" \
    -e "s|S3_PREFIX: .*|S3_PREFIX: \"${S3_PREFIX}\"|" \
    "${ROOT_DIR}/k8s/configmap.yaml" > "${TMP_DIR}/configmap.yaml"
kubectl apply -f "${TMP_DIR}/configmap.yaml"

log "[6/7] Configuring ServiceAccount (${SA_NAME})..."
if [[ "${SKIP_IRSA}" == "true" ]]; then
  warn "SKIP_IRSA=true; applying k8s/serviceaccount.yaml without eksctl IRSA."
  kubectl apply -f "${ROOT_DIR}/k8s/serviceaccount.yaml"
else
  eksctl utils associate-iam-oidc-provider \
    --region "${AWS_REGION}" \
    --cluster "${EKS_CLUSTER_NAME}" \
    --approve

  eksctl create iamserviceaccount \
    --cluster "${EKS_CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --namespace "${NAMESPACE}" \
    --name "${SA_NAME}" \
    --attach-policy-arn "${POLICY_ARN}" \
    --override-existing-serviceaccounts \
    --approve
fi

log "[7/7] Deploying application and waiting for rollout..."
sed "s|image: s3-k8s-app:1.0.0|image: ${ECR_URI}|" \
  "${ROOT_DIR}/k8s/deployment.yaml" > "${TMP_DIR}/deployment.yaml"
kubectl apply -f "${TMP_DIR}/deployment.yaml"
kubectl apply -f "${ROOT_DIR}/k8s/service.yaml"

kubectl -n "${NAMESPACE}" rollout status deployment/s3-file-manager --timeout=180s
kubectl -n "${NAMESPACE}" get pods,svc -o wide

LB_HOST="$(kubectl -n "${NAMESPACE}" get svc s3-file-manager -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
LB_IP="$(kubectl -n "${NAMESPACE}" get svc s3-file-manager -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
ENDPOINT="${LB_HOST:-${LB_IP}}"

echo ""
if [[ -n "${ENDPOINT}" ]]; then
  log "Application LoadBalancer endpoint: http://${ENDPOINT}"
  echo "  curl -s http://${ENDPOINT}/healthz"
  echo "  curl -s http://${ENDPOINT}/api/s3/status"
else
  log "LoadBalancer external address is still provisioning. Check with:"
  echo "  kubectl -n ${NAMESPACE} get svc s3-file-manager -w"
  echo "Or test immediately via port-forward:"
  echo "  kubectl -n ${NAMESPACE} port-forward svc/s3-file-manager 8080:80"
  echo "  curl -s http://localhost:8080/api/s3/status"
fi
