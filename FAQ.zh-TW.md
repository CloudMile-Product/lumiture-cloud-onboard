# LumiTure 常見問答 — 資料、權限與網路

客戶資安、IT 或採購審閱時最常問的問題：LumiTure 讀取哪些資料、需要哪些權限、無法授權時怎麼辦、網路要開通哪些網域，以及串接後看得到多久以前的資料。

---

## Q1. 帳單明細的每一列有哪些欄位？

- 帳號、project、subscription、resource group
- 服務與 SKU
- 資源 ID 與名稱
- 標籤（label、tag）
- 用量數量、單價、金額

## Q2. AI 服務（例如 Azure AI Foundry）看得到什麼？

看得到各模型對應的計價項目，以及 token 數（記錄在用量數量欄位）。**看不到 prompt 與回應內容。**

目前只驗證過 Azure AI Foundry；其他雲的 AI 服務是否同樣帶有 token 數，尚未確認。

## Q3. 做 Rightsizing 建議時，會多讀哪些資料？

這部分需要另外授權（見 Q6），只讀兩類資料：

- **資源資料**：VM 名稱與 ID、所在帳號／project／subscription／resource group、區域、規格（machine type、instance type、VM size）、標籤。Azure 與 AWS 另可讀取運作狀態（運作中或停止）。
- **用量指標**：每台 VM 的 CPU 使用率，以及磁碟與網路的存取次數（ops/s）。

只有數字，不含程式或資料內容。

## Q4. 記憶體使用率一定讀得到嗎？

不一定，要 VM 有提供這個指標：

- **GCP**：只有部分機型會產生記憶體指標，一般 VM 沒有資料。
- **AWS**：需在 VM 上安裝 CloudWatch agent。
- **Azure**：讀取平台提供的「可用記憶體百分比」。

沒有記憶體資料時，規格建議會缺少記憶體這一項依據，不會憑空估算。

## Q5. LumiTure 看不到什麼？

- VM、資料庫、儲存空間裡的內容
- 應用程式資料與客戶資料
- AI 的 prompt 與回應

## Q6. 需要授予哪些權限？是否唯讀？

| 雲 | 權限 | 性質 |
|---|---|---|
| GCP | BigQuery Data Viewer（帳單匯出資料集）、Billing Account Viewer；用量分析另需 Cloud Monitoring Viewer | 皆唯讀 |
| Azure | Cost Management 與 Reader 類角色；用量分析另需自訂角色，動作皆為 `read` | 唯讀 |
| AWS | 帳單匯出所需的少量設定權限，加上讀取 CloudWatch 與 EC2 執行個體資訊 | **含少量寫入，見 Q7** |

各雲端的逐步授權說明見 [`README.zh-TW.md`](README.zh-TW.md)；AWS 另見 [`aws/README.zh-TW.md`](aws/README.zh-TW.md)。

## Q7. AWS 也是完全沒有寫入權限嗎？

不是。AWS 與 GCP、Azure 不同：角色的 policy 包含少量寫入類動作，目的是建立帳單匯出：

- 對匯出用的 S3 bucket：`PutObject`、`CreateBucket`、`PutBucketPolicy`、`PutBucketNotification`
- `bcm-data-exports` 與 `cur` 的建立、修改、刪除匯出設定
- `cloudformation:UpdateStackSet`

這些不讀取或修改您的 VM、資料庫與儲存內容。完整 IAM policy 公開於 [`aws/cloudformation/billing-role.yaml`](aws/cloudformation/billing-role.yaml)，可供貴司資安審閱。

## Q8. 貴司無法授權 IAM 給 LumiTure，怎麼辦？

走檔案上傳：客戶在自己的雲端匯出帳單，再用我們提供的限時上傳網址上傳，或由客戶自己的身分直接複製到 LumiTure 指定的位置，LumiTure 不讀取客戶雲端的任何資料。這條路**只有帳單，沒有用量指標**，因此沒有 Rightsizing。步驟見 [`file-upload/README.zh-TW.md`](file-upload/README.zh-TW.md)。

## Q9. 貴司網路有出站管制，需要開通哪些網域？

連線都是「貴司使用者的瀏覽器 → 外部」，走 HTTPS（443）。LumiTure 不需要連入貴司內網。

