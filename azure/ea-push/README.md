# Azure cost export push (EA enrollment scope)

> 繁體中文：[`README.zh-TW.md`](README.zh-TW.md)

> **Preview.** Validated end to end on a single-subscription export (details in [Status](#status)). Talk to your LumiTure contact before you run it in production.

The standard [Azure onboarding](../README.md) lets LumiTure copy your cost export out of your storage account. Use this push mode instead when that is not possible, for example when:

- your export storage account blocks access from outside your network, or
- you export at **EA enrollment (billing account) scope**, so one export covers every subscription.

You deploy a small Azure Function in your own tenant. Each time your daily Cost Management export finishes, the Function splits it by subscription and uploads the result to the LumiTure Blob container LumiTure gives you. You own and run the Function; LumiTure only receives the files.

## How it works

```
Cost Management export ──► your storage account ──(Event Grid: BlobCreated)──► your Function
                                                                                   │
                                     split by SubscriptionId, upload, then publish │
                                                                                   ▼
                                                              LumiTure Blob container
```

1. Azure writes the export run. A **partitioned** run writes its data parts and then `manifest.json`; an **unpartitioned** run writes one CSV.
2. The Function acts only on the event that means the run is complete: `manifest.json`, or the single CSV. Events for individual data parts are ignored.
3. It reads every part once and writes one gzip CSV set per subscription, with the original header.
4. For a partitioned run it checks that the rows read add up to the manifest's `dataRowCount`. If they don't, it publishes nothing.
5. Per subscription, it uploads all parts first and writes the `_current.json` pointer last, so LumiTure never reads a half-written month.

Each upload is a full month-to-date snapshot that replaces the previous one. A repeated event republishes nothing, and an older run never overwrites a newer one.

## What LumiTure provides

| Item | Used as |
|---|---|
| Storage account name | `LUMITURE_STORAGE_ACCOUNT` |
| Container name | `LUMITURE_CONTAINER` |
| Identity allowed to write to it | `LUMITURE_AUTH_TENANT_ID`, `LUMITURE_AUTH_CLIENT_ID`, plus `LUMITURE_AUTH_CLIENT_SECRET` or `LUMITURE_AUTH_CERT_PATH` |

## What LumiTure needs from you

- Your **tenant ID** (`CUSTOMER_TENANT_ID`).
- The list of **subscription IDs** to include. LumiTure registers each one before data can load, and only reads subscriptions it has registered.

## Prerequisites

- A Cost Management export with: type **Actual cost**, **Daily**, **Month-to-date**, format **CSV**. Partitioning on is recommended.
- At enrollment scope, an account that is allowed to create exports on that enrollment.
- Rights to create a Function App, a role assignment and an Event Grid subscription in your subscription.
- Outbound HTTPS from the Function to `<LUMITURE_STORAGE_ACCOUNT>.blob.core.windows.net`.

## Deploy

Run in Azure Cloud Shell (Bash) or any shell with `az`. Replace the values in the first block.

```bash
RG=<resource group for the Function>
LOCATION=<region, e.g. eastasia>
EXPORT_ACCOUNT=<storage account the export writes to>
EXPORT_RG=<its resource group>
EXPORT_CONTAINER=<container the export writes to>
FN=<globally unique Function App name>
FN_STORAGE=<new storage account name for the Function host>

git clone https://github.com/CloudMile-Product/lumiture-cloud-onboard.git
cd lumiture-cloud-onboard/azure/ea-push

# 1. Function App (Flex Consumption, Python) with a managed identity
az group create -n $RG -l $LOCATION
az storage account create -n $FN_STORAGE -g $RG -l $LOCATION --sku Standard_LRS --allow-blob-public-access false
az functionapp create -g $RG -n $FN --storage-account $FN_STORAGE \
  --flexconsumption-location $LOCATION --runtime python --runtime-version 3.12
PRINCIPAL=$(az functionapp identity assign -g $RG -n $FN --query principalId -o tsv)

# 2. Let the Function read the export
EXPORT_ID=$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query id -o tsv)
az role assignment create --assignee-object-id $PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Reader" --scope $EXPORT_ID

# 3. Settings (values from LumiTure, plus your tenant ID)
az functionapp config appsettings set -g $RG -n $FN --settings \
  SOURCE_CONTAINER=$EXPORT_CONTAINER \
  CUSTOMER_TENANT_ID=<your tenant ID> \
  LUMITURE_STORAGE_ACCOUNT=<from LumiTure> LUMITURE_CONTAINER=<from LumiTure> \
  LUMITURE_AUTH_TENANT_ID=<from LumiTure> LUMITURE_AUTH_CLIENT_ID=<from LumiTure> \
  LUMITURE_AUTH_CLIENT_SECRET=<from LumiTure>
# Optional: only send these subscriptions
# az functionapp config appsettings set -g $RG -n $FN --settings ALLOWED_SUBSCRIPTION_IDS=<id1>,<id2>

# 4. Deploy the code
zip -q /tmp/ea-push.zip function_app.py splitter.py azure_io.py host.json requirements.txt
az functionapp deployment source config-zip -g $RG -n $FN --src /tmp/ea-push.zip --build-remote true
az functionapp function list -g $RG -n $FN --query '[].name' -o tsv   # expect .../on_export_blob

# 5. Fire the Function when export blobs are created
az eventgrid system-topic create -g $EXPORT_RG -n $EXPORT_ACCOUNT-topic \
  -l "$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query location -o tsv)" \
  --topic-type Microsoft.Storage.StorageAccounts --source $EXPORT_ID
az eventgrid system-topic event-subscription create -g $EXPORT_RG --system-topic-name $EXPORT_ACCOUNT-topic \
  -n lumiture-ea-push --endpoint-type azurefunction \
  --endpoint "$(az functionapp show -g $RG -n $FN --query id -o tsv)/functions/on_export_blob" \
  --included-event-types Microsoft.Storage.BlobCreated \
  --subject-begins-with /blobServices/default/containers/$EXPORT_CONTAINER/
```

If the storage account already has an Event Grid system topic, reuse it in step 5 (an account can have only one): pass its name to `event-subscription create` and skip `system-topic create`.

If your export storage account blocks public network access, the Function must reach it privately (VNet integration with a private endpoint on the storage account). That setup depends on your network and is not covered here.

## Verify

After the next export run (or trigger one with **Run now** on the export), check the Function's log in Application Insights for `Run summary`. It lists each subscription with `published N part(s), M rows`, and `rows_without_subscription`. Then tell LumiTure the run time so they can confirm the data on their side.

## Run by hand or on a schedule

`cli.py` runs the same code on one export run, for a first test or for a scheduled job instead of Event Grid:

```bash
pip install -r requirements.txt
export CUSTOMER_TENANT_ID=... LUMITURE_STORAGE_ACCOUNT=... LUMITURE_CONTAINER=... \
       LUMITURE_AUTH_TENANT_ID=... LUMITURE_AUTH_CLIENT_ID=... LUMITURE_AUTH_CLIENT_SECRET=...
az login   # the source export is read with your az login (DefaultAzureCredential)
python cli.py --account <export storage account> --container <export container> --prefix <export root folder>
```

Without `--manifest` it picks the newest finished run under `--prefix`.

## What is sent

Only the rows of the export, split per subscription, with the export's own columns. Rows that carry no `SubscriptionId` are not sent; the run summary counts them. With `ALLOWED_SUBSCRIPTION_IDS` set, only those subscriptions are sent.

## Status

Validated on 2026-12-17 against a real single-subscription export:

- Both export formats: partitioned + gzip with `manifest.json`, and unpartitioned CSV.
- Row count matched the manifest (218 = 218). A repeated run published nothing; an older run did not overwrite a newer one.
- LumiTure's loader read the published files: same rows, columns matching its schema, same cost total as the source.
- Event Grid → Function → publish, using a managed identity: published 3 seconds after the manifest landed.

Not yet validated:

- A real multi-subscription EA enrollment export. Splitting by subscription is covered by unit tests only.
- Writing to LumiTure's storage with an identity from another tenant.
- Very large exports. `host.json` sets a 10-minute timeout.

## Tests

```bash
pip install -r requirements.txt pytest
python -m pytest -q tests
```
