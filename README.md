# Kubernetes AWS S3 File Manager (Amazon EKS Practical Lab)

A lightweight **FastAPI + Boto3** Kubernetes application built for hands-on **Amazon EKS** practicals with **AWS S3** using **Amazon ECR**, **IRSA (IAM Roles for Service Accounts)**, **EKS Pod Identity**, or **Kubernetes Secrets** (fallback).

## Repository Structure

- `app/main.py` — FastAPI REST API + Boto3 S3 client (`/healthz`, `/readyz`, `/api/s3/status`, `/api/files`, `/api/files/upload`, `/api/files/text`, `/api/files/download`, `/api/files/presign`)
- `app/static/index.html` — Web UI to inspect S3 connectivity, upload files/notes, download, and delete objects
- `app/test_main.py` — Pytest unit tests with mocked S3
- `Dockerfile` — Non-root (`10001:10001`) `python:3.12-slim` image listening on port `8000`
- `iam/s3-app-policy.json.template` — Least-privilege IAM policy template for `s3:ListBucket` (`HeadBucket` + prefix) and object read/write/delete
- `k8s/namespace.yaml` — `s3-app` Namespace
- `k8s/serviceaccount.yaml` — `s3-app-sa` ServiceAccount for IRSA / EKS Pod Identity
- `k8s/configmap.yaml` — `S3_BUCKET_NAME`, `AWS_REGION`, `S3_PREFIX`, and optional `S3_ENDPOINT_URL`
- `k8s/secret.example.yaml` — Optional static IAM credentials fallback template
- `k8s/deployment.yaml` — 2-replica hardened Deployment bound to `s3-app-sa`
- `k8s/service.yaml` — `LoadBalancer` Service (`80 -> 8000`) for direct browser access on EKS
- `scripts/deploy-eks.sh` — End-to-end automated build, ECR push, IRSA setup, and EKS deploy script
- `scripts/cleanup-eks.sh` — Safe teardown script for Kubernetes/IRSA resources (and optional AWS cleanup)

---

## Prerequisites

- **AWS CLI v2**, **kubectl**, **eksctl**, and **Docker**
- Configured AWS CLI credentials (`aws configure` / `aws sts get-caller-identity`)

---

## Step 1: Create Amazon EKS Cluster (Manual Step-by-Step)

Set your lab environment variables first:

```bash
export AWS_REGION="ap-south-1"
export EKS_CLUSTER_NAME="s3-app-eks"
export AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
export S3_BUCKET_NAME="eks-s3-lab-${AWS_ACCOUNT_ID}-${AWS_REGION}"
export S3_PREFIX="eks-lab"
```

1. **Create the EKS control plane without a nodegroup:**
   ```bash
   eksctl create cluster --name="$EKS_CLUSTER_NAME" \
                         --region="$AWS_REGION" \
                         --zones="${AWS_REGION}a,${AWS_REGION}b" \
                         --without-nodegroup
   ```

2. **Associate the IAM OIDC provider (required for IRSA):**
   ```bash
   eksctl utils associate-iam-oidc-provider \
     --region "$AWS_REGION" \
     --cluster "$EKS_CLUSTER_NAME" \
     --approve
   ```

3. **Create the managed nodegroup (private networking + ECR & ALB access):**
   ```bash
   eksctl create nodegroup --cluster="$EKS_CLUSTER_NAME" \
                           --region="$AWS_REGION" \
                           --name="${EKS_CLUSTER_NAME}-ng-private" \
                           --node-type=t3.medium \
                           --nodes-min=2 \
                           --nodes-max=3 \
                           --node-volume-size=20 \
                           --managed \
                           --asg-access \
                           --external-dns-access \
                           --full-ecr-access \
                           --appmesh-access \
                           --alb-ingress-access \
                           --node-private-networking
   ```

4. **Update `~/.kube/config` and verify cluster nodes:**
   ```bash
   aws eks update-kubeconfig --region "$AWS_REGION" --name "$EKS_CLUSTER_NAME"
   kubectl get nodes
   ```

---

## Step-by-Step EKS Practicals

### 1. Run Unit Tests Locally

Verify the application before building and pushing to ECR:

```bash
docker build -t s3-k8s-app:1.0.0 .
docker run --rm -v "$PWD/app":/app -w /app s3-k8s-app:1.0.0 pytest -v
```

