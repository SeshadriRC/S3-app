from datetime import datetime, timezone
from io import BytesIO
from unittest.mock import MagicMock, patch

from fastapi.testclient import TestClient

from main import app

client = TestClient(app)


def test_health_and_readiness():
    assert client.get("/healthz").json() == {"status": "ok"}
    assert client.get("/readyz").json() == {"status": "ready"}


def test_status_without_bucket(monkeypatch):
    monkeypatch.delenv("S3_BUCKET_NAME", raising=False)
    resp = client.get("/api/s3/status")
    assert resp.status_code == 200
    assert resp.json()["connected"] is False


def test_list_upload_download_and_delete(monkeypatch):
    monkeypatch.setenv("S3_BUCKET_NAME", "my-practice-bucket")
    monkeypatch.setenv("AWS_REGION", "us-east-1")
    monkeypatch.setenv("S3_PREFIX", "k8s-lab")

    mock_s3 = MagicMock()
    mock_s3.list_objects_v2.return_value = {
        "Contents": [
            {
                "Key": "k8s-lab/hello.txt",
                "Size": 12,
                "LastModified": datetime(2026, 12, 4, 10, 0, tzinfo=timezone.utc),
                "ETag": '"abc123"',
            }
        ]
    }
    mock_s3.get_object.return_value = {
        "Body": BytesIO(b"hello world!"),
        "ContentType": "text/plain",
    }

    with patch("main.create_s3_client", return_value=mock_s3):
        up = client.post(
            "/api/files/text",
            json={"key": "hello.txt", "content": "hello world!"},
        )
        assert up.status_code == 201
        assert up.json()["key"] == "k8s-lab/hello.txt"
        mock_s3.put_object.assert_called_once()

        listing = client.get("/api/files")
        assert listing.status_code == 200
        assert listing.json()["count"] == 1
        assert listing.json()["files"][0]["key"] == "k8s-lab/hello.txt"

        dl = client.get("/api/files/download", params={"key": "k8s-lab/hello.txt"})
        assert dl.status_code == 200
        assert dl.content == b"hello world!"

        delete = client.delete("/api/files", params={"key": "k8s-lab/hello.txt"})
        assert delete.status_code == 200
        mock_s3.delete_object.assert_called_once_with(
            Bucket="my-practice-bucket", Key="k8s-lab/hello.txt"
        )
