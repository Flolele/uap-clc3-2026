"""Image upload endpoint — HTTP-triggered functions (Python v2 blueprint).

Replaces the former Container App: accepts an image upload (multipart form) and
stores it in the 'imageanalysis' blob container. The BlobCreated event then
triggers AnalyzeImage (function_app.py), which analyzes the image with the
Foundry model and writes the result to Cosmos DB.

Routes (host.json keeps the default 'api' route prefix):
  GET  /api/upload   HTML upload form
  POST /api/upload   multipart upload; the file field is called 'file'
  GET  /api/health   liveness probe

Two protections against accidental cost/abuse (the endpoint is PUBLIC —
auth_level ANONYMOUS — because the HTML form and curl use a shared token):
  - the X-Upload-Token header (or the 'token' form field) must match the
    UPLOAD_TOKEN app setting — anonymous uploads would trigger billable model calls;
  - uploads are size-limited (MAX_UPLOAD_BYTES, default 10 MB).

Authentication to Storage uses the function app's managed identity
(DefaultAzureCredential) against the blob endpoint that is already configured
for the host (AzureWebJobsStorage__blobServiceUri) — no keys in code or config.
The identity holds Storage Blob Data Owner (infrastructure/modules/rbac.bicep).

Local run (from src/image-analysis-function):
    az login                         # DefaultAzureCredential needs an Azure login locally
    # local.settings.json: STORAGE_ACCOUNT_NAME=<storage account>, UPLOAD_TOKEN=local-dev-token
    func start
"""

import hmac
import json
import os

import azure.functions as func
from azure.identity import DefaultAzureCredential
from azure.storage.blob import BlobServiceClient, ContentSettings

bp = func.Blueprint()

CONTAINER_NAME = os.getenv("IMAGE_CONTAINER_NAME", "imageanalysis")
MAX_UPLOAD_BYTES = int(os.getenv("MAX_UPLOAD_BYTES", str(10 * 1024 * 1024)))  # 10 MB
# multipart framing (boundaries, headers, the token field) on top of the file bytes
MULTIPART_OVERHEAD = 64 * 1024

INDEX_HTML = """<!doctype html>
<html><head><title>CLC3 image upload</title></head>
<body style="font-family:sans-serif;max-width:32rem;margin:3rem auto">
  <h1>Upload an image for AI analysis</h1>
  <form method="post" action="/api/upload" enctype="multipart/form-data">
    <p><label>Upload token (X-Upload-Token):
       <input type="password" name="token" required></label></p>
    <input type="file" name="file" accept="image/*" required>
    <button type="submit">Upload &amp; analyze</button>
  </form>
  <p>Or from the command line:
     <code>curl -H "X-Upload-Token: &lt;token&gt;" -F "file=@image.jpg" https://&lt;function-app-host&gt;/api/upload</code></p>
</body></html>"""


def json_response(payload: dict, status_code: int = 200) -> func.HttpResponse:
    return func.HttpResponse(json.dumps(payload), status_code=status_code, mimetype="application/json")


def error(status_code: int, detail: str) -> func.HttpResponse:
    return json_response({"detail": detail}, status_code)


def token_ok(provided: str | None) -> bool:
    """Constant-time check against UPLOAD_TOKEN; an unset token rejects everything."""
    expected = os.getenv("UPLOAD_TOKEN", "")
    return bool(expected and provided and hmac.compare_digest(provided, expected))


def get_blob_service_client() -> BlobServiceClient:
    account_url = os.getenv("AzureWebJobsStorage__blobServiceUri", "")
    if not account_url:
        account_name = os.getenv("STORAGE_ACCOUNT_NAME", "")
        if not account_name:
            raise RuntimeError(
                "neither AzureWebJobsStorage__blobServiceUri nor STORAGE_ACCOUNT_NAME is set"
            )
        account_url = f"https://{account_name}.blob.core.windows.net"
    return BlobServiceClient(account_url=account_url, credential=DefaultAzureCredential())


@bp.function_name(name="UploadForm")
@bp.route(route="upload", methods=["GET"], auth_level=func.AuthLevel.ANONYMOUS)
def upload_form(req: func.HttpRequest) -> func.HttpResponse:
    return func.HttpResponse(INDEX_HTML, mimetype="text/html")


@bp.function_name(name="Health")
@bp.route(route="health", methods=["GET"], auth_level=func.AuthLevel.ANONYMOUS)
def health(req: func.HttpRequest) -> func.HttpResponse:
    return json_response({"status": "ok"})


@bp.function_name(name="UploadImage")
@bp.route(route="upload", methods=["POST"], auth_level=func.AuthLevel.ANONYMOUS)
def upload_image(req: func.HttpRequest) -> func.HttpResponse:
    if not token_ok(req.headers.get("x-upload-token") or req.form.get("token")):
        return error(401, "missing or wrong X-Upload-Token header")

    # reject oversized bodies from the Content-Length header before parsing them
    declared = req.headers.get("content-length")
    if declared and declared.isdigit() and int(declared) > MAX_UPLOAD_BYTES + MULTIPART_OVERHEAD:
        return error(413, f"file too large (max {MAX_UPLOAD_BYTES} bytes)")

    uploaded = req.files.get("file")
    if uploaded is None:
        return error(400, "multipart form field 'file' is required")

    data = uploaded.read(MAX_UPLOAD_BYTES + 1)
    if len(data) > MAX_UPLOAD_BYTES:
        return error(413, f"file too large (max {MAX_UPLOAD_BYTES} bytes)")
    if not data:
        return error(400, "empty file")

    blob_name = uploaded.filename or "upload.jpg"
    content_type = uploaded.content_type or "application/octet-stream"

    try:
        container = get_blob_service_client().get_container_client(CONTAINER_NAME)
        container.upload_blob(
            name=blob_name,
            data=data,
            overwrite=True,
            content_settings=ContentSettings(content_type=content_type),
        )
    except Exception as exc:  # surfaced to the caller as a 502
        return error(502, f"blob upload failed: {exc}")

    return json_response(
        {
            "blobName": blob_name,
            "container": CONTAINER_NAME,
            "size": len(data),
            "message": "uploaded — the image will be analyzed automatically and the result stored in Cosmos DB",
        }
    )
