# Kubernetes AWS S3 File Manager (kind Lab)

A lightweight **FastAPI + Boto3** Kubernetes application designed for your `kind` cluster (`my-first-cluster`) to practice integrating Kubernetes workloads with an **AWS S3 bucket** via `ConfigMap` and `Secret` (or EC2 IAM Instance Profile).

## Files

- `app/main.py` — FastAPI REST API + S3 client (`/api/s3/status`, `/api/files`, `/api/files/upload`, `/api/files/text`, `/api/files/download`, `/api/files/presign`, `/healthz`, `/readyz`)
- `app/static/index.html` — Web UI to inspect connection status, upload files/notes, download, and delete objects
- `app/test_main.py` — Pytest unit tests with mocked S3
- `Dockerfile` — Lightweight `python:3.12-slim` non-root container
- `k8s/` — Kubernetes `Namespace`, `ConfigMap`, `Secret` template, `Deployment` (2 replicas), and `NodePort` (`30080`) `Service`
- `scripts/deploy-kind.sh` — Builds image, loads it into `kind`, and deploys to `my-first-cluster`

## 1. Run Unit Tests

```bash
docker build -t s3-k8s-app:1.0.0 .
docker run --rm -v "$PWD/app":/app -w /app s3-k8s-app:1.0.0 pytest -v
```

## 2. Configure Your AWS S3 Bucket

1. Edit `k8s/configmap.yaml` and set `S3_BUCKET_NAME` and `AWS_REGION` (and optional `S3_PREFIX`).
2. Provide AWS credentials via Kubernetes `Secret` (if not using an EC2 IAM Instance Profile):
   ```bash
   # Using kubectl (or docker exec -i my-first-cluster-control-plane kubectl ...)
   kubectl -n s3-app create secret generic aws-s3-credentials \
     --from-literal=AWS_ACCESS_KEY_ID=YOUR_ACCESS_KEY \
     --from-literal=AWS_SECRET_ACCESS_KEY=YOUR_SECRET_KEY
   ```
   *(If you don't have `kubectl` installed on the host yet, install it with:)*
   ```bash
   curl -LO "https://dl.k8s.io/release/$(curl -Ls https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
   sudo install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl && rm kubectl
   ```

## 3. Deploy to `kind` (`my-first-cluster`)

```bash
./scripts/deploy-kind.sh
```

After updating `k8s/configmap.yaml` or creating the `aws-s3-credentials` Secret, restart the pods to pick up the new env vars:
```bash
kubectl -n s3-app rollout restart deployment/s3-file-manager
```

## 4. Expose NodePort 30080 to Your Browser (EC2 Public IP)

Because `kind` runs nodes as Docker containers without `extraPortMappings` by default, the `NodePort` (`30080`) is only reachable on the `kind` Docker network IP (and running `kubectl port-forward` inside the `control-plane` container stays inside that container).

To publish `0.0.0.0:30080` on the EC2 host and forward traffic to `my-first-cluster-worker:30080` using the already-built `s3-k8s-app:1.0.0` image:

```bash
docker run -d --name s3-nodeport-proxy --network kind -p 30080:30080 --restart unless-stopped s3-k8s-app:1.0.0 \
  python3 -c '
import asyncio, socket
async def pipe(r, w):
    try:
        while d := await r.read(65536):
            w.write(d); await w.drain()
    except Exception: pass
    finally: w.close()
async def handle(cr, cw):
    try:
        sr, sw = await asyncio.open_connection("my-first-cluster-worker", 30080, family=socket.AF_INET)
        await asyncio.gather(pipe(cr, sw), pipe(sr, cw))
    except Exception as e:
        print("Proxy error:", e, flush=True)
        cw.close()
async def main():
    srv = await asyncio.start_server(handle, None, 30080)
    async with srv: await srv.serve_forever()
asyncio.run(main())
'
```

- Make sure inbound TCP port **`30080`** is allowed in your AWS EC2 Security Group, then open `http://<EC2_PUBLIC_IP>:30080`.
- To stop/remove the proxy later:
  ```bash
  docker rm -f s3-nodeport-proxy
  ```
