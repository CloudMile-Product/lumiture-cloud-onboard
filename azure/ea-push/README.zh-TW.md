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
                        只保留允許的訂閱、依訂閱拆分、上傳                   │
                                                                                ▼
                                                               LumiTure Blob container
```

1. Azure 把匯出寫在該匯出的根資料夾（`SOURCE_PREFIX`，FOCUS 匯出則是 `FOCUS_SOURCE_PREFIX`）底下。**分割（partitioned）**的匯出會先寫資料檔，最後寫 `manifest.json`；**未分割**的匯出只寫一個 CSV。
2. Function 只處理代表「這個匯出的這一次已完成」的檔案：該根資料夾底下單一月份 `YYYYMMDD-YYYYMMDD` 資料夾中的 `manifest.json`，或那一個 CSV。資料檔、同一 container 的其他匯出（例如 amortized）、其他 Storage Account 一律略過。
3. 分割的匯出必須有 manifest 列出資料檔與筆數。manifest 無法讀取、缺少資料檔，或讀到的筆數不等於 `dataRowCount`，就不發布並讓這次執行失敗。
4. 只傳送 `ALLOWED_SUBSCRIPTION_IDS` 內訂閱的資料列，每個訂閱一組 gzip CSV，保留原始欄位標頭。
5. 每個訂閱先上傳所有檔案，最後才切換 `_current.json` 指標，LumiTure 不會讀到寫到一半的月份。已發布的檔案不會被改寫。

每次上傳都是「本月至今」的完整快照，取代前一次（這次沒有資料列的訂閱除外，見[限制](#限制)）。

- **重送不重做。** 一次匯出完整發布後，Function 會記錄在 `<tenant ID>/_runs/`。同一事件重送，或較舊的匯出晚到，都直接依這筆紀錄回應，不會下載匯出檔。
- **同一 tenant 的同一種匯出，一次只處理一個**，以 lock blob 的 lease 控制；拆分與上傳期間會持續續約。
- **不會蓋掉別人的更新。** 指標只有在讀取後未被改動時才會切換；若被改動，會先處理完其他訂閱，再讓這次執行失敗，由 Event Grid 重送。較舊的匯出不會取代較新的。
- **清理。** 新快照發布後，會刪除更舊的快照，但保留剛被取代的那一份；若之後已有其他執行發布，就不刪除。

## LumiTure 提供

| 項目 | 設定名稱 |
|---|---|
| Storage Account 與 container | `LUMITURE_STORAGE_ACCOUNT`、`LUMITURE_CONTAINER` |
| LumiTure 的 tenant ID | `LUMITURE_AUTH_TENANT_ID` |
| 授予上傳身分（見下方）**只限貴司 tenant** 的寫入權限 | — |
| **與 LumiTure 登錄內容完全一致**的 tenant ID 與訂閱 ID | `CUSTOMER_TENANT_ID`、`ALLOWED_SUBSCRIPTION_IDS` |

### 上傳身分

在貴司 Entra ID 註冊應用程式，支援的帳戶類型選**任何組織目錄中的帳戶（多租用戶）**，並建立 client secret，建議存放於貴司 Key Vault。只需將應用程式的**應用程式（用戶端）識別碼**提供給 LumiTure，secret 請勿提供。LumiTure 會將此應用程式加入其租用戶並授予下述權限。`LUMITURE_AUTH_CLIENT_ID` 填貴司應用程式的識別碼，`LUMITURE_AUTH_CLIENT_SECRET` 填貴司自己的 secret。兩家公司之間不需傳遞任何密碼，secret 也由貴司自行輪替。

若貴司政策不允許多租用戶應用程式，請與 LumiTure 聯繫。

此身分只用於貴司 tenant。LumiTure 授予它該 container 的 **Storage Blob Data Contributor**，並以屬性型存取條件，將 blob 路徑與列出（list）都限制在貴司 tenant 的資料夾（`<tenant ID>/`）。Function 在這個資料夾內會讀取、寫入、列出、刪除 blob，並對 lock blob 取得 lease。資料夾以外一律被 Azure 拒絕，而不是靠這支程式擋，因此無法讀取或變更其他客戶的資料。

同一個訂閱只能使用推送模式或 LumiTure 標準的複製模式其中一種，不可同時使用，否則兩邊會互相覆蓋快照。若 LumiTure 先前已複製此訂閱，請先請 LumiTure 停用。Function 取代 LumiTure 複製程式寫入的快照時會記錄警告。

## 需要貴司提供

- **Tenant ID**。
- 要納入的**訂閱 ID 清單**。每個訂閱都需在貴司的 LumiTure 組織中登錄（**Authorization → Connect Azure**），只會載入已登錄的訂閱。不在清單上的訂閱，資料不會離開貴司 tenant。
- 上傳用應用程式的**應用程式（用戶端）識別碼**。

## 前置條件

- Cost Management 匯出設定：類型 **Actual cost**、**每日（Daily）**、**本月至今（Month-to-date）**、格式 **CSV**。建議開啟分割（partitioning）。記下它的 Storage Account、container 與根資料夾。
- 建議再建立第二個匯出：類型**成本與使用量詳細資料（FOCUS）**，範圍、排程、格式、Storage Account 與 container 都相同，但使用自己的資料夾，例如 `cost/daily-focus-cost/`。沒有它，LumiTure 的 FOCUS 相關頁面不會有資料。
- 若在註冊帳戶層級，需使用有權在該註冊帳戶建立匯出的帳號。
- 部署所需的權限：見[部署](#部署)。
- Function 可對外連線 HTTPS 到 `<LUMITURE_STORAGE_ACCOUNT>.blob.core.windows.net` 與 `login.microsoftonline.com`。

## 部署

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FCloudMile-Product%2Flumiture-cloud-onboard%2Fea-push-v1.1.0%2Fazure%2Fea-push%2Fdeploy%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2FCloudMile-Product%2Flumiture-cloud-onboard%2Fea-push-v1.1.0%2Fazure%2Fea-push%2Fdeploy%2FcreateUiDefinition.json)

按鈕會在 Azure 入口網站開啟表單。一次部署就會建立全部資源：Function App 與程式、身分與角色、設定、專用的 Storage Account、記錄，以及 Event Grid 訂閱。不需要命令列，也不需要 Python。

**開始之前**

- 匯出已建立，且至少完成過一次。
- 上傳用應用程式已建立，LumiTure 已授權，client secret 已存放在使用 **Azure RBAC** 的 Key Vault（建議）。也可以在表單直接輸入 secret。
- 若匯出 Storage Account 已有 Event Grid 系統主題（請在該帳戶的**事件**頁面確認），請先記下其名稱。每個帳戶只能有一個，漏填會導致部署失敗。
- 您在 Function、匯出 Storage Account 與 Key Vault 的資源群組具有 **Owner**，或 Contributor 加上 Role Based Access Control Administrator。範本會在這三處指派角色。
- 匯出 Storage Account、Key Vault、VNet（若使用）與 Function 在同一個訂閱。
- 使用 VNet 時，還需要兩個子網路的 `join` 權限；由範本建立 DNS 區域時需要 VNet 的 `join` 權限，使用既有區域時需要該區域的 `join` 權限。VNet 的 Network Contributor 與該區域的 Private DNS Zone Contributor 已包含這些權限。
- 訂閱已註冊下列資源提供者：`Microsoft.Web`、`Microsoft.Storage`、`Microsoft.EventGrid`、`Microsoft.ManagedIdentity`、`Microsoft.Insights`、`Microsoft.OperationalInsights`，使用 VNet 時另需 `Microsoft.App` 與 `Microsoft.Network`。註冊需要訂閱層級的權限，只有資源群組的權限不夠。
- 若貴司的 Azure Policy 要求標籤，請以命令列部署並傳入 `tags`：表單沒有這個欄位。

按鈕使用已發布的版本 `ea-push-v1.1.0`，不是最新的程式碼。若要先檢查程式套件，請從該 release 下載，並比對其中列出的 SHA-256。[`deploy/requirements.lock`](deploy/requirements.lock) 列出套件內所有第三方套件的確切版本與雜湊值。部署過程本身不會比對 SHA-256；若需要這項保證，請自行存放已比對過的套件，以命令列部署時用 `packageUri` 指定網址。該網址不可包含權杖（例如 SAS），因為部署歷程會顯示它。

**檢查設定**

[`deploy/check.sh`](deploy/check.sh) 可找出常見問題。它只讀取、不做任何變更，也不會顯示 secret，因此可以將輸出結果提供給 LumiTure。

```bash
curl -fsSLO https://raw.githubusercontent.com/CloudMile-Product/lumiture-cloud-onboard/ea-push-v1.1.0/azure/ea-push/deploy/check.sh
# 部署前，在 Azure Cloud Shell 執行。不使用 VNet 時省略 -f、-p、-z。
bash check.sh before -g <資源群組> -n <Function 名稱> -s <匯出 Storage Account> -c <container> -v <Key Vault> \
  -f <Function 子網路 ID> -p <private endpoint 子網路 ID> -z <DNS 區域 ID>
