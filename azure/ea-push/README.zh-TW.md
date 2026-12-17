# Azure 費用匯出推送（EA 註冊帳戶層級）

> English: [`README.md`](README.md)

> **預覽版。** 已在單一訂閱的匯出上完成端到端驗證（見[驗證狀態](#驗證狀態)）。正式使用前請先與 LumiTure 窗口確認。

標準的 [Azure onboarding](../README.zh-TW.md) 是由 LumiTure 從貴司的 Storage Account 複製費用匯出檔。若以下情況無法這樣做，請改用本推送模式：

- 匯出用的 Storage Account 封鎖了外部網路存取；或
- 在 **EA 註冊帳戶（Billing account）層級**建立匯出，一份匯出涵蓋所有訂閱。

貴司在自己的 tenant 部署一個小型 Azure Function。每天 Cost Management 匯出完成後，Function 會依訂閱拆分檔案，只把與 LumiTure 約定的訂閱上傳到 LumiTure 提供的 Blob container。Function 由貴司擁有與維運，LumiTure 只接收檔案。

## 運作方式

```
Cost Management 匯出 ──► 貴司 Storage Account ──(Event Grid: BlobCreated)──► 貴司 Function
                                                                                │
                        只保留允許的訂閱、依 SubscriptionId 拆分、上傳         │
                                                                                ▼
                                                               LumiTure Blob container
```

1. Azure 把匯出寫在該匯出的根資料夾（`SOURCE_PREFIX`）底下。**分割（partitioned）**的匯出會先寫資料檔，最後寫 `manifest.json`；**未分割**的匯出只寫一個 CSV。
2. Function 只處理代表「這個匯出的這一次已完成」的檔案：`SOURCE_PREFIX` 底下單一月份 `YYYYMMDD-YYYYMMDD` 資料夾中的 `manifest.json`，或那一個 CSV。資料檔、同一 container 的其他匯出（amortized、FOCUS）、其他 Storage Account 一律略過。
3. 分割的匯出必須有 manifest 列出資料檔與筆數。manifest 無法讀取、缺少資料檔，或讀到的筆數不等於 `dataRowCount`，就不發布並讓這次執行失敗。
4. 只傳送 `ALLOWED_SUBSCRIPTION_IDS` 內訂閱的資料列，每個訂閱一組 gzip CSV，保留原始欄位標頭。
5. 每個訂閱先上傳所有檔案，最後才切換 `_current.json` 指標，LumiTure 不會讀到寫到一半的月份。已發布的檔案不會被改寫。

每次上傳都是「本月至今」的完整快照，取代前一次。同一 tenant 一次只處理一個匯出（以 lock blob 的 lease 控制）；指標只有在讀取後未被他人改動時才會切換；同一事件重送不會重複發布；較舊的匯出不會取代較新的。新快照發布後會刪除更舊的快照，但保留剛被取代的那一份。

## LumiTure 提供

| 項目 | 設定名稱 |
|---|---|
| Storage Account 與 container | `LUMITURE_STORAGE_ACCOUNT`、`LUMITURE_CONTAINER` |
| **只供貴司 tenant 使用**的身分 | `LUMITURE_AUTH_TENANT_ID`、`LUMITURE_AUTH_CLIENT_ID`、`LUMITURE_AUTH_CLIENT_SECRET` |
| **與 LumiTure 登錄內容完全一致**的 tenant ID 與訂閱 ID | `CUSTOMER_TENANT_ID`、`ALLOWED_SUBSCRIPTION_IDS` |

此身分每個客戶各一個。LumiTure 以屬性型存取條件，只允許它寫入 container 中貴司 tenant 的資料夾（`<tenant ID>/`），無法讀取或變更其他客戶的資料。寫到其他位置會被 Azure 拒絕，而不是靠這支程式擋。

## 需要貴司提供

- **Tenant ID**。
- 要納入的**訂閱 ID 清單**。LumiTure 會登錄每個訂閱，只載入已登錄的訂閱。不在清單上的訂閱，資料不會離開貴司 tenant。

## 前置條件

- Cost Management 匯出設定：類型 **Actual cost**、**每日（Daily）**、**本月至今（Month-to-date）**、格式 **CSV**。建議開啟分割（partitioning）。記下它的 Storage Account、container 與根資料夾。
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
SOURCE_PREFIX=<匯出根資料夾 + 匯出名稱，例如 cost/daily-actual-cost/>
FN=<全域唯一的 Function App 名稱>
FN_STORAGE=<Function 主機用的新 Storage Account 名稱>

git clone https://github.com/CloudMile-Product/lumiture-cloud-onboard.git
cd lumiture-cloud-onboard/azure/ea-push

# 0. 資源提供者（每個訂閱一次；已註冊則不影響）
az provider register -n Microsoft.Web --wait
az provider register -n Microsoft.EventGrid --wait

# 1. Function App（Flex Consumption、Python 3.12），啟用 managed identity
az group create -n $RG -l $LOCATION
az storage account create -n $FN_STORAGE -g $RG -l $LOCATION --sku Standard_LRS --allow-blob-public-access false
az functionapp create -g $RG -n $FN --storage-account $FN_STORAGE \
  --flexconsumption-location $LOCATION --runtime python --runtime-version 3.12
PRINCIPAL=$(az functionapp identity assign -g $RG -n $FN --query principalId -o tsv)

# 2. 讓 Function 可讀取匯出 container（僅限該 container）
EXPORT_ID=$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query id -o tsv)
az role assignment create --assignee-object-id $PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Reader" --scope "$EXPORT_ID/blobServices/default/containers/$EXPORT_CONTAINER"