| 分類 | 網域 | 用途 |
|---|---|---|
| 必要 | `app.lumiture.ai` | LumiTure 網頁介面 |
| 必要 | `api.lumiture.ai` | 網頁介面呼叫的後端 API |
| 單一登入（擇一） | `login.microsoftonline.com`、`accounts.google.com`、`github.com` | 依使用的登入方式開通；用帳號密碼登入則不需要 |
| 建議 | `storage.googleapis.com` | 部分說明圖片 |
| 建議 | `www.googletagmanager.com`、`www.google-analytics.com` | 網站使用分析，擋掉不影響功能 |
| 串接時 | `portal.azure.com`、`shell.azure.com` | Azure Portal 與 Cloud Shell |
| 串接時 | `console.cloud.google.com`、`shell.cloud.google.com` | GCP Console 與 Cloud Shell |
| 串接時 | `console.aws.amazon.com` | AWS Console 與 CloudShell |
| 串接時 | `github.com` | 查看本專案的腳本與說明 |

串接腳本在雲端的 Cloud Shell 裡執行，腳本本身的連線不經過貴司網路。如果貴司已經能正常使用各雲的 Console 與 Cloud Shell，串接這部分通常不需要另外開通。

通知信（帳號啟用、重設密碼、告警）的寄件者是 `lumiture.ai-noreply@lumiture.ai`，請確認郵件閘道不會攔截。

**Azure 另需留意：** 帳單匯出會存放在貴司訂閱內的 Storage Account，由 LumiTure 從外部讀取。如果貴司的 Azure Policy 禁止 Storage Account 的公開網路存取，請在串接前告訴我們，一起確認做法。

## Q10. 串接後，看得到串接前的資料嗎？

LumiTure 只能匯入貴司雲端帳戶中仍可取得的資料，無法補造雲端沒有提供的歷史。因此能看到多久以前，要看資料類型與雲端：

| 資料 | GCP | AWS | Azure |
|---|---|---|---|
| 帳單（成本） | 首次串接最多讀取最近 3 個月（例：12 月串接，從 9 月 1 日起），範圍內以帳單匯出中實際存在的資料為準（見 Q11） | 串接當月 1 日起 | 串接當月 1 日起 |
| 用量指標（Rightsizing 用） | 最多回讀 93 天 | 最多回讀 63 天 | 最多回讀 93 天 |

用量指標的實際範圍，也會受資源當時是否存在、監控資料是否完整影響。

## Q11. 為什麼 GCP 能看到較早的帳單，AWS、Azure 不行？

- **GCP**：帳單匯出存放在貴司自己的 BigQuery，匯出開啟後的資料都留在那裡，串接時可以直接讀取。至於開啟匯出**之前**的資料：
  - 資料集位置選 **US 或 EU（multi-region）**：Google 首次開啟時會回填**上個月 1 日起**的資料，可能需要最多 5 天完成。
  - 資料集位置選**單一區域**（例如 `asia-east1`）：不會回填，只有開啟當天之後的資料。
  - 資料集位置建立後無法更改。
- **AWS、Azure**：標準串接會在串接時建立新的帳單匯出，而新匯出只包含建立當月起的資料，因此之前的月份不會匯入。
- **用量指標**：三家雲端平常就會保留一段時間的監控資料，所以串接後可以往前讀取。不過 GCP 的 Rightsizing 需要同期間的帳單資料，帳單匯出開始得較晚時，較早的用量可能無法形成完整建議。

## Q12. 串接後，哪些功能要等一段時間才完整？

- **成本趨勢與歷史**：GCP 若已有歷史帳單匯出，完成首次同步後即可看到；AWS、Azure 從串接當月開始累積。
- **月對月比較**：需要至少一個完整的帳單月份，AWS、Azure 要等到串接的下個月才有參考價值。
- **異常偵測**：有近期與歷史成本資料後就會開始運作，但需要約 30 天的歷史，結果才較穩定。
- **Rightsizing**：需要累積足夠天數的用量資料，才會產生建議。

## Q13. 怎麼讓串接後一開始就看到更多資料？

- **GCP：請盡早開啟帳單匯出，資料集位置建議選 US 或 EU（multi-region）。** 正式串接時，會載入最近 3 個月內、仍存在於匯出資料集的資料。
- **GCP：請勿為帳單匯出資料表設定到期時間，也不要刪除歷史匯出資料。** 刪除後 Google 無法回填。
- **AWS、Azure**：目前標準串接不會匯入串接前的月份。如果貴司需要串接前的歷史資料，請在串接前告訴我們，一起評估做法。