# 測試連線，在 VNet 內的機器執行（需要 bash 與 curl）。Storage Account 為公開時省略 -P。
bash check.sh network -s <匯出 Storage Account> -t <LUMITURE_STORAGE_ACCOUNT> -v <Key Vault> -P
# 部署後，或沒有資料時，在 Azure Cloud Shell 執行
bash check.sh after -g <資源群組> -n <Function 名稱>
```

每一行會標示 `OK`、`WARN`（請與相關團隊確認）或 `FAIL`（需先修正）。`before` 檢查設定與權限，但看不到防火牆設備的規則，請用 `network` 測試。`network` 是從執行的機器測試，Function 子網路的規則可能不同。

**更新、重建、移除**

| 目的 | 做法 |
|---|---|
| 修改設定，或增加訂閱 | 以**相同的 Function App 名稱**、資源群組和區域再次開啟表單，填寫所有欄位後部署 |
| 更新程式 | 同上，並使用本頁新版本的按鈕 |
| 重建 | 刪除 Function App，再以相同名稱、**資源群組**和區域部署。身分與角色會保留。完成後請重新執行匯出，或等待隔天的匯出：Function 刪除期間，Event Grid 可能會捨棄事件 |
| 移除 | 先記下設定 `AzureWebJobsStorage__accountName` 中的 Storage Account，它只供這個 Function 使用。刪除 Function App、該 Storage Account、`<名稱>-plan`、`<名稱>-logs`、Application Insights `<名稱>`、private endpoint `<名稱>-host-blob` 與 `<名稱>-export-blob`（若有），以及匯出 Storage Account 系統主題上的事件訂閱 `lumiture-ea-push-<名稱>`。移除身分 `<名稱>-id` 在匯出 container 與 Key Vault secret 上的角色指派，再刪除該身分。若系統主題 `<帳戶>-topic` 與私人 DNS 區域由範本建立且沒有其他用途，也請刪除（DNS 區域需先刪除 VNet 連結） |
| 停用 VNet | 需要重建，不能只變更選項，否則 Function 仍會連接 VNet。先確認匯出 Storage Account 允許公開存取，因為 Function 之後會需要。刪除 Function App，不選該選項重新部署，再刪除 private endpoint `<名稱>-host-blob` 與 `<名稱>-export-blob`。部署不會刪除任何資源 |

每次部署都會取代 Function 的全部設定，手動加上的設定會消失。部署期間或剛完成時寫入的檔案，第一次可能被拒絕；Event Grid 會自動重送，通常在 10 分鐘內，且較舊的檔案不會取代較新的資料。若 `onedeploy` 步驟超過數分鐘，代表安裝被封鎖：請開放[Storage 關閉公開存取](#storage-關閉公開存取)列出的目的地，取消部署，等待數分鐘後再部署。若首次部署停在最後一步（`-events`），請再部署一次：Azure 尚未登錄新的 Function。

### 網路選項

| 選項 | 適用情況 |
|---|---|
| 公開端點 | 貴司政策允許 Storage Account 開放公開網路存取 |
| 對外流量走 VNet | 流量必須經由貴司 VNet 送出，但 Storage Account 維持公開 |
| VNet + 私人端點 | Storage Account 不得開放公開網路存取 |

### Storage 關閉公開存取

若貴司政策關閉 Storage Account 的公開網路存取，請在表單選擇 **VNet + 私人端點**。Function 會經由 private endpoint 連線到匯出 Storage Account 與自己的 Storage Account，後者建立時就會關閉公開存取。請網路團隊準備：

- Function 使用的子網路：至少 `/27`，委派給 `Microsoft.App/environments`，沒有其他用途，且與 Function 在同一區域。需先註冊 `Microsoft.App` 資源提供者。
- 另一個給 private endpoint 使用的子網路。
- 私人 DNS 區域 `privatelink.blob.core.windows.net`。表單可以建立並連結到 VNet；若 VNet 已在使用這個區域，請選擇既有區域並填入資源 ID。若使用自訂 DNS 伺服器或 hub VNet，請填 DNS 伺服器實際使用的區域，通常在其他訂閱。只有當 VNet 使用 Azure 提供的 DNS 且尚無此區域時，才建立新區域。
- 匯出 Storage Account 是否已有 blob 的 private endpoint。若已有，請**不要**讓表單再建立一個：它會取代共用的 DNS 記錄，其他系統可能因此無法連線到該帳戶。
- 從 Function 的子網路對外連線 HTTPS（443）到 `<LUMITURE_STORAGE_ACCOUNT>.blob.core.windows.net` 與 `login.microsoftonline.com`、貴司的 Key Vault（`<vault>.vault.azure.net`），以及供記錄使用的 Azure Monitor（service tag `AzureMonitor`）。
- **部署或更新期間**，需另外開放對外 HTTPS：service tag `AzureCloud`，以及下載程式套件用的 `github.com` 與 `release-assets.githubusercontent.com`。安裝程序在貴司 VNet 內執行；若連線被封鎖，它不會回報失敗，而是一直停住。完成後即可關閉。若不想開放 GitHub，可自行存放套件並傳入 `packageUri`。

**對外流量走 VNet** 需要上述第一項與最後兩項，且 Function 的子網路還必須能連線到匯出 Storage Account 與 Function 自己的 Storage Account（service tag `Storage`）。

Function App 本身保留公開端點，因為 Event Grid 從那裡呼叫它，並以 Function 的金鑰驗證。若加上存取限制，請允許 service tag `AzureEventGrid`：Event Grid 收到 403 不會重試。

無論選擇哪個網路選項，若 Key Vault 啟用防火牆，Function 都必須能連線到它。關閉公開存取的 Key Vault 需有自己的 private endpoint，並將 `privatelink.vaultcore.azure.net` 區域連結到 VNet；範本不會建立這些資源。

匯出要寫入關閉公開存取的 Storage Account，匯出本身需有系統指派身分並具備該帳戶的 Storage Blob Data Contributor，且帳戶需允許受信任的 Microsoft 服務。

### 以命令列部署範本

```bash
az deployment group create -g <資源群組> --template-file deploy/azuredeploy.json --parameters \
  functionAppName=<名稱> exportStorageAccountName=<帳戶> exportContainerName=<container> \
  sourcePrefix=cost/daily-actual-cost/ allowedSubscriptionIds=<由 LumiTure 提供，以逗號分隔> \
  lumitureStorageAccount=<由 LumiTure 提供> lumitureContainer=<由 LumiTure 提供> lumitureTenantId=<由 LumiTure 提供> \
  uploadClientId=<client ID> keyVaultName=<Key Vault> keyVaultSecretName=<secret 名稱>