# 3. 設定。secret 以不回顯方式輸入，不會留在 shell 歷史紀錄。
read -rsp "LumiTure 提供的 client secret: " LT_SECRET; echo
az functionapp config appsettings set -g $RG -n $FN -o none --settings \
  SOURCE_ACCOUNT=$EXPORT_ACCOUNT SOURCE_CONTAINER=$EXPORT_CONTAINER SOURCE_PREFIX=$SOURCE_PREFIX \
  CUSTOMER_TENANT_ID=<LumiTure 提供> ALLOWED_SUBSCRIPTION_IDS=<LumiTure 提供，逗號分隔> \
  LUMITURE_STORAGE_ACCOUNT=<LumiTure 提供> LUMITURE_CONTAINER=<LumiTure 提供> \
  LUMITURE_AUTH_TENANT_ID=<LumiTure 提供> LUMITURE_AUTH_CLIENT_ID=<LumiTure 提供> \
  LUMITURE_AUTH_CLIENT_SECRET="$LT_SECRET"
unset LT_SECRET

# 4. 部署程式
zip -q /tmp/ea-push.zip function_app.py splitter.py azure_io.py host.json requirements.txt
az functionapp deployment source config-zip -g $RG -n $FN --src /tmp/ea-push.zip --build-remote true
az functionapp function list -g $RG -n $FN --query '[].name' -o tsv   # 應看到 .../on_export_blob

# 5. 匯出根資料夾底下建立檔案時觸發 Function
az eventgrid system-topic create -g $EXPORT_RG -n $EXPORT_ACCOUNT-topic \
  -l "$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query location -o tsv)" \
  --topic-type Microsoft.Storage.StorageAccounts --source $EXPORT_ID
az eventgrid system-topic event-subscription create -g $EXPORT_RG --system-topic-name $EXPORT_ACCOUNT-topic \
  -n lumiture-ea-push --endpoint-type azurefunction \
  --endpoint "$(az functionapp show -g $RG -n $FN --query id -o tsv)/functions/on_export_blob" \
  --included-event-types Microsoft.Storage.BlobCreated \
  --subject-begins-with "/blobServices/default/containers/$EXPORT_CONTAINER/blobs/$SOURCE_PREFIX"
