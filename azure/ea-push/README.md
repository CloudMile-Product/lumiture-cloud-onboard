# Azure cost export push (EA enrollment scope)

> 繁體中文：[`README.zh-TW.md`](README.zh-TW.md)

> **Preview.** Validated end to end on a single-subscription export (details in [Status](#status)). Talk to your LumiTure contact before you run it in production.

The standard [Azure onboarding](../README.md) lets LumiTure copy your cost export out of your storage account. Use this push mode instead when that is not possible, for example when:

- your export storage account blocks access from outside your network, or
- you export at **EA enrollment (billing account) scope**, so one export covers every subscription.

You deploy a small Azure Function in your own tenant. Each time your daily Cost Management export finishes, the Function splits it by subscription and uploads the subscriptions you agreed with LumiTure to the Blob container LumiTure gives you. You own and run the Function; LumiTure only receives the files.

## How it works

```
Cost Management export ──► your storage account ──(Event Grid: BlobCreated)──► your Function
                                                                                   │
                       keep allowed subscriptions, split by subscription, upload   │
                                                                                   ▼
                                                              LumiTure Blob container
```

1. Azure writes the export run under the export's root folder (`SOURCE_PREFIX`, or `FOCUS_SOURCE_PREFIX` for the FOCUS export). A **partitioned** run writes its data parts and then `manifest.json`; an **unpartitioned** run writes one CSV.
2. The Function acts only on the blob that means a run of that export is complete: `manifest.json`, or the single CSV, inside a single-month `YYYYMMDD-YYYYMMDD` folder under that root. Data parts, other exports in the same container (such as amortized) and other storage accounts are ignored.
3. For a partitioned run, the manifest must list its parts and their row count. If it is unreadable, a part is missing, or the rows read do not add up to `dataRowCount`, nothing is published and the run fails.
4. Only rows of subscriptions in `ALLOWED_SUBSCRIPTION_IDS` are sent. Each one gets a gzip CSV set with the original header.
5. Per subscription, it uploads all parts first and switches the `_current.json` pointer last, so LumiTure never reads a half-written month. Published parts are never rewritten.

Each upload is a full month-to-date snapshot that replaces the previous one (except for a subscription with no rows in the run; see [Limitations](#limitations)).

- **Repeats are cheap.** After a run is fully published, the Function records it under `<tenant ID>/_runs/`. A repeated event, or an older run arriving late, is answered from that record without downloading the export.
- **One run at a time per tenant and export type**, using a lease on a lock blob. The lease is renewed while the export is split and uploaded.
- **No lost updates.** The pointer is switched only if nobody changed it since it was read. If it changed, the run fails after finishing the other subscriptions, and Event Grid redelivers it. An older run never replaces a newer one.
- **Cleanup.** After a new snapshot is published, older ones are deleted, except the one it replaced. Nothing is deleted if another run has published since.

## What LumiTure provides

| Item | Used as |
|---|---|
| Storage account and container | `LUMITURE_STORAGE_ACCOUNT`, `LUMITURE_CONTAINER` |
| LumiTure's tenant ID | `LUMITURE_AUTH_TENANT_ID` |
| Write access for **your tenant only**, granted to the upload identity (see below) | — |
| Your tenant ID and subscription IDs **exactly as registered in LumiTure** | `CUSTOMER_TENANT_ID`, `ALLOWED_SUBSCRIPTION_IDS` |

### The upload identity

Register an app in your Entra ID with supported account types **Accounts in any organizational directory (multitenant)**, and create a client secret for it, ideally kept in your Key Vault. Send LumiTure only the app's **Application (client) ID**, never the secret. LumiTure adds the app to its tenant and grants it the access below. Set `LUMITURE_AUTH_CLIENT_ID` to your app's client ID and `LUMITURE_AUTH_CLIENT_SECRET` to your own secret. No credential crosses between the companies, and you rotate the secret on your own schedule.

If your policy does not allow multitenant apps, contact LumiTure.

The identity is used only for your tenant. LumiTure grants it **Storage Blob Data Contributor** on the container, with an attribute-based access condition that limits it to your tenant's folder (`<tenant ID>/`) for both blob paths and listing. Inside that folder the Function reads, writes, lists and deletes blobs and takes a lease on its lock blob. Anything outside it is denied by Azure, not by this code, so the identity cannot read or change any other customer's data.

Use push or LumiTure's standard copy for a subscription, never both: the two would overwrite each other's snapshots. If LumiTure copied this subscription before, ask them to stop that first. The Function logs a warning when it replaces a snapshot written by LumiTure's copier.

## What LumiTure needs from you

- Your **tenant ID**.
- The list of **subscription IDs** to include. Each one must be registered in your LumiTure organization (**Authorization → Connect Azure**); only registered subscriptions are loaded. Subscriptions not on the list never leave your tenant.
- Your upload app's **Application (client) ID**.

## Prerequisites

- A Cost Management export with: type **Actual cost**, **Daily**, **Month-to-date**, format **CSV**. Partitioning on is recommended. Note its storage account, container and root folder.
- Recommended: a second export, type **Cost and usage details (FOCUS)**, with the same scope, schedule, format, storage account and container, but its own folder, e.g. `cost/daily-focus-cost/`. LumiTure's FOCUS views stay empty without it.
- At enrollment scope, an account that is allowed to create exports on that enrollment.
- Rights to deploy: see [Deploy](#deploy).
- Outbound HTTPS from the Function to `<LUMITURE_STORAGE_ACCOUNT>.blob.core.windows.net` and `login.microsoftonline.com`.

## Deploy

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCloudMile-Product%2Flumiture-cloud-onboard%2Fea-push-v1.1.0%2Fazure%2Fea-push%2Fdeploy%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2FCloudMile-Product%2Flumiture-cloud-onboard%2Fea-push-v1.1.0%2Fazure%2Fea-push%2Fdeploy%2FcreateUiDefinition.json)

The button opens a form in the Azure portal. One deployment creates everything: the Function App with its code, its identity and roles, its settings, its own storage account, logging and the Event Grid subscription. You need no command line and no Python.

**Before you start**

- The export exists and has finished at least once.
- Your upload app exists, LumiTure has granted it access, and its client secret is in an Azure Key Vault that uses **Azure RBAC** (recommended). You can also type the secret into the form.
- If the export storage account already has an Event Grid system topic (check **Events** on the account), you have its name. An account can have only one, and the deployment fails if you leave it out.
- You are **Owner**, or Contributor plus Role Based Access Control Administrator, on the resource groups of the Function, the export storage account and the Key Vault. The template assigns roles in all three.
- The export storage account, the Key Vault and the VNet (if you use one) are in the same subscription as the Function.
- With a VNet, you also need `join` rights on both subnets, on the VNet when the template creates the DNS zone, and on the zone when you use an existing one. Network Contributor on the VNet and Private DNS Zone Contributor on the zone cover this.
- The subscription has these resource providers registered: `Microsoft.Web`, `Microsoft.Storage`, `Microsoft.EventGrid`, `Microsoft.ManagedIdentity`, `Microsoft.Insights`, `Microsoft.OperationalInsights`, and with a VNet also `Microsoft.App` and `Microsoft.Network`. Registering them needs rights on the subscription, not only on a resource group.
- If your Azure Policy requires tags, deploy from the command line and pass `tags`: the form has no field for them.

The button uses the released version `ea-push-v1.1.0`, not the latest code. To review the package first, download it from that release and compare it with the SHA-256 listed there. [`deploy/requirements.lock`](deploy/requirements.lock) lists every third-party package in it, with exact versions and hashes. The deployment itself does not check the SHA-256: if you need that guarantee, host the copy you checked and pass its URL as `packageUri` on the command line. That URL must not contain a token (such as a SAS), because the deployment history shows it.

**Check the setup**

[`deploy/check.sh`](deploy/check.sh) finds the usual problems. It is read-only and prints no secrets, so you can send its output to LumiTure.

```bash
curl -fsSLO https://raw.githubusercontent.com/CloudMile-Product/lumiture-cloud-onboard/ea-push-v1.1.0/azure/ea-push/deploy/check.sh
# Before you deploy, in Azure Cloud Shell. Without a VNet, leave out -f, -p and -z.
bash check.sh before -g <resource group> -n <Function name> -s <export storage account> -c <container> -v <Key Vault> \
  -f <Function subnet ID> -p <private endpoint subnet ID> -z <DNS zone ID>
# Connections, on a machine in the VNet (bash and curl). Leave out -P when the storage account is public.
bash check.sh network -s <export storage account> -t <LUMITURE_STORAGE_ACCOUNT> -v <Key Vault> -P
# After you deploy, or when no data arrives, in Azure Cloud Shell
bash check.sh after -g <resource group> -n <Function name>
```

Each line is `OK`, `WARN` (check it with your team) or `FAIL` (fix it first). `before` reads your settings and permissions, but cannot see a firewall appliance: use `network` for that. `network` tests from the machine you run it on, and the Function's subnet can have different rules.

**Update, rebuild, remove**

| To | Do this |
|---|---|
| Change a setting, or add a subscription | Open the form again with the **same Function App name**, resource group and region, fill in every field, and deploy |
| Update the code | The same, with the button from the newer version of this page |
| Rebuild | Delete the Function App, then deploy again with the same name, **resource group** and region. Its identity and roles are kept. Then run the export again, or wait for the next daily run: Event Grid may drop events for a deleted Function |
| Remove | Note the storage account in the setting `AzureWebJobsStorage__accountName`: it belongs to this Function only. Delete the Function App, that storage account, `<name>-plan`, `<name>-logs`, the Application Insights `<name>`, any private endpoints `<name>-host-blob` and `<name>-export-blob`, and the event subscription `lumiture-ea-push-<name>` on the export storage account's system topic. Remove the role assignments of the identity `<name>-id` on the export container and the Key Vault secret, then delete the identity. If the template created them and nothing else uses them, also delete the system topic `<account>-topic` and the private DNS zone (its VNet link first) |
| Stop using a VNet | Rebuild; do not only change the option, because the Function stays connected to the VNet. First make sure the export storage account allows public access: the Function will need it. Delete the Function App, deploy again without the option, then delete the private endpoints `<name>-host-blob` and `<name>-export-blob`. A deployment never deletes resources |

A deployment replaces all of the Function's settings: a setting you added by hand is lost. Files that arrive during a deployment or right after it can be refused at first. Event Grid sends them again, usually within 10 minutes, and an older file never replaces a newer one. If the `onedeploy` step takes more than a few minutes, the installation is blocked: open the destinations under [Storage without public access](#storage-without-public-access), cancel the deployment, wait a few minutes and deploy again. If a first deployment stops at the last step (`-events`), deploy again: Azure had not registered the new Function yet.

### Network options

| Option | Use it when |
|---|---|
| Public endpoints | Your policies allow storage accounts with public network access |
| VNet for outbound traffic | Traffic must leave through your VNet, but storage accounts stay public |
| VNet + private endpoints | Storage accounts must not allow public network access |

### Storage without public access

If your policy turns off public network access on storage accounts, choose **VNet + private endpoints** in the form. The Function then reaches the export storage account and its own storage account over private endpoints, and its own account is created with public access disabled. Your network team prepares:

- A subnet for the Function: `/27` or larger, delegated to `Microsoft.App/environments`, not used by anything else, in the Function's region. The `Microsoft.App` resource provider must be registered.
- Another subnet for the private endpoints.
- The private DNS zone `privatelink.blob.core.windows.net`. The form can create it and link it to the VNet. If your VNet already uses such a zone, choose the existing one and give its resource ID. With custom DNS servers or a hub VNet, that is the zone your DNS servers resolve from, often in another subscription. Create a new zone only when the VNet uses Azure-provided DNS and has no such zone.
- Whether the export storage account already has a blob private endpoint. If it does, do **not** let the form create another one: it would replace the shared DNS record, and other systems could lose access to the account.
- Outbound HTTPS (443) from the Function's subnet to `<LUMITURE_STORAGE_ACCOUNT>.blob.core.windows.net` and `login.microsoftonline.com`, to your Key Vault (`<vault>.vault.azure.net`), and to Azure Monitor (service tag `AzureMonitor`) for logs.
- **While you deploy or update**, more outbound HTTPS: the service tag `AzureCloud`, and `github.com` and `release-assets.githubusercontent.com` for the code package. The installation runs inside your VNet. If these are blocked it does not fail, it hangs. You can close them afterwards. To avoid GitHub, host the package yourself and pass `packageUri`.

**VNet for outbound traffic** needs the first item and the last two. The Function's subnet must then also reach the export storage account and the Function's own storage account (service tag `Storage`).

The Function App itself keeps its public endpoint, because Event Grid calls it there. Those calls are authenticated with the Function's key. If you add access restrictions, allow the service tag `AzureEventGrid`: Event Grid does not retry a 403.

With any network option, a Key Vault with its firewall on must be reachable from the Function. A Key Vault without public access needs its own private endpoint, and the zone `privatelink.vaultcore.azure.net` linked to the VNet. The template does not create those.

An export can write to a storage account without public access only if the export has a system-assigned identity with Storage Blob Data Contributor on it and the account allows trusted Microsoft services.

### Deploy the template from a command line

```bash
az deployment group create -g <resource group> --template-file deploy/azuredeploy.json --parameters \
  functionAppName=<name> exportStorageAccountName=<account> exportContainerName=<container> \
  sourcePrefix=cost/daily-actual-cost/ allowedSubscriptionIds=<from LumiTure, comma-separated> \
  lumitureStorageAccount=<from LumiTure> lumitureContainer=<from LumiTure> lumitureTenantId=<from LumiTure> \
  uploadClientId=<client ID> keyVaultName=<vault> keyVaultSecretName=<secret>
```

Add `exportStorageResourceGroup` or `keyVaultResourceGroup` when the storage account or the vault is in another resource group. `existingSystemTopicName` takes the name of an existing system topic.

For [storage without public access](#storage-without-public-access), also add `functionSubnetId` and `privateEndpointSubnetId`, and `blobPrivateDnsZoneId` when the DNS zone already exists. As in the form, no private endpoint is created for the export storage account by default. Add `createExportPrivateEndpoint=true` only when the account has none and the VNet cannot reach it.

All parameters are described in [`deploy/main.bicep`](deploy/main.bicep).

## Deploy step by step

A similar setup with individual commands, without private networking. Use it only if you cannot use the template. Update a Function created this way with these commands, not with the template: its identity, plan and storage are different.

Run in Azure Cloud Shell (Bash), or in **bash** with `az` installed (`read -rsp` in step 3 does not work in zsh). Replace the values in the first block and every `<...>` in step 3.

```bash
RG=<resource group for the Function>
LOCATION=<region, e.g. eastasia>
EXPORT_ACCOUNT=<storage account the export writes to>
EXPORT_RG=<its resource group>
EXPORT_CONTAINER=<container the export writes to>
SOURCE_PREFIX=<export root folder + export name, e.g. cost/daily-actual-cost/>
FOCUS_SOURCE_PREFIX=<the same for the FOCUS export, e.g. cost/daily-focus-cost/; leave empty if you have none>
FN=<globally unique Function App name>
FN_STORAGE=<new storage account name for the Function host>

git clone --branch ea-push-v1.1.0 --depth 1 https://github.com/CloudMile-Product/lumiture-cloud-onboard.git
cd lumiture-cloud-onboard/azure/ea-push

# 0. Resource providers (once per subscription; no-op if already registered)
az provider register -n Microsoft.Web --wait
az provider register -n Microsoft.EventGrid --wait

# 1. Function App (Flex Consumption, Python 3.12) with a managed identity
az group create -n $RG -l $LOCATION
az storage account create -n $FN_STORAGE -g $RG -l $LOCATION --sku Standard_LRS --allow-blob-public-access false
az functionapp create -g $RG -n $FN --storage-account $FN_STORAGE \
  --flexconsumption-location $LOCATION --runtime python --runtime-version 3.12
PRINCIPAL=$(az functionapp identity assign -g $RG -n $FN --query principalId -o tsv)

# 2. Let the Function read the export container (container scope only)
EXPORT_ID=$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query id -o tsv)
az role assignment create --assignee-object-id $PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Reader" --scope "$EXPORT_ID/blobServices/default/containers/$EXPORT_CONTAINER"

# 3. Settings. The secret is read without echo, so it stays out of shell history.
read -rsp "Client secret of the upload identity: " LT_SECRET; echo
[ -n "$LT_SECRET" ] || echo "The secret is empty: run the read line again before continuing"
az functionapp config appsettings set -g $RG -n $FN -o none --settings \
  SOURCE_ACCOUNT=$EXPORT_ACCOUNT SOURCE_CONTAINER=$EXPORT_CONTAINER SOURCE_PREFIX=$SOURCE_PREFIX \
  FOCUS_SOURCE_PREFIX=$FOCUS_SOURCE_PREFIX \
  CUSTOMER_TENANT_ID=<from LumiTure> ALLOWED_SUBSCRIPTION_IDS=<from LumiTure, comma-separated> \
  LUMITURE_STORAGE_ACCOUNT=<from LumiTure> LUMITURE_CONTAINER=<from LumiTure> \
  LUMITURE_AUTH_TENANT_ID=<from LumiTure> LUMITURE_AUTH_CLIENT_ID=<upload identity client ID> \
  LUMITURE_AUTH_CLIENT_SECRET="$LT_SECRET"
unset LT_SECRET

# 4. Deploy the code
zip -q /tmp/ea-push.zip function_app.py splitter.py azure_io.py host.json requirements.txt
az functionapp deployment source config-zip -g $RG -n $FN --src /tmp/ea-push.zip --build-remote true
az functionapp function list -g $RG -n $FN --query '[].name' -o tsv   # expect .../on_export_blob

# 5. Fire the Function when blobs are created in the export container (it ignores everything but finished runs)
az eventgrid system-topic create -g $EXPORT_RG -n $EXPORT_ACCOUNT-topic \
  -l "$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query location -o tsv)" \
  --topic-type Microsoft.Storage.StorageAccounts --source $EXPORT_ID
az eventgrid system-topic event-subscription create -g $EXPORT_RG --system-topic-name $EXPORT_ACCOUNT-topic \
  -n lumiture-ea-push-$FN --endpoint-type azurefunction \
  --endpoint "$(az functionapp show -g $RG -n $FN --query id -o tsv)/functions/on_export_blob" \
  --included-event-types Microsoft.Storage.BlobCreated \
  --subject-begins-with "/blobServices/default/containers/$EXPORT_CONTAINER/blobs/"
```

Notes:

- If the storage account already has an Event Grid system topic, reuse it in step 5 (an account can have only one): pass its name to `event-subscription create` and skip `system-topic create`.
- **Adding FOCUS to an existing deployment:** deploy the new code, set `FOCUS_SOURCE_PREFIX`, and widen the Event Grid filter. An older filter lets only the Actual cost folder through, so FOCUS events would never arrive and nothing would report it:
  ```bash
  az eventgrid system-topic event-subscription update -g $EXPORT_RG --system-topic-name $EXPORT_ACCOUNT-topic \
    -n lumiture-ea-push-$FN \
    --subject-begins-with "/blobServices/default/containers/$EXPORT_CONTAINER/blobs/"
  ```
- Instead of a plain app setting, you can keep the secret in Azure Key Vault and set `LUMITURE_AUTH_CLIENT_SECRET=@Microsoft.KeyVault(SecretUri=<secret URI>)`, after granting the Function's identity read access to that secret.
- A run that fails (for example a manifest that does not add up) is retried by Event Grid with backoff. To keep events that exhaust their retries, add a dead-letter destination to the event subscription.
- If your export storage account blocks public network access, the Function must reach it privately (VNet integration with a private endpoint on the storage account). These commands do not set that up: use the template, see [Storage without public access](#storage-without-public-access).
- If your enrollment spans several Entra tenants, tell LumiTure. Each subscription is stored under the tenant it is registered with, so deploy one Function per tenant, each with that tenant's ID and its own subscriptions.

## Verify

After the next export run (or trigger one with **Run now** on the export), first check that the Function App's **Environment variables** page shows the Key Vault reference of `LUMITURE_AUTH_CLIENT_SECRET` as resolved. If it is not, the deployment still succeeds, but uploads fail as if the secret were wrong. Then check the Function's log in Application Insights for `Run summary`:

| Field | Meaning |
|---|---|
| `subscriptions` | Per subscription: `published N part(s), M rows`, `already published`, or why it was skipped. A single text instead (`already published`, or `skipped: a newer run ...`) when the run record showed there was nothing to do. |
| `rows_read` / `manifest_rows` | Must be equal for a partitioned run |
| `rows_not_allowed` | Rows of subscriptions not in `ALLOWED_SUBSCRIPTION_IDS`; not sent |
| `cost_type` | Which export this run belongs to: `daily-actual-cost` or `daily-focus-cost`. Expect one summary per export you configured. |
| `rows_without_subscription` | Rows with no subscription ID; not sent, and logged at **error** level. Set an alert on it. |
| `subscriptions_absent` | Allowed subscriptions with no rows in this run |

If there is no `Run summary` at all, run `check.sh after` (see [Deploy](#deploy)), then look for `Not a finished run under ...` lines: they mean events arrive but `SOURCE_PREFIX` or `FOCUS_SOURCE_PREFIX` does not match where the export writes. If only FOCUS summaries are missing and there are no such lines either, check the Event Grid filter (see the note on adding FOCUS under [Deploy](#deploy)).

Then tell LumiTure the run time so they can confirm the data on their side.

## Run by hand or on a schedule

`cli.py` runs the same code, for a first test or for a scheduled job instead of Event Grid. Without `--trigger` it processes the newest finished run of **each month**, for each configured export, so the previous month's final export (Azure restates the last month early in the next one) is not missed. Runs already published are answered from the run record without downloading. It reads the same settings from the environment, run in bash:

```bash
pip install -r requirements.txt
export SOURCE_ACCOUNT=... SOURCE_CONTAINER=... SOURCE_PREFIX=... CUSTOMER_TENANT_ID=... ALLOWED_SUBSCRIPTION_IDS=... \
       LUMITURE_STORAGE_ACCOUNT=... LUMITURE_CONTAINER=... LUMITURE_AUTH_TENANT_ID=... LUMITURE_AUTH_CLIENT_ID=...
# export FOCUS_SOURCE_PREFIX=...   # only if you have a FOCUS export
read -rsp "Client secret: " LUMITURE_AUTH_CLIENT_SECRET; echo; export LUMITURE_AUTH_CLIENT_SECRET
az login   # the source export is read with your az login; LumiTure's storage only with the identity above
python cli.py                      # newest finished run of each month, for each export
python cli.py --trigger <path of a manifest.json or unpartitioned CSV>
```

Every selected run is attempted even if one fails. The exit code is non-zero if any run failed or a configured export has no finished run yet, so let your scheduler alert on it.

If any `LUMITURE_AUTH_*` value is missing, the Function and the CLI stop with an error rather than try another identity. `LUMITURE_AUTH_USE_DEFAULT_CREDENTIAL=true` replaces that identity with your own Azure login or managed identity. It exists only to test against a storage account of your own; never set it when sending to LumiTure.

## What is sent

Only rows of the subscriptions in `ALLOWED_SUBSCRIPTION_IDS`, split per subscription, with the export's own columns. Rows that carry no subscription ID are not sent.

## Limitations

- **A subscription with no rows keeps its last snapshot.** If an allowed subscription disappears from a run, its previous month-to-date data stays in LumiTure until a run includes it again. The run summary lists it under `subscriptions_absent`.
- Very large exports are not proven to fit the 10-minute timeout in `host.json`. Each run is spooled through the Function's temporary disk.

## Status

Validated on 2026-12-17 against a real single-subscription export:

- Both export formats: partitioned + gzip with `manifest.json`, and unpartitioned CSV.
- Row count matched the manifest (218 = 218). A repeated run published nothing; an older run did not replace a newer one.
- LumiTure's loader read the published files: same rows, columns matching its schema, same cost total as the source.
- Event Grid → Function → publish, using a managed identity: published about 3–10 seconds after the manifest landed. An amortized-cost run in the same container was ignored; older snapshots were pruned, keeping the replaced one; the lock was released after the run.
- The data part of a run was logged as `Not a finished run`; replaying a published run (and the scheduled CLI) answered `already published` from the run record without downloading the export.
- The per-customer identity: a service principal with Storage Blob Data Contributor on the container and the access condition limited to `<tenant ID>/`. It published, replayed and pruned through `cli.py`. Azure denied it (403) reading, overwriting, deleting, leasing or listing another folder, listing the whole container, writing at the container root, and writing to `<tenant ID>-other/`.
- A multitenant app with its own secret, added to the storage side with `az ad sp create --id <app ID>` and given the same role and condition: the same allowed and denied results, and `cli.py` published with it. The app and the storage were in one tenant.
- FOCUS (2026-12-28, single-subscription export): Event Grid → Function → publish within about 5 seconds of the manifest landing; 396 of 396 rows, content identical to the source; the Actual cost snapshot was untouched. LumiTure's load of the FOCUS file was not part of this test.

Template, tested on a live subscription: create, update and rebuild, each followed by exports published with rows identical to the source. The private network option, with public access disabled on the export storage account and the Function's own: two real exports published, 396 of 396 rows each.

Not yet validated:

- A Key Vault without public access.
- A real multi-subscription EA enrollment export. Splitting by subscription is covered by unit tests only.
- An identity from one Entra tenant writing to storage in another (both tests above ran within one tenant).
- Very large exports.

## Tests

```bash
pip install -r requirements.txt pytest
python -m pytest -q tests
```