```

Storage Account 或 Key Vault 在其他資源群組時，請加上 `exportStorageResourceGroup` 或 `keyVaultResourceGroup`。`existingSystemTopicName` 用於傳入既有系統主題的名稱。

若 [Storage 關閉公開存取](#storage-關閉公開存取)，請再加上 `functionSubnetId` 與 `privateEndpointSubnetId`；DNS 區域已存在時，另加 `blobPrivateDnsZoneId`。與表單相同，預設不會替匯出 Storage Account 建立 private endpoint。只有當該帳戶沒有 private endpoint，且 VNet 無法連線到它時，才加上 `createExportPrivateEndpoint=true`。

所有參數的說明在 [`deploy/main.bicep`](deploy/main.bicep)。

## 逐步部署

以個別指令完成類似的設定，不含私有網路。無法使用範本時才需要。以這種方式建立的 Function，更新時也請使用這些指令，不要使用範本：兩者的身分、方案與 Storage Account 不同。

在 Azure Cloud Shell（Bash），或已安裝 `az` 的 **bash** 執行（第 3 步的 `read -rsp` 在 zsh 無法使用）。先替換第一段的值，以及第 3 步的每個 `<...>`。

```bash
RG=<Function 用的資源群組>
LOCATION=<區域，例如 eastasia>
EXPORT_ACCOUNT=<匯出寫入的 Storage Account>
EXPORT_RG=<其資源群組>
EXPORT_CONTAINER=<匯出寫入的 container>
SOURCE_PREFIX=<匯出根資料夾 + 匯出名稱，例如 cost/daily-actual-cost/>
FOCUS_SOURCE_PREFIX=<FOCUS 匯出的對應路徑，例如 cost/daily-focus-cost/；沒有則留空>
FN=<全域唯一的 Function App 名稱>
FN_STORAGE=<Function 主機用的新 Storage Account 名稱>

