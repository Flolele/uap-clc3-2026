# uap-clc3-2026 — Image analysis with Azure AI Foundry and Flex Consumption Functions

Hands-on exercise for the 3rd-semester master course (UAP/CLC3).

You will deploy a small serverless pipeline:

```
you ──POST image──▶ HTTP Function 'UploadImage' ──▶ Blob Storage ('imageanalysis')
                                                          │ BlobCreated event (Event Grid)
                                                          ▼
                                        Flex Consumption Function 'AnalyzeImage'
                                        (blob input binding → Foundry SDK → gpt-5-mini)
                                                          │
                                                          ▼ Cosmos DB output binding
                                        Cosmos DB 'ImageAnalysis' / 'results'
```

* **Upload** happens in an **HTTP-triggered function** (`UploadImage`) in the same Flex Consumption
  function app. It is protected by a shared upload token and writes the blob with the function's
  **managed identity**.
* **Analysis** happens in an **Azure Function on the Flex Consumption plan** (Python 3.13): the uploaded
  blob is the **input binding** (blob trigger with Event Grid source), the image is sent to a
  **Microsoft Foundry** project via the **Foundry SDK** (`azure-ai-projects`), and the JSON result is
  written to **Cosmos DB** via the **output binding**.
* No keys anywhere in code — everything uses **managed identities (Entra ID)**.

### Diagrams (rendered by GitHub — click to open)

| Diagram | File |
|---|---|
| End-to-end architecture & request flow | [architecture](docs/diagrams/architecture.mermaid) |
| CI/CD pipeline (preflight wiring + 3 workflows, token auth) | [cicd](docs/diagrams/cicd.mermaid) |
| Infrastructure-as-code (Bicep modules) | [infrastructure](docs/diagrams/infrastructure.mermaid) |
| Observability (all resources → Log Analytics / Azure Monitor) | [observability](docs/diagrams/observability.mermaid) |

---

## 0. Requirements

