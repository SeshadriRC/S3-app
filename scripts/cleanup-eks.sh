#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

read_configmap_value() {
  local key="$1"
  awk -F': *' -v k="$key" '$1 ~ "^[[:space:]]*" k "$" { gsub(/"/, "", $2); print $2; exit }' "${ROOT_DIR}/k8s/configmap.yaml"
}

AWS_REGION="${AWS_REGION:-$(read_configmap_value AWS_REGION)}"
AWS_REGION="${AWS_REGION:-ap-south-1}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-my-eks-cluster}"
NAMESPACE="${NAMESPACE:-s3-app}"
SA_NAME="${SA_NAME:-s3-app-sa}"
POLICY_NAME="${POLICY_NAME:-eks-s3-file-manager-policy}"
ECR_REPO="${ECR_REPO:-s3-k8s-app}"
DELETE_AWS_RESOURCES="${DELETE_AWS_RESOURCES:-false}"

AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
S3_BUCKET_NAME="${S3_BUCKET_NAME:-$(read_configmap_value S3_BUCKET_NAME)}"
POLICY_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:policy/${POLICY_NAME}"

log "Removing IRSA ServiceAccount '${SA_NAME}' (if present)..."
if command -v eksctl >/dev/null 2>&1; then
  eksctl delete iamserviceaccount \
    --cluster "${EKS_CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --namespace "${NAMESPACE}" \
    --name "${SA_NAME}" || true
else
  warn "eksctl not found; skipping iamserviceaccount deletion."
fi

log "Deleting Kubernetes namespace '${NAMESPACE}'..."
kubectl delete namespace "${NAMESPACE}" --ignore-not-found=true

if [[ "${DELETE_AWS_RESOURCES}" == "true" ]]; then
  log "Deleting IAM policy '${POLICY_ARN}'..."
  aws iam delete-policy --policy-arn "${POLICY_ARN}" || true

  log "Deleting ECR repository '${ECR_REPO}'..."
  aws ecr delete-repository --repository-name "${ECR_REPO}" --region "${AWS_REGION}" --force || true

  if [[ -n "${S3_BUCKET_NAME}" && "${S3_BUCKET_NAME}" != "REPLACE_WITH_YOUR_S3_BUCKET_NAME" ]]; then
    log "Deleting S3 bucket 's3://${S3_BUCKET_NAME}'..."
    aws s3 rb "s3://${S3_BUCKET_NAME}" --force || true
  fi
else
  log "Preserved AWS resources (IAM policy, ECR repo, S3 bucket)."
  log "Set DELETE_AWS_RESOURCES=true to also delete IAM policy, ECR repo, and S3 bucket."
fi
