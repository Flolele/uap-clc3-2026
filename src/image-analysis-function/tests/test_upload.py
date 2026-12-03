"""Unit tests for the upload endpoint (upload.py). The BlobServiceClient is
replaced by a fake, so no Azure access is needed."""

import json

import azure.functions as func
import pytest
import upload

BOUNDARY = "----testboundary"


class FakeContainerClient:
    def __init__(self):
        self.uploads = []

    def upload_blob(self, name, data, overwrite, content_settings):
        self.uploads.append({"name": name, "data": data, "content_type": content_settings.content_type})


class FakeBlobServiceClient:
    def __init__(self):
        self.container = FakeContainerClient()

    def get_container_client(self, name):
        assert name == upload.CONTAINER_NAME
        return self.container


@pytest.fixture(autouse=True)
def token(monkeypatch):
    monkeypatch.setenv("UPLOAD_TOKEN", "secret")


def multipart(parts):
    """parts: list of (name, filename|None, content_type|None, bytes)."""
    body = b""
    for name, filename, ctype, data in parts:
        disp = f'form-data; name="{name}"' + (f'; filename="{filename}"' if filename else "")
        body += f"--{BOUNDARY}\r\nContent-Disposition: {disp}\r\n".encode()
        if ctype:
            body += f"Content-Type: {ctype}\r\n".encode()
        body += b"\r\n" + data + b"\r\n"
    return body + f"--{BOUNDARY}--\r\n".encode()


def post(parts, headers=None):
    hdrs = {"Content-Type": f"multipart/form-data; boundary={BOUNDARY}", **(headers or {})}
    return func.HttpRequest(
        method="POST", url="/api/upload", headers=hdrs, body=multipart(parts)
    )


def get(url):
    return func.HttpRequest(method="GET", url=url, headers={}, body=b"")


def test_health():
    resp = upload.health(get("/api/health"))
    assert resp.status_code == 200
    assert json.loads(resp.get_body()) == {"status": "ok"}


def test_form_returns_html_posting_to_api_upload():
    resp = upload.upload_form(get("/api/upload"))
    assert resp.status_code == 200
    assert resp.mimetype == "text/html"
    body = resp.get_body().decode()
    assert "multipart/form-data" in body and 'action="/api/upload"' in body


def test_upload_requires_token():
    resp = upload.upload_image(post([("file", "a.jpg", "image/jpeg", b"x")]))
    assert resp.status_code == 401


def test_upload_rejects_wrong_token():
    resp = upload.upload_image(
        post([("file", "a.jpg", "image/jpeg", b"x")], headers={"X-Upload-Token": "nope"})
    )
    assert resp.status_code == 401


def test_upload_rejects_everything_when_token_unset(monkeypatch):
    monkeypatch.delenv("UPLOAD_TOKEN")
    resp = upload.upload_image(post([("file", "a.jpg", "image/jpeg", b"x")], headers={"X-Upload-Token": ""}))
    assert resp.status_code == 401


def test_upload_with_header_token_stores_blob(monkeypatch):
    fake = FakeBlobServiceClient()
    monkeypatch.setattr(upload, "get_blob_service_client", lambda: fake)
    resp = upload.upload_image(
        post([("file", "photo.jpg", "image/jpeg", b"\xff\xd8data")], headers={"X-Upload-Token": "secret"})
    )
    assert resp.status_code == 200
    body = json.loads(resp.get_body())
    assert body["blobName"] == "photo.jpg" and body["size"] == 6
    assert fake.container.uploads == [{"name": "photo.jpg", "data": b"\xff\xd8data", "content_type": "image/jpeg"}]


def test_upload_with_form_token_stores_blob(monkeypatch):
    fake = FakeBlobServiceClient()
    monkeypatch.setattr(upload, "get_blob_service_client", lambda: fake)
    resp = upload.upload_image(
        post([("token", None, None, b"secret"), ("file", "p.png", "image/png", b"png")])
    )
    assert resp.status_code == 200
    assert fake.container.uploads[0]["name"] == "p.png"


def test_upload_missing_file_is_400():
    resp = upload.upload_image(post([("token", None, None, b"secret")]))
    assert resp.status_code == 400


def test_upload_empty_file_is_400(monkeypatch):
    monkeypatch.setattr(upload, "get_blob_service_client", lambda: FakeBlobServiceClient())
    resp = upload.upload_image(post([("file", "e.jpg", "image/jpeg", b"")], headers={"X-Upload-Token": "secret"}))
    assert resp.status_code == 400


def test_upload_too_large_is_413(monkeypatch):
    monkeypatch.setattr(upload, "MAX_UPLOAD_BYTES", 10)
    monkeypatch.setattr(upload, "get_blob_service_client", lambda: FakeBlobServiceClient())
    resp = upload.upload_image(
        post([("file", "big.jpg", "image/jpeg", b"x" * 11)], headers={"X-Upload-Token": "secret"})
    )
    assert resp.status_code == 413


def test_upload_declared_content_length_too_large_is_413(monkeypatch):
    monkeypatch.setattr(upload, "MAX_UPLOAD_BYTES", 10)
    monkeypatch.setattr(upload, "MULTIPART_OVERHEAD", 0)
    resp = upload.upload_image(
        post([("file", "a.jpg", "image/jpeg", b"x")], headers={"X-Upload-Token": "secret", "Content-Length": "999"})
    )
    assert resp.status_code == 413


def test_blob_failure_is_502(monkeypatch):
    class Boom:
        def get_container_client(self, name):
            raise RuntimeError("storage down")

    monkeypatch.setattr(upload, "get_blob_service_client", lambda: Boom())
    resp = upload.upload_image(post([("file", "a.jpg", "image/jpeg", b"x")], headers={"X-Upload-Token": "secret"}))
    assert resp.status_code == 502