git clone --branch ea-push-v1.1.0 --depth 1 https://github.com/CloudMile-Product/lumiture-cloud-onboard.git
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
read -rsp "上傳身分的 client secret: " LT_SECRET; echo
[ -n "$LT_SECRET" ] || echo "secret 是空的：請重新執行 read 那一行再繼續"
az functionapp config appsettings set -g $RG -n $FN -o none --settings \
  SOURCE_ACCOUNT=$EXPORT_ACCOUNT SOURCE_CONTAINER=$EXPORT_CONTAINER SOURCE_PREFIX=$SOURCE_PREFIX \
  FOCUS_SOURCE_PREFIX=$FOCUS_SOURCE_PREFIX \
  CUSTOMER_TENANT_ID=<LumiTure 提供> ALLOWED_SUBSCRIPTION_IDS=<LumiTure 提供，逗號分隔> \
  LUMITURE_STORAGE_ACCOUNT=<LumiTure 提供> LUMITURE_CONTAINER=<LumiTure 提供> \
  LUMITURE_AUTH_TENANT_ID=<LumiTure 提供> LUMITURE_AUTH_CLIENT_ID=<上傳身分的用戶端識別碼> \
  LUMITURE_AUTH_CLIENT_SECRET="$LT_SECRET"
unset LT_SECRET

