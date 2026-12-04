import os
from pathlib import Path
from typing import Optional

import boto3
from botocore.exceptions import BotoCoreError, ClientError, NoCredentialsError
from fastapi import FastAPI, File, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from pydantic import BaseModel

APP_DIR = Path(__file__).resolve().parent
STATIC_DIR = APP_DIR / "static"

app = FastAPI(title="K8s AWS S3 File Manager", version="1.0.0")


class TextUploadRequest(BaseModel):
    key: str
    content: str
    content_type: str = "text/plain"


def get_s3_config() -> dict:
    return {
        "bucket": os.getenv("S3_BUCKET_NAME", "").strip(),
        "region": os.getenv("AWS_REGION", "us-east-1").strip(),
        "prefix": os.getenv("S3_PREFIX", "").strip().lstrip("/"),
        "endpoint_url": os.getenv("S3_ENDPOINT_URL", "").strip() or None,
    }


def create_s3_client():
    cfg = get_s3_config()
    kwargs = {"region_name": cfg["region"]}
    if cfg["endpoint_url"]:
        kwargs["endpoint_url"] = cfg["endpoint_url"]
    return boto3.client("s3", **kwargs)


def require_bucket(cfg: dict) -> str:
    if not cfg["bucket"]:
        raise HTTPException(
            status_code=400,
            detail="S3_BUCKET_NAME is not configured. Update k8s/configmap.yaml and restart deployment.",
        )
    return cfg["bucket"]


def apply_prefix(key: str, prefix: str) -> str:
    clean_key = key.lstrip("/")
    if prefix and not clean_key.startswith(prefix):
        return f"{prefix.rstrip('/')}/{clean_key}"
    return clean_key


def handle_s3_error(exc: Exception) -> HTTPException:
    if isinstance(exc, NoCredentialsError):
        return HTTPException(
            status_code=401,
            detail="AWS credentials not found. Configure the Kubernetes Secret or attach an IAM role.",
        )
    if isinstance(exc, ClientError):
        err = exc.response.get("Error", {})
        code = err.get("Code", "S3Error")
        msg = err.get("Message", str(exc))
        status = 404 if code in ("NoSuchKey", "NoSuchBucket", "404") else 403 if code == "AccessDenied" else 502
        return HTTPException(status_code=status, detail=f"{code}: {msg}")
    if isinstance(exc, BotoCoreError):
        return HTTPException(status_code=502, detail=f"AWS SDK error: {exc}")
    return HTTPException(status_code=500, detail=str(exc))


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(STATIC_DIR / "index.html")


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    return {"status": "ready"}


@app.get("/api/s3/status")
def s3_status():
    cfg = get_s3_config()
    if not cfg["bucket"]:
        return JSONResponse(
            status_code=200,
            content={
                "connected": False,
                "bucket": "",
                "region": cfg["region"],
                "message": "S3_BUCKET_NAME is empty. Set it in k8s/configmap.yaml.",
            },
        )
    try:
        s3 = create_s3_client()
        s3.head_bucket(Bucket=cfg["bucket"])
        return {
            "connected": True,
            "bucket": cfg["bucket"],
            "region": cfg["region"],
            "prefix": cfg["prefix"],
            "message": "Connected to S3 bucket successfully.",
        }
    except Exception as exc:
        err = handle_s3_error(exc)
        return JSONResponse(
            status_code=200,
            content={
                "connected": False,
                "bucket": cfg["bucket"],
                "region": cfg["region"],
                "message": err.detail,
            },
        )


@app.get("/api/files")
def list_files(prefix: Optional[str] = Query(default=None)):
    cfg = get_s3_config()
    bucket = require_bucket(cfg)
    effective_prefix = prefix if prefix is not None else cfg["prefix"]
    try:
        s3 = create_s3_client()
        params = {"Bucket": bucket, "MaxKeys": 100}
        if effective_prefix:
            params["Prefix"] = effective_prefix
        resp = s3.list_objects_v2(**params)
        objects = [
            {
                "key": obj["Key"],
                "size": obj["Size"],
                "last_modified": obj["LastModified"].isoformat(),
                "etag": obj["ETag"].strip('"'),
            }
            for obj in resp.get("Contents", [])
        ]
        return {"bucket": bucket, "count": len(objects), "files": objects}
    except Exception as exc:
        raise handle_s3_error(exc)


@app.post("/api/files/upload", status_code=201)
async def upload_file(file: UploadFile = File(...), key: Optional[str] = Query(default=None)):
    cfg = get_s3_config()
    bucket = require_bucket(cfg)
    target_key = apply_prefix(key or file.filename or "upload.bin", cfg["prefix"])
    data = await file.read()
    try:
        s3 = create_s3_client()
        s3.put_object(
            Bucket=bucket,
            Key=target_key,
            Body=data,
            ContentType=file.content_type or "application/octet-stream",
        )
        return {"bucket": bucket, "key": target_key, "size": len(data), "status": "uploaded"}
    except Exception as exc:
        raise handle_s3_error(exc)


@app.post("/api/files/text", status_code=201)
def upload_text(payload: TextUploadRequest):
    cfg = get_s3_config()
    bucket = require_bucket(cfg)
    target_key = apply_prefix(payload.key, cfg["prefix"])
    data = payload.content.encode("utf-8")
    try:
        s3 = create_s3_client()
        s3.put_object(
            Bucket=bucket,
            Key=target_key,
            Body=data,
            ContentType=payload.content_type,
        )
        return {"bucket": bucket, "key": target_key, "size": len(data), "status": "uploaded"}
    except Exception as exc:
        raise handle_s3_error(exc)


@app.get("/api/files/presign")
def presign_file(key: str = Query(...), expires_in: int = Query(default=300, ge=60, le=3600)):
    cfg = get_s3_config()
    bucket = require_bucket(cfg)
    try:
        s3 = create_s3_client()
        url = s3.generate_presigned_url(
            "get_object",
            Params={"Bucket": bucket, "Key": key},
            ExpiresIn=expires_in,
        )
        return {"bucket": bucket, "key": key, "expires_in": expires_in, "url": url}
    except Exception as exc:
        raise handle_s3_error(exc)


@app.get("/api/files/download")
def download_file(key: str = Query(...)):
    cfg = get_s3_config()
    bucket = require_bucket(cfg)
    try:
        s3 = create_s3_client()
        obj = s3.get_object(Bucket=bucket, Key=key)
        filename = key.rsplit("/", 1)[-1]
        return StreamingResponse(
            obj["Body"],
            media_type=obj.get("ContentType", "application/octet-stream"),
            headers={"Content-Disposition": f'attachment; filename="{filename}"'},
        )
    except Exception as exc:
        raise handle_s3_error(exc)


@app.delete("/api/files")
def delete_file(key: str = Query(...)):
    cfg = get_s3_config()
    bucket = require_bucket(cfg)
    try:
        s3 = create_s3_client()
        s3.delete_object(Bucket=bucket, Key=key)
        return {"bucket": bucket, "key": key, "status": "deleted"}
    except Exception as exc:
        raise handle_s3_error(exc)