```

注意事項：

- 若該 Storage Account 已有 Event Grid system topic（一個帳戶只能有一個），第 5 步請沿用：略過 `system-topic create`，把既有名稱帶入 `event-subscription create`。
- secret 也可以存放在 Azure Key Vault，並設定 `LUMITURE_AUTH_CLIENT_SECRET=@Microsoft.KeyVault(SecretUri=<secret URI>)`，同時授權 Function 的身分讀取該 secret。
- 執行失敗時（例如 manifest 筆數不符），Event Grid 會以退避方式重試。若要保留重試用盡的事件，請在 event subscription 加上 dead-letter 目的地。
- 若匯出用的 Storage Account 關閉了公開網路存取，Function 需以私有方式連線（VNet integration 搭配 Storage Account 的 private endpoint）。這部分依貴司網路架構而定，本文不涵蓋。
- 若註冊帳戶涵蓋多個 Entra tenant，請告知 LumiTure。每個訂閱存放在其登錄的 tenant 底下，因此每個 tenant 各部署一個 Function，各自設定該 tenant 的 ID 與訂閱。

## 驗證

下一次匯出執行後（或在匯出上按 **Run now**），到 Application Insights 查看 Function 記錄中的 `Run summary`：

| 欄位 | 意義 |
|---|---|
| `subscriptions` | 每個訂閱：`published N part(s), M rows`、`already published`，或略過的原因 |
| `rows_read` / `manifest_rows` | 分割的匯出兩者必須相等 |
| `rows_not_allowed` | 不在 `ALLOWED_SUBSCRIPTION_IDS` 的訂閱資料列，不傳送 |
| `rows_without_subscription` | 沒有 `SubscriptionId` 的資料列，不傳送，並以 **error** 等級記錄。建議設定告警。 |
| `subscriptions_absent` | 允許的訂閱中，這次沒有任何資料列的訂閱 |

再把執行時間告知 LumiTure，由我們確認資料已進來。

## 手動或排程執行

`cli.py` 以相同程式處理一次匯出，可用於第一次測試，或改用排程取代 Event Grid。它從環境變數讀取與 Function 相同的設定：

```bash
pip install -r requirements.txt
export SOURCE_ACCOUNT=... SOURCE_CONTAINER=... SOURCE_PREFIX=... CUSTOMER_TENANT_ID=... ALLOWED_SUBSCRIPTION_IDS=... \
       LUMITURE_STORAGE_ACCOUNT=... LUMITURE_CONTAINER=... LUMITURE_AUTH_TENANT_ID=... LUMITURE_AUTH_CLIENT_ID=...
read -rsp "Client secret: " LUMITURE_AUTH_CLIENT_SECRET; echo; export LUMITURE_AUTH_CLIENT_SECRET
az login   # 以 az 登入身分讀取來源匯出（DefaultAzureCredential）
python cli.py                      # SOURCE_PREFIX 底下最新一次已完成的匯出
python cli.py --trigger <manifest.json 或未分割 CSV 的路徑>
```

## 傳送哪些資料

只傳送 `ALLOWED_SUBSCRIPTION_IDS` 內訂閱的資料列，依訂閱拆分，欄位與原匯出相同。沒有 `SubscriptionId` 的資料列不會傳送。

## 限制

- **沒有資料列的訂閱會保留上一份快照。** 若某個允許的訂閱在某次匯出中消失，它先前的本月至今資料會留在 LumiTure，直到之後的匯出再次包含它。`Run summary` 會在 `subscriptions_absent` 列出。
- 非常大的匯出檔是否能在 `host.json` 設定的 10 分鐘內完成，尚未驗證。每次執行都會經過 Function 的暫存磁碟。

## 驗證狀態

2026-12-17 以真實的單一訂閱匯出驗證：

- 兩種匯出格式：分割 + gzip（含 `manifest.json`）與未分割 CSV。
- 筆數與 manifest 相符（218 = 218）；重送不重複發布；較舊的匯出沒有取代較新的。
- LumiTure 的 loader 讀取發布的檔案：筆數相同、欄位符合 schema、費用總和與原始檔相同。
- Event Grid → Function → 發布（managed identity）：manifest 寫入後約 3–10 秒完成發布。同一 container 的 amortized 匯出被略過；舊快照已清除並保留被取代的那一份；執行結束後 lock 已釋放。

尚未驗證：

- 真實的多訂閱 EA 註冊帳戶匯出。依訂閱拆分目前只有單元測試涵蓋。
- 以其他 tenant 的客戶專屬身分，在存取條件下寫入 LumiTure 的 storage。
- 非常大的匯出檔。

## 測試

```bash
pip install -r requirements.txt pytest
python -m pytest -q tests
```