# 4. 部署程式
zip -q /tmp/ea-push.zip function_app.py splitter.py azure_io.py host.json requirements.txt
az functionapp deployment source config-zip -g $RG -n $FN --src /tmp/ea-push.zip --build-remote true
az functionapp function list -g $RG -n $FN --query '[].name' -o tsv   # 應看到 .../on_export_blob

# 5. 匯出 container 內建立檔案時觸發 Function（只處理已完成的匯出，其他一律略過）
az eventgrid system-topic create -g $EXPORT_RG -n $EXPORT_ACCOUNT-topic \
  -l "$(az storage account show -n $EXPORT_ACCOUNT -g $EXPORT_RG --query location -o tsv)" \
  --topic-type Microsoft.Storage.StorageAccounts --source $EXPORT_ID
az eventgrid system-topic event-subscription create -g $EXPORT_RG --system-topic-name $EXPORT_ACCOUNT-topic \
  -n lumiture-ea-push-$FN --endpoint-type azurefunction \
  --endpoint "$(az functionapp show -g $RG -n $FN --query id -o tsv)/functions/on_export_blob" \
  --included-event-types Microsoft.Storage.BlobCreated \
  --subject-begins-with "/blobServices/default/containers/$EXPORT_CONTAINER/blobs/"
```

注意事項：

- 若該 Storage Account 已有 Event Grid system topic（一個帳戶只能有一個），第 5 步請沿用：略過 `system-topic create`，把既有名稱帶入 `event-subscription create`。
- **既有部署要加上 FOCUS：** 部署新版程式、設定 `FOCUS_SOURCE_PREFIX`，並放寬 Event Grid 篩選。舊的篩選只放行 Actual cost 資料夾，FOCUS 事件不會送達，也不會有任何錯誤：
  ```bash
  az eventgrid system-topic event-subscription update -g $EXPORT_RG --system-topic-name $EXPORT_ACCOUNT-topic \
    -n lumiture-ea-push-$FN \
    --subject-begins-with "/blobServices/default/containers/$EXPORT_CONTAINER/blobs/"
  ```
- secret 也可以存放在 Azure Key Vault，並設定 `LUMITURE_AUTH_CLIENT_SECRET=@Microsoft.KeyVault(SecretUri=<secret URI>)`，同時授權 Function 的身分讀取該 secret。
- 執行失敗時（例如 manifest 筆數不符），Event Grid 會以退避方式重試。若要保留重試用盡的事件，請在 event subscription 加上 dead-letter 目的地。
- 若匯出用的 Storage Account 關閉了公開網路存取，Function 需以私有方式連線（VNet integration 搭配 Storage Account 的 private endpoint）。以下指令不包含這項設定，請改用範本，見[Storage 關閉公開存取](#storage-關閉公開存取)。
- 若註冊帳戶涵蓋多個 Entra tenant，請告知 LumiTure。每個訂閱存放在其登錄的 tenant 底下，因此每個 tenant 各部署一個 Function，各自設定該 tenant 的 ID 與訂閱。

## 驗證

下一次匯出執行後（或在匯出上按 **Run now**），先在 Function App 的**環境變數**頁面確認 `LUMITURE_AUTH_CLIENT_SECRET` 的 Key Vault 參考顯示為已解析。若未解析，部署仍會成功，但上傳會失敗，看起來像 secret 錯誤。接著到 Application Insights 查看 Function 記錄中的 `Run summary`：

| 欄位 | 意義 |
|---|---|
| `subscriptions` | 每個訂閱：`published N part(s), M rows`、`already published`，或略過的原因。若依執行紀錄判定不需處理，則是單一文字（`already published` 或 `skipped: a newer run ...`）。 |
| `rows_read` / `manifest_rows` | 分割的匯出兩者必須相等 |
| `rows_not_allowed` | 不在 `ALLOWED_SUBSCRIPTION_IDS` 的訂閱資料列，不傳送 |
| `cost_type` | 這次執行屬於哪個匯出：`daily-actual-cost` 或 `daily-focus-cost`，每個已設定的匯出各有一筆 |
| `rows_without_subscription` | 沒有訂閱 ID 的資料列，不傳送，並以 **error** 等級記錄。建議設定告警。 |
| `subscriptions_absent` | 允許的訂閱中，這次沒有任何資料列的訂閱 |

若完全沒有 `Run summary`，請先執行 `check.sh after`（見[部署](#部署)），再找 `Not a finished run under ...` 的記錄：代表事件有送達，但 `SOURCE_PREFIX` 或 `FOCUS_SOURCE_PREFIX` 與匯出實際寫入的位置不符。若只缺 FOCUS 的 `Run summary`，也沒有上述記錄，請檢查 Event Grid 篩選（見[部署](#部署)中加上 FOCUS 的注意事項）。

再把執行時間告知 LumiTure，由 LumiTure 確認資料已進來。

## 手動或排程執行

`cli.py` 使用相同程式，可用於第一次測試，或改用排程取代 Event Grid。未指定 `--trigger` 時，會處理每個已設定的匯出、**每個月份**最新一次已完成的匯出，因此不會漏掉上個月的最終匯出（Azure 會在次月初重新匯出上個月）。已發布過的匯出直接依紀錄回應，不會下載。它從環境變數讀取與 Function 相同的設定，請在 bash 執行：

```bash
pip install -r requirements.txt
export SOURCE_ACCOUNT=... SOURCE_CONTAINER=... SOURCE_PREFIX=... CUSTOMER_TENANT_ID=... ALLOWED_SUBSCRIPTION_IDS=... \
       LUMITURE_STORAGE_ACCOUNT=... LUMITURE_CONTAINER=... LUMITURE_AUTH_TENANT_ID=... LUMITURE_AUTH_CLIENT_ID=...
