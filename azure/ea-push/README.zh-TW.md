# Azure 費用匯出推送（EA 註冊帳戶層級）

> English: [`README.md`](README.md)

> **預覽版。** 已在單一訂閱的匯出上完成端到端驗證（見[驗證狀態](#驗證狀態)）。正式使用前請先與 LumiTure 窗口確認。

標準的 [Azure onboarding](../README.zh-TW.md) 是由 LumiTure 從貴司的 Storage Account 複製費用匯出檔。若以下情況無法這樣做，請改用本推送模式：

- 匯出用的 Storage Account 封鎖了外部網路存取；或
- 在 **EA 註冊帳戶（Billing account）層級**建立匯出，一份匯出涵蓋所有訂閱。

貴司在自己的 tenant 部署一個小型 Azure Function。每天 Cost Management 匯出完成後，Function 會依訂閱拆分檔案，再上傳到 LumiTure 提供的 Blob container。Function 由貴司擁有與維運，LumiTure 只接收檔案。

## 運作方式

```
Cost Management 匯出 ──► 貴司 Storage Account ──(Event Grid: BlobCreated)──► 貴司 Function
                                                                                │
                                         依 SubscriptionId 拆分、上傳、最後發布 │
                                                                                ▼
                                                               LumiTure Blob container
```

1. Azure 寫出一次匯出。**分割（partitioned）**的匯出會先寫資料檔，最後寫 `manifest.json`；**未分割**的匯出只寫一個 CSV。
2. Function 只處理代表「這次匯出已完成」的事件：`manifest.json`，或那一個 CSV。個別資料檔的事件會略過。
3. 讀取所有資料檔一次，每個訂閱各寫出一組 gzip CSV，保留原始欄位標頭。
4. 分割的匯出會檢查讀到的筆數是否等於 manifest 的 `dataRowCount`，不符就不發布。
5. 每個訂閱先上傳所有檔案，最後才寫 `_current.json` 指標，LumiTure 不會讀到寫到一半的月份。

每次上傳都是「本月至今」的完整快照，取代前一次。同一事件重送不會重複發布，較舊的匯出也不會覆蓋較新的。

## LumiTure 提供

| 項目 | 設定名稱 |
|---|---|
| Storage Account 名稱 | `LUMITURE_STORAGE_ACCOUNT` |
| Container 名稱 | `LUMITURE_CONTAINER` |
| 可寫入的身分 | `LUMITURE_AUTH_TENANT_ID`、`LUMITURE_AUTH_CLIENT_ID`，加上 `LUMITURE_AUTH_CLIENT_SECRET` 或 `LUMITURE_AUTH_CERT_PATH` |

## 需要貴司提供

- **Tenant ID**（`CUSTOMER_TENANT_ID`）。
- 要納入的**訂閱 ID 清單**。LumiTure 需先建立每個訂閱，資料才會載入；未建立的訂閱不會被讀取。

## 前置條件

- Cost Management 匯出設定：類型 **Actual cost**、**每日（Daily）**、**本月至今（Month-to-date）**、格式 **CSV**。建議開啟分割（partitioning）。
- 若在註冊帳戶層級，需使用有權在該註冊帳戶建立匯出的帳號。
- 在訂閱中建立 Function App、角色指派與 Event Grid 訂閱的權限。
- Function 可對外連線 HTTPS 到 `<LUMITURE_STORAGE_ACCOUNT>.blob.core.windows.net`。

## 部署

在 Azure Cloud Shell（Bash）或任何有 `az` 的環境執行，先替換第一段的值。

```bash
RG=<Function 用的資源群組>
LOCATION=<區域，例如 eastasia>
EXPORT_ACCOUNT=<匯出寫入的 Storage Account>
EXPORT_RG=<其資源群組>
EXPORT_CONTAINER=<匯出寫入的 container>
FN=<全域唯一的 Function App 名稱>
FN_STORAGE=<Function 主機用的新 Storage Account 名稱>

git clone https://github.com/CloudMile-Product/lumiture-cloud-onboard.git
cd lumiture-cloud-onboard/azure/ea-push

# 1. Function App（Flex Consumption、Python），啟用 managed identity
az group create -n $RG -l $LOCATION
az storage account create -n $FN_STORAGE -g $RG -l $LOCATION --sku Standard_LRS --allow-blob-public-access false
az functionapp create -g $RG -n $FN --storage-account $FN_STORAGE \
  --flexconsumption-location $LOCATION --runtime python --runtime-version 3.12
PRINCIPAL=$(az functionapp identity assign -g $RG -n $FN --query principalId -o tsv)

# 2. 讓 Function 可讀取匯出檔
EXPORT_ID=$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query id -o tsv)
az role assignment create --assignee-object-id $PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Reader" --scope $EXPORT_ID

# 3. 設定（LumiTure 提供的值，加上貴司 tenant ID）
az functionapp config appsettings set -g $RG -n $FN --settings \
  SOURCE_CONTAINER=$EXPORT_CONTAINER \
  CUSTOMER_TENANT_ID=<貴司 tenant ID> \
  LUMITURE_STORAGE_ACCOUNT=<LumiTure 提供> LUMITURE_CONTAINER=<LumiTure 提供> \
  LUMITURE_AUTH_TENANT_ID=<LumiTure 提供> LUMITURE_AUTH_CLIENT_ID=<LumiTure 提供> \
  LUMITURE_AUTH_CLIENT_SECRET=<LumiTure 提供>
# 選用：只傳送這些訂閱
# az functionapp config appsettings set -g $RG -n $FN --settings ALLOWED_SUBSCRIPTION_IDS=<id1>,<id2>

# 4. 部署程式
zip -q /tmp/ea-push.zip function_app.py splitter.py azure_io.py host.json requirements.txt
az functionapp deployment source config-zip -g $RG -n $FN --src /tmp/ea-push.zip --build-remote true
az functionapp function list -g $RG -n $FN --query '[].name' -o tsv   # 應看到 .../on_export_blob

# 5. 匯出檔建立時觸發 Function
az eventgrid system-topic create -g $EXPORT_RG -n $EXPORT_ACCOUNT-topic \
  -l "$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query location -o tsv)" \
  --topic-type Microsoft.Storage.StorageAccounts --source $EXPORT_ID
az eventgrid system-topic event-subscription create -g $EXPORT_RG --system-topic-name $EXPORT_ACCOUNT-topic \
  -n lumiture-ea-push --endpoint-type azurefunction \
  --endpoint "$(az functionapp show -g $RG -n $FN --query id -o tsv)/functions/on_export_blob" \
  --included-event-types Microsoft.Storage.BlobCreated \
  --subject-begins-with /blobServices/default/containers/$EXPORT_CONTAINER/
```

若該 Storage Account 已有 Event Grid system topic（一個帳戶只能有一個），第 5 步請沿用：略過 `system-topic create`，把既有名稱帶入 `event-subscription create`。

若匯出用的 Storage Account 關閉了公開網路存取，Function 需以私有方式連線（VNet integration 搭配 Storage Account 的 private endpoint）。這部分依貴司網路架構而定，本文不涵蓋。

## 驗證

下一次匯出執行後（或在匯出上按 **Run now**），到 Application Insights 查看 Function 記錄中的 `Run summary`：會列出每個訂閱的 `published N part(s), M rows`，以及 `rows_without_subscription`。再把執行時間告知 LumiTure，由我們確認資料已進來。

## 手動或排程執行

`cli.py` 以相同程式處理一次匯出，可用於第一次測試，或改用排程取代 Event Grid：

```bash
pip install -r requirements.txt
export CUSTOMER_TENANT_ID=... LUMITURE_STORAGE_ACCOUNT=... LUMITURE_CONTAINER=... \
       LUMITURE_AUTH_TENANT_ID=... LUMITURE_AUTH_CLIENT_ID=... LUMITURE_AUTH_CLIENT_SECRET=...
az login   # 以 az 登入身分讀取來源匯出（DefaultAzureCredential）
python cli.py --account <匯出 Storage Account> --container <匯出 container> --prefix <匯出根資料夾>
```

未指定 `--manifest` 時，會挑 `--prefix` 底下最新一次已完成的匯出。

## 傳送哪些資料

只傳送匯出檔中的資料列，依訂閱拆分，欄位與原匯出相同。沒有 `SubscriptionId` 的資料列不會傳送，`Run summary` 會記錄筆數。設定 `ALLOWED_SUBSCRIPTION_IDS` 時，只傳送清單內的訂閱。

## 驗證狀態

2026-12-17 以真實的單一訂閱匯出驗證：

- 兩種匯出格式：分割 + gzip（含 `manifest.json`）與未分割 CSV。
- 筆數與 manifest 相符（218 = 218）；重送不重複發布；較舊的匯出不會覆蓋較新的。
- LumiTure 的 loader 讀取發布的檔案：筆數相同、欄位符合 schema、費用總和與原始檔相同。
- Event Grid → Function → 發布（managed identity）：manifest 寫入後 3 秒完成發布。

尚未驗證：

- 真實的多訂閱 EA 註冊帳戶匯出。依訂閱拆分目前只有單元測試涵蓋。
- 以其他 tenant 的身分寫入 LumiTure 的 storage。
- 非常大的匯出檔。`host.json` 設定 10 分鐘逾時。

## 測試

```bash
pip install -r requirements.txt pytest
python -m pytest -q tests
```