* VS Code + Docker
* An **Azure for Students** subscription (https://azure.microsoft.com/free/students)
* GitHub account, curl or Postman
* Azure CLI (`az`) and `jq` locally, or just use the devcontainer (step 2)

## 1. Fork and clone

1. Fork this repository on GitHub (button *Fork*), then clone **your** fork:
   ```bash
   git clone https://github.com/<your-github-user>/uap-clc3-2026.git
   cd uap-clc3-2026
   ```

## 2. Open in the dev container

1. Make sure Docker is running.
2. In VS Code: command palette → **Dev Containers: Reopen in Container**.
   The container has Python 3.13, Azure CLI, Azure Functions Core Tools, Bicep and jq preinstalled.

## 3. Step 0 — pre-flight checks (mandatory, do this first)

Your student subscription restricts **which regions** you may deploy to, and model **quota** differs
per region. Discover both before deploying anything:

```bash
az login                                  # browser/device-code login
az account set --subscription <id>        # select your Azure for Students subscription
gh auth login                             # GitHub CLI, once — used by preflight to configure your fork
bash scripts/preflight.sh                 # prints candidate regions + gpt-5-mini quota + RECOMMENDED LOCATION
                                      # AND wires GitHub Actions in your fork (repo secret + variables, step 6)
```

Step 6 of the script needs your fork as the git `origin` remote. It stores your az CLI token store as the
repo **secret** `AZURE_CLI_TOKENS` (the workflows use it to authenticate — students cannot create service
principals in the FH OOe tenant, app registration is disabled there) and sets the repo variables
`RESOURCE_GROUP`, `LOCATION`, `DEPLOYMENT_NAME`, `AZURE_SUBSCRIPTION_ID`, `AZURE_TENANT_ID` plus the secret
`UPLOAD_TOKEN`. Keep the fork **private** — the secret carries your own subscription credentials.
Use `--skip-gh` to run only the region/quota checks; the manual equivalent is in
[`scripts/README.md`](scripts/README.md) section 6.

If the script cannot run a check automatically, it prints the manual step — the authoritative manual
instructions are in [`scripts/README.md`](scripts/README.md):

1. **Allowed regions:** the script reads the Azure Policy *Allowed resource deployment regions* first and only
   suggests regions from it. If it cannot read it, it stops; read the list in the portal (**Policy** →
   **Assignments** → *Allowed resource deployment regions* → **Allowed locations**) and run
   `bash scripts/preflight.sh --allowed-regions region1,region2`.
2. **Service regions:** `az functionapp list-flexconsumption-locations`, `az provider show ...` (see script).
3. **Model quota (gpt-5-mini TPM):** Foundry portal https://ai.azure.com → **Management center** → **Quota**,
   or CLI `az cognitiveservices usage list --location <region>`. If quota is **0 TPM**: request an increase
   (approval on student subscriptions is *not* guaranteed) or pick another allowed region
   (commonly `swedencentral`, `francecentral`, `eastus2`).

> Keep the **`RECOMMENDED LOCATION`** from the script — you need it in step 4.
> If the deployment later fails with a regional capacity error, re-run it in the next candidate region
> from the script output.

### Set a budget alert (free) — before deploying anything

```bash
# az CLI >= 2.8x: 'az consumption budget create' now requires --category/--end-date and no
# longer accepts --notifications — use the REST form (or Portal -> Cost Management -> Budgets):
SUB=$(az account show --query id -o tsv)
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.Consumption/budgets/clc3-budget?api-version=2023-11-01" \
  --body "{\"properties\":{\"category\":\"cost\",\"amount\":40,\"timeGrain\":\"monthly\",\"timePeriod\":{\"startDate\":\"$(date +%Y-%m-01)\",\"endDate\":\"$(date -v+1y +%Y-%m-%d 2>/dev/null || date -d '+1 year' +%Y-%m-%d)\"},\"notifications\":{\"Alert80\":{\"enabled\":true,\"operator\":\"GreaterThan\",\"threshold\":80,\"contactEmails\":[\"<your-student-email>\"]}}}}"
```

### Accept the Responsible AI terms (once per subscription)

Same as in previous semesters: create any Cognitive Services resource once in the portal
(portal.azure.com → Create a resource → Cognitive Services → check *Responsible AI terms* → create →
then delete the resource group again), **or** in your subscription: Access control (IAM) → add
*Cognitive Services Contributor* for your user, then create+delete a throwaway Cognitive Services
resource in **one of your allowed regions** (the `RECOMMENDED LOCATION` from the pre-flight check; West Europe is often not allowed on student subscriptions) and tick the Responsible AI checkbox. Without this, the Foundry resource
cannot be created.

## 4. Deploy the infrastructure

> `scripts/preflight.sh` ends with a **DEPLOY ENVIRONMENT** section: ready-to-copy commands that set
> `RG_NAME`, `LOCATION` and `UPLOAD_TOKEN` — `export` for Linux/macOS/Git Bash/WSL, `set` for cmd.exe,
> `$env:` for PowerShell — each followed by the matching `az deployment sub create` command. Use those
> instead of the placeholders in the block below.

```bash
# run from the REPO ROOT
# use the UPLOAD_TOKEN printed by preflight.sh step 6 (it is also stored as the
# UPLOAD_TOKEN repo secret so CI redeploys keep it stable); or generate your own.
# It becomes the UPLOAD_TOKEN app setting of the function app (see step 6):
#   UPLOAD_TOKEN=$(openssl rand -hex 16); echo "your upload token: $UPLOAD_TOKEN"
az deployment sub create \
  --name clc3-2026 \
  --location <RECOMMENDED LOCATION from step 3> \
  --template-file infrastructure/main.bicep \
  --parameters rgName=rg-clc3-<your-lastname> location=<RECOMMENDED LOCATION from step 3> uploadToken=$UPLOAD_TOKEN
```

(The token is a `@secure()` parameter, so it is not stored in the deployment history. If you omit it, a
random one is generated per deployment and you can read it back with
`az functionapp config appsettings list --name <functionAppName> --resource-group <rg> --query "[?name=='UPLOAD_TOKEN'].value" -o tsv`.)

* Use your **lastname** in the resource group name to avoid collisions with other students.
* If the deployment fails on **role assignments** (AAD propagation delay), simply **re-run the exact same
  command**.
* If the deployment fails **midway** (e.g. a regional capacity error): a resource group's location is
  immutable — first `az group delete --name <rgName> --yes`, then re-run with a **fresh rgName and a new
  deployment name** (`--name clc3-2026-r2`) in the next candidate region from `scripts/preflight.sh`.
* The deployment prints outputs at the end: `resourceGroupName`, `functionAppName`, `uploadUrl`,
  `foundryProjectEndpoint`, `cosmosAccountEndpoint`, `storageAccountName`, `imageContainerName`, ...
  Save them — steps 5–7 use them.

What gets created (all in one resource group, one region): Log Analytics + App Insights, a GPv2 storage
account with the `imageanalysis` container and an Event Grid system topic, a **Foundry resource
(AIServices) with project `clc3-project` and a `gpt-5-mini` deployment**, a **serverless Cosmos DB**
(database `ImageAnalysis`, container `results`, partition key `/filename`), a **Flex Consumption
function app** (`func-...`, hosting both the analysis function and the upload endpoint), and all RBAC
role assignments. The Event Grid **subscription** to the function is
created in step 5 (after the code is published — the webhook endpoint is validated against the function).

## 5. Deploy the function (Flex Consumption — Python)

```bash
cd src/image-analysis-function
pip install -r requirements.txt          # local build inputs
func azure functionapp publish <functionAppName from step 4 outputs> --build local
```

Flex Consumption has **no remote build**, hence `--build local`. Then check the portal: resource group →
function app → **Functions** → you should see `AnalyzeImage` (trigger: Blob) plus the HTTP functions
`UploadImage`, `UploadForm` and `Health` (the upload endpoint of step 6), all enabled.

> **macOS gotcha (Apple Silicon, verified with Core Tools 4.16.1):** `func ... publish --build local`
> deletes any pre-seeded `.python_packages` and re-runs pip *without* a `--platform` flag, so on macOS
> it packages **macOS wheels**. The Linux host then fails with `invalid ELF header` (e.g.
> `cryptography/.../_rust.abi3.so`) and loads **0 functions**. Fix: remove the directory and force
> pip to resolve Linux wheels via env vars (pip maps them to `--platform`/`--python-version`/`--abi`/
> `--only-binary`), or build inside a Linux container:
> ```bash
> # option A — make func's own pip resolve manylinux wheels (verified: all functions load)
> rm -rf .python_packages
> PIP_PLATFORM=manylinux2014_x86_64 PIP_PYTHON_VERSION=3.13 PIP_ABI=cp313 PIP_ONLY_BINARY=:all: \
>   func azure functionapp publish <app> --build local
> # option B — run func inside a Linux container (needs your az login + func inside the image)
> ```
> Also match the local Python **minor version** to the app (3.13). Check the result in the portal
> (function app → Functions → all four functions) or in Log Analytics: `AppTraces | where Message
> contains "functions loaded"` must show **4**, not `invalid ELF header`.

**Create the Event Grid subscription (after the code is published!)** — the blob trigger uses the
Event Grid source, and its endpoint is the *blob extension webhook*, validated against the published
function, so this must happen after `func ... publish` (the CI workflow does it automatically):

```bash
SUB=$(az account show --query id -o tsv)
RG=rg-clc3-<your-lastname>
APP=<functionAppName>
ST=<storageAccountName>
HOST=$(az functionapp show --name "$APP" --resource-group "$RG" --query properties.defaultHostName -o tsv)
BLOBS_KEY=$(az rest --method POST \
  --url "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.Web/sites/$APP/host/default/listkeys?api-version=2024-11-01" \
  --query systemKeys.blobs_extension -o tsv)
az eventgrid event-subscription create \
  --source-resource-id "/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.Storage/storageAccounts/$ST" \
  --name "sub-$APP-AnalyzeImage" \
  --endpoint-type webhook \
  --endpoint "https://$HOST/runtime/webhooks/blobs?functionName=Host.Functions.AnalyzeImage&code=$BLOBS_KEY" \
  --included-event-types Microsoft.Storage.BlobCreated \
  --subject-begins-with "/blobServices/default/containers/imageanalysis/blobs/"
```

(The `blobs_extension` key can take ~a minute to appear after the first publish — if the command above
returns an empty key, wait and re-run it. If the subscription already exists with an old endpoint,
delete it first: `az eventgrid event-subscription delete --source-resource-id <storage-id> --name sub-$APP-AnalyzeImage`.)

## 6. The upload endpoint (HTTP function)

The upload endpoint is part of the function app you published in step 5 — there is **no separate
container, registry or image** to build. `src/image-analysis-function/upload.py` registers three
anonymous-auth HTTP functions (the shared token is checked in code):

| Route | Function | Purpose |
|---|---|---|
| `GET /api/upload` | `UploadForm` | HTML upload form |
| `POST /api/upload` | `UploadImage` | multipart upload (`file` field), writes the blob |
| `GET /api/health` | `Health` | liveness probe |

Find the URL with the `uploadUrl` deployment output (or `https://<functionAppName>.azurewebsites.net/api/upload`).
The function writes the blob with its **system-assigned managed identity** (Storage Blob Data Owner,
no keys), and the token comes from the `UPLOAD_TOKEN` app setting (set from the `uploadToken` parameter
in step 4). Quick check after publishing: `curl https://<functionAppName>.azurewebsites.net/api/health`.

## 7. Test end-to-end

The upload endpoint is protected by a shared token (the endpoint is public, so anonymous uploads
would trigger billable AI calls). Use the `$UPLOAD_TOKEN` you chose in step 4 (or read the current one
back with `az functionapp config appsettings list --name <functionAppName> --resource-group <rg> --query "[?name=='UPLOAD_TOKEN'].value" -o tsv`):

```bash
curl -H "X-Upload-Token: $UPLOAD_TOKEN" -F "file=@test.jpeg" https://<functionAppName>.azurewebsites.net/api/upload
```

(or use the HTML form at `https://<functionAppName>.azurewebsites.net/api/upload` — it asks for the token — or Postman.
Uploads are limited to 10 MB; larger files get a `413`.)

Then verify:

1. **Storage:** portal → storage account → Containers → `imageanalysis` → your file is there.
2. **Function ran:** portal → function app → **Monitor** (or App Insights → Transactions/Logs) →
   you should see an `AnalyzeImage` execution within seconds (Event Grid delivery).
3. **Cosmos DB:** portal → Cosmos DB account → Data Explorer → `ImageAnalysis` → `results` →
   a document with `id`/`filename` = your image name and the `analysis` JSON from the model.

### Explore observability (Azure Monitor / Log Analytics)

See the [observability diagram](docs/diagrams/observability.mermaid).

Every resource ships its logs and metrics to the single Log Analytics workspace (`log-<suffix>`)
created by the deployment — App Insights (function and upload-endpoint telemetry) was already
routed there by the bicep; `infrastructure/modules/diagnostics.bicep` adds diagnostic settings for
storage, Event Grid, Cosmos DB, the Foundry account and the function app host.

Open **portal → Log Analytics workspaces → `log-<suffix>` → Logs** and try:

```kusto
// End-to-end trace of one upload: upload function -> blob storage -> Event Grid ->
// AnalyzeImage -> Cosmos DB. Set the file you uploaded and the time window; no resource
// names are needed (the workspace only contains this deployment's resources).
let FileName = "test.jpeg";
let Start = ago(1h);
let End   = now();
union withsource=SourceTable
(   // 1. upload function: the HTTP request (200 ok, 401 wrong token, 400/413 bad file)
    AppRequests
    | where TimeGenerated between (Start .. End)
    | where Name == "UploadImage"
    | project TimeGenerated, Stage="1. upload function", Operation=Name, ResultCode=tostring(ResultCode),
              Details=strcat(Url, " | ", round(DurationMs), " ms")
),
(   // 2. blob storage: the upload writes (PutBlob), AnalyzeImage reads (GetBlob); failures (>= 400) always show
    StorageBlobLogs
    | where TimeGenerated between (Start .. End)
    | where Uri has strcat("imageanalysis/", FileName)
    | where OperationName in ("PutBlob", "GetBlob") or toint(StatusCode) >= 400
    | project TimeGenerated, Stage="2. blob storage", Operation=OperationName, ResultCode=tostring(StatusCode),
              Details=strcat(AuthenticationType, " | CallerIp=", CallerIpAddress, " | ObjectId=", RequesterObjectId)
),
(   // 3. Event Grid -> function: the host logs why AnalyzeImage started
    AppTraces
    | where TimeGenerated between (Start .. End)
    | where Message has "New blob detected(EventGrid)" and Message has FileName
    | project TimeGenerated, Stage="3. event grid -> function", Operation=OperationName, ResultCode="", Details=Message
),
(   // 4. AnalyzeImage: invocation result, own traces, errors (the blob trigger retries a failed attempt)
    union
      (AppRequests
       | where Name == "AnalyzeImage"
       | project TimeGenerated, Operation=Name, ResultCode=iff(Success, "Succeeded", "Failed"),
                 Details=strcat(round(DurationMs), " ms | operation ", OperationId)),
      (AppTraces
       | where Message has_any ("AnalyzeImage triggered", "Wrote Cosmos document") and Message has FileName
       | project TimeGenerated, Operation=OperationName, ResultCode="", Details=Message),
      (AppExceptions
       | where OperationName == "AnalyzeImage"
       | project TimeGenerated, Operation=OperationName, ResultCode="Exception",
                 Details=strcat(ExceptionType, ": ", substring(OuterMessage, 0, 200)))
    | where TimeGenerated between (Start .. End)
    | project TimeGenerated, Stage="4. analyze function", Operation, ResultCode, Details
),
(   // 5. Cosmos DB: the output binding's data-plane requests
    AzureDiagnostics
    | where TimeGenerated between (Start .. End)
    | where ResourceProvider =~ "MICROSOFT.DOCUMENTDB"
    | where Category =~ "DataPlaneRequests"
    | where requestResourceId_s has "/dbs/ImageAnalysis/colls/results"
    | where OperationName in ("Read", "Create", "Upsert", "Replace")
    | project TimeGenerated, Stage="5. cosmos db", Operation=OperationName, ResultCode=statusCode_s,
              Details=strcat(requestResourceType_s, " ", requestResourceId_s, " | charge=", requestCharge_s)
)
| project TimeGenerated, Stage, SourceTable, Operation, ResultCode, Details
| order by TimeGenerated asc
| take 5000
```

The query returns one time-ordered row per hop for the file you uploaded (`FileName`) — adjust `FileName`
and the time window (`Start`/`End`) first; telemetry reaches the workspace after about 1–5 minutes:

| Stage | Source | What you see |
|---|---|---|
| 1. upload function | `AppRequests` (`UploadImage`) | the HTTP call: `200`, or `401` (wrong token), `400`/`413` (bad file) |
| 2. blob storage | `StorageBlobLogs` | `PutBlob` by the upload function, `GetBlob` by `AnalyzeImage` (same managed-identity object id); any failed (>= 400) access to the file |
| 3. event grid -> function | `AppTraces` | the host's "New blob detected(EventGrid)" line that starts `AnalyzeImage` (a *successful* delivery has no Event Grid log of its own) |
| 4. analyze function | `AppRequests` + `AppTraces` + `AppExceptions` | invocation result and duration, "AnalyzeImage triggered" / "Wrote Cosmos document", and errors — a failed attempt is retried automatically by the blob trigger, so you may see `Failed` followed by `Succeeded` |
| 5. cosmos db | `AzureDiagnostics` | the output binding's `Read`/`Create` data-plane requests on `ImageAnalysis/results` |

The call to the Foundry model has no log line of its own (project-endpoint calls do not emit request logs);
its duration is the gap between "AnalyzeImage triggered" and "Wrote Cosmos document" in stage 4, and token usage
is in the `AzureMetrics` query of the guide's Phase 3 / the Foundry portal's *Monitoring* page.

Platform **metrics** (CPU, requests, RU/s, …) need no setup: **portal → any resource → Monitor →
Metrics** (Azure Monitor metrics are emitted automatically); the same metrics are also copied into
the workspace via the `AllMetrics` diagnostic category, queryable as `AzureMetrics`.

> Cost note: Log Analytics bills per ingested GB, but the first **5 GB/month are free** and the
> workspace retention is capped at 30 days — this exercise emits MBs, so it stays at $0.
> The Foundry `RequestResponse` log category (full AI payloads incl. the base64 image) is
> deliberately **not** enabled; turn it on manually if you want to inspect inference payloads.

## 8. CI/CD (configured automatically by preflight)

See the [CI/CD diagram](docs/diagrams/cicd.mermaid).

The workflows in `.github/workflows/` deploy infra and the function app (analysis + upload endpoint) on push to `main`:

* `infra-deploy.yml` — Bicep at subscription scope. The function workflow reads the resource names
  (`functionAppName`, `storageAccountName`, `imageContainerName`) directly from the deployment outputs
  via `az deployment sub show`, so no extra repo variables are needed.
* `function-deploy.yml` — `func azure functionapp publish --build local` (Flex has no remote build),
  smoke-tests `GET /api/health` (the upload endpoint ships in the same app) and creates/updates the
  Event Grid blob webhook subscription.

**Authentication:** students cannot create service principals in the FH OOe tenant (app registration is
disabled — verified with `az ad app create`: "Insufficient privileges"). Therefore `preflight.sh` step 6
stores your az CLI token store (base64 tar of `~/.azure/msal_token_cache.json` + `azureProfile.json`) as the
repo **secret `AZURE_CLI_TOKENS`**; each workflow decodes it into `$HOME/.azure` on the runner and runs
`az account set`. Set by preflight: secrets `AZURE_CLI_TOKENS`, `UPLOAD_TOKEN`; variables `AZURE_SUBSCRIPTION_ID`,
`AZURE_TENANT_ID`, `RESOURCE_GROUP`, `LOCATION`, `DEPLOYMENT_NAME`.

> **Security:** the secret carries *your* credentials (Owner on your own subscription). Keep the fork
> **private** and never grant write access to others — anyone with write access can read secrets via a
> workflow run. GitHub masks secret values in logs. The refresh token lasts ~90 days; re-run
> `bash scripts/preflight.sh` to refresh it.
>
> If the workflows can't authenticate (e.g. token expired), re-run preflight step 6. Manual equivalent:
> [`scripts/README.md`](scripts/README.md) section 6.

## 9. Expected costs (Azure for Students credit: ~USD 80–100)

| Component | Cost driver | Expected |
|---|---|---|
| Flex Consumption function (analysis + upload endpoint) | free grant (250k executions + 100k GB-s/month) | ≈ $0 |
| gpt-5-mini | ~$0.25/1M input + ~$2.00/1M output tokens | ≈ **$0.002 per image** |
| Cosmos DB (serverless) | $0.25 per million RUs | ≈ $0 |
| Storage / Event Grid / logs | pennies; first 100k events + 5 GB logs free | ≈ $0 |

**Total: a few dollars at most — there is no daily-rated resource any more (no registry or container
environment); the cost is dominated by model tokens.** Well below your credit. The budget alert from step 3 emails you at 80%.

## 10. Troubleshooting

* **Function never triggers** → check the Event Grid subscription: storage account → Events →
  the system topic must have a subscription named `sub-<funcapp>-AnalyzeImage` with
  `Microsoft.Storage.BlobCreated` filtered to the `imageanalysis` container and a **webhook** endpoint
  `/runtime/webhooks/blobs?functionName=Host.Functions.AnalyzeImage&code=<blobs_extension key>`
  (re-create it with the command in step 5 if missing). On Flex Consumption the blob trigger *requires*
  the Event Grid source (polling is not supported).
* **401 from /api/upload** → you forgot the `X-Upload-Token` header (see step 7).
* **Model deployment fails / quota 0 TPM** → see step 3; request quota increase or switch region/model
  (`modelName`/`modelVersion` params in `infrastructure/main.bicep`).
* **Role assignment errors right after deployment** → re-run the deployment (AAD propagation delay).
* **Re-deploying after deleting the resource group** → Cognitive Services accounts are soft-deleted;
  purge them first: portal → Cognitive Services → *Manage deleted resources* → **Purge**.
* **403 from the function on Cosmos/Storage/Foundry** → the managed identity role assignments
  (RBAC module) may not have propagated yet; wait a minute and retry.

## 11. Cleanup (do this when you are done!)

```bash
az group delete --name rg-clc3-<your-lastname> --yes --no-wait
```

This removes everything. Remember to purge
soft-deleted Cognitive Services accounts afterwards (see troubleshooting) if you want to re-use the names.

## 12. Repo layout

```
├── docs/implementation-plan.md    detailed design + research + cost validation
├── docs/validation.md             live test results + pitfalls (E1-E12, C1-C3)
├── docs/diagrams/                 mermaid diagrams (rendered by GitHub):
│   ├── architecture.mermaid       end-to-end architecture & request flow
│   ├── infrastructure.mermaid     Bicep modules -> resource group
│   ├── cicd.mermaid               preflight wiring + the 3 workflows (token auth)
│   └── observability.mermaid      all resources -> Log Analytics / Azure Monitor
├── scripts/preflight.sh           Step 0: allowed regions + quotas (see scripts/README.md)
├── infrastructure/main.bicep      subscription-scope deployment + modules/
├── src/image-analysis-function/   Flex Consumption functions: upload.py (HTTP upload) + function_app.py
│                                  (blob trigger → Foundry SDK → Cosmos output)
└── .github/workflows/             infra-deploy / function-deploy
```