# export FOCUS_SOURCE_PREFIX=...   # 有 FOCUS 匯出才設定
read -rsp "Client secret: " LUMITURE_AUTH_CLIENT_SECRET; echo; export LUMITURE_AUTH_CLIENT_SECRET
az login   # 以 az 登入身分讀取來源匯出；寫入 LumiTure 只使用上面的身分
python cli.py                      # 每個匯出、每個月份最新一次已完成的匯出
python cli.py --trigger <manifest.json 或未分割 CSV 的路徑>
```

即使其中一次失敗，其餘匯出仍會處理。只要有任何一次失敗，或某個已設定的匯出還沒有已完成的檔案，結束代碼就不是 0，請讓排程據此發出告警。

只要缺少任何一個 `LUMITURE_AUTH_*` 設定，Function 與 CLI 都會直接報錯，不會改用其他身分。`LUMITURE_AUTH_USE_DEFAULT_CREDENTIAL=true` 會改用貴司自己的 Azure 登入或 managed identity，僅供以貴司自己的 Storage Account 測試；傳送給 LumiTure 時請勿設定。

## 傳送哪些資料

只傳送 `ALLOWED_SUBSCRIPTION_IDS` 內訂閱的資料列，依訂閱拆分，欄位與原匯出相同。沒有訂閱 ID 的資料列不會傳送。

## 限制

- **沒有資料列的訂閱會保留上一份快照。** 若某個允許的訂閱在某次匯出中消失，它先前的本月至今資料會留在 LumiTure，直到之後的匯出再次包含它。`Run summary` 會在 `subscriptions_absent` 列出。
- 非常大的匯出檔是否能在 `host.json` 設定的 10 分鐘內完成，尚未驗證。每次執行都會經過 Function 的暫存磁碟。

## 驗證狀態

2026-12-17 以真實的單一訂閱匯出驗證：

- 兩種匯出格式：分割 + gzip（含 `manifest.json`）與未分割 CSV。
- 筆數與 manifest 相符（218 = 218）；重送不重複發布；較舊的匯出沒有取代較新的。
- LumiTure 的 loader 讀取發布的檔案：筆數相同、欄位符合 schema、費用總和與原始檔相同。
- Event Grid → Function → 發布（managed identity）：manifest 寫入後約 3–10 秒完成發布。同一 container 的 amortized 匯出被略過；舊快照已清除並保留被取代的那一份；執行結束後 lock 已釋放。
- 匯出的資料檔被記錄為 `Not a finished run`；重送已發布的匯出（以及排程模式的 CLI）直接依執行紀錄回應 `already published`，沒有下載匯出檔。
- 客戶專屬身分：service principal 具該 container 的 Storage Blob Data Contributor，存取條件限制在 `<tenant ID>/`。透過 `cli.py` 完成發布、重送與清理；讀取、覆寫、刪除、lease 或列出其他資料夾、列出整個 container、寫入 container 根目錄、寫入 `<tenant ID>-other/`，都被 Azure 拒絕（403）。
- 多租用戶應用程式搭配自己的 secret，以 `az ad sp create --id <app ID>` 加入 storage 端並授予相同角色與條件：允許與拒絕的結果相同，`cli.py` 也以它完成發布。應用程式與 storage 位於同一個 tenant。
- FOCUS（2026-12-28，單一訂閱的匯出）：Event Grid → Function → 發布，manifest 寫入後約 5 秒內完成；396 筆全數發布，內容與來源相同；Actual cost 的快照未受影響。這次測試不包含 LumiTure 端載入 FOCUS 檔案。

範本已在實際訂閱測試：建立、更新與重建，之後推送的匯出資料列皆與來源一致。私有網路選項（匯出 Storage Account 與 Function 自己的 Storage Account 都關閉公開存取）：兩次真實匯出皆成功發布，各 396 筆全數送達。

尚未驗證：

- 關閉公開存取的 Key Vault。
- 真實的多訂閱 EA 註冊帳戶匯出。依訂閱拆分目前只有單元測試涵蓋。
- 由一個 Entra tenant 的身分寫入另一個 tenant 的 storage（上述兩項測試都在同一個 tenant 內進行）。
- 非常大的匯出檔。

## 測試

```bash
pip install -r requirements.txt pytest
python -m pytest -q tests
```