### 2. Create S3 Bucket & Least-Privilege IAM Policy

Create the S3 bucket (if you don't already have one):

```bash
if [ "$AWS_REGION" = "us-east-1" ]; then
  aws s3api create-bucket --bucket "$S3_BUCKET_NAME" --region "$AWS_REGION"
else
  aws s3api create-bucket --bucket "$S3_BUCKET_NAME" --region "$AWS_REGION" \
    --create-bucket-configuration LocationConstraint="$AWS_REGION"
fi
```

Render `iam/s3-app-policy.json.template` and create the IAM policy:

```bash
sed -e "s|\${S3_BUCKET_NAME}|${S3_BUCKET_NAME}|g" \
    -e "s|\${S3_PREFIX}|${S3_PREFIX}|g" \
    iam/s3-app-policy.json.template > /tmp/s3-app-policy.json

aws iam create-policy \
  --policy-name eks-s3-file-manager-policy \
  --policy-document file:///tmp/s3-app-policy.json
```

> **Why `StringLikeIfExists`?** `/api/s3/status` calls `s3:HeadBucket` (which has no `s3:prefix` key in the request), while `/api/files` calls `s3:ListObjectsV2` with `Prefix=${S3_PREFIX}`. `StringLikeIfExists` lets `HeadBucket` succeed while still scoping `ListObjectsV2` to `${S3_PREFIX}`.

### 3. Build and Push Image to Amazon ECR

EKS worker nodes pull images from a container registry such as Amazon ECR:

```bash
export ECR_REPO="s3-k8s-app"
export IMAGE_TAG="1.0.0"
export ECR_URI="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/${ECR_REPO}:${IMAGE_TAG}"

aws ecr create-repository --repository-name "$ECR_REPO" --region "$AWS_REGION" || true

aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

# Use --platform linux/amd64 when building on Apple Silicon/ARM for x86_64 EKS nodes
docker build --platform linux/amd64 -t "$ECR_URI" .
docker push "$ECR_URI"
```

### 4. Apply Namespace & ConfigMap

1. Create the namespace:
   ```bash
   kubectl apply -f k8s/namespace.yaml
   ```
2. Update `k8s/configmap.yaml` with your `S3_BUCKET_NAME`, `AWS_REGION`, and `S3_PREFIX` (leave `S3_ENDPOINT_URL` empty for real AWS S3), then apply:
   ```bash
   kubectl apply -f k8s/configmap.yaml
   ```

### 5. Grant S3 Permissions to Pods (Choose One Method)

`k8s/deployment.yaml` binds `serviceAccountName: s3-app-sa` and marks `aws-s3-credentials` as `optional: true`, so `boto3` uses the EKS IAM role automatically when present.

#### Option A (Recommended): IRSA (IAM Roles for Service Accounts)

Since the OIDC provider was already associated in **Step 1**, create the IAM role and `ServiceAccount` (`s3-app-sa`):

```bash
eksctl create iamserviceaccount \
  --cluster "$EKS_CLUSTER_NAME" \
  --region "$AWS_REGION" \
  --namespace s3-app \
  --name s3-app-sa \
  --attach-policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/eks-s3-file-manager-policy" \
  --override-existing-serviceaccounts \
  --approve
```

#### Option B: EKS Pod Identity

1. Ensure the `eks-pod-identity-agent` add-on is installed on your cluster.
2. Create an IAM role trusting `pods.eks.amazonaws.com` with `eks-s3-file-manager-policy` attached.
3. Apply `k8s/serviceaccount.yaml` and create the association:
   ```bash
   kubectl apply -f k8s/serviceaccount.yaml
   aws eks create-pod-identity-association \
     --cluster-name "$EKS_CLUSTER_NAME" \
     --namespace s3-app \
     --service-account s3-app-sa \
     --role-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:role/<YOUR_POD_IDENTITY_ROLE>"
   ```

#### Option C: Kubernetes Secret (Static IAM Keys — Lab Fallback Only)

If you cannot configure IRSA or Pod Identity in your lab cluster:

```bash
kubectl apply -f k8s/serviceaccount.yaml
kubectl -n s3-app create secret generic aws-s3-credentials \
  --from-literal=AWS_ACCESS_KEY_ID="YOUR_ACCESS_KEY_ID" \
  --from-literal=AWS_SECRET_ACCESS_KEY="YOUR_SECRET_ACCESS_KEY"
```

### 6. Deploy Application & Service to EKS

Substitute your ECR image and apply `k8s/deployment.yaml` and `k8s/service.yaml`:

```bash
sed "s|image: s3-k8s-app:1.0.0|image: ${ECR_URI}|" k8s/deployment.yaml | kubectl apply -f -
kubectl apply -f k8s/service.yaml

kubectl -n s3-app rollout status deployment/s3-file-manager --timeout=180s
kubectl -n s3-app get pods,svc -o wide
```

### 7. Access the Application

`k8s/service.yaml` uses `type: LoadBalancer` (`port: 80` -> `targetPort: 8000`).

- **Via AWS LoadBalancer (Browser / Public Endpoint):**
  ```bash
  kubectl -n s3-app get svc s3-file-manager -w
  # Once EXTERNAL-IP (ELB/NLB hostname) appears:
  export APP_URL="http://$(kubectl -n s3-app get svc s3-file-manager -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
  echo "$APP_URL"
  ```
- **Via Port-Forward (Private / No Public Exposure):**
  ```bash
  kubectl -n s3-app port-forward svc/s3-file-manager 8080:80
  export APP_URL="http://localhost:8080"
  ```

### 8. Real-Time S3 & EKS Troubleshooting Exercises

1. **Check health & S3 connectivity:**
   ```bash
   curl -s "${APP_URL}/healthz"
   curl -s "${APP_URL}/readyz"
   curl -s "${APP_URL}/api/s3/status" | jq
   ```
2. **Upload a text object:**
   ```bash
   curl -s -X POST "${APP_URL}/api/files/text" \
     -H "Content-Type: application/json" \
     -d '{"key":"hello-eks.txt","content":"Hello from Amazon EKS pod!"}' | jq
   ```
3. **Upload a file & verify directly in S3:**
   ```bash
   curl -s -X POST "${APP_URL}/api/files/upload?key=readme-copy.md" \
     -F "file=@README.md" | jq

   curl -s "${APP_URL}/api/files" | jq
   aws s3 ls "s3://${S3_BUCKET_NAME}/${S3_PREFIX}/"
   ```
4. **Generate a presigned URL, download, and delete:**
   ```bash
   curl -s "${APP_URL}/api/files/presign?key=${S3_PREFIX}/hello-eks.txt&expires_in=300" | jq
   curl -s "${APP_URL}/api/files/download?key=${S3_PREFIX}/hello-eks.txt"
   curl -s -X DELETE "${APP_URL}/api/files?key=${S3_PREFIX}/hello-eks.txt" | jq
   ```
5. **Inspect IRSA credential injection inside the running pod:**
   ```bash
   POD_NAME="$(kubectl -n s3-app get pods -l app=s3-file-manager -o jsonpath='{.items[0].metadata.name}')"
   kubectl -n s3-app describe sa s3-app-sa
   kubectl -n s3-app exec "$POD_NAME" -- env | grep -E 'AWS_|S3_'
   kubectl -n s3-app logs -l app=s3-file-manager --tail=50
   ```

---

## Cleanup

1. **Remove IRSA ServiceAccount, Kubernetes namespace, and lab AWS resources:**
   ```bash
   eksctl delete iamserviceaccount \
     --cluster "$EKS_CLUSTER_NAME" \
     --region "$AWS_REGION" \
     --namespace s3-app \
     --name s3-app-sa || true

   kubectl delete namespace s3-app || true

   aws iam delete-policy \
     --policy-arn "arn:aws:iam::${AWS_ACCOUNT_ID}:policy/eks-s3-file-manager-policy" || true

   aws ecr delete-repository --repository-name "$ECR_REPO" --region "$AWS_REGION" --force || true
   aws s3 rb "s3://${S3_BUCKET_NAME}" --force || true
   ```
2. **Delete the lab EKS cluster (if you created a dedicated one):**
   ```bash
   eksctl delete cluster --name "$EKS_CLUSTER_NAME" --region "$AWS_REGION"
   ```

*(Optional helper scripts are also included in `scripts/deploy-eks.sh` and `scripts/cleanup-eks.sh` if you ever want automated deploy/teardown.)*
