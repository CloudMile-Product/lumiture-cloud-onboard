# 檔案上傳 — 無法授權時的備援

> English: [`README.md`](README.md)

> **預覽。** 開始之前，LumiTure 會與貴司確認範圍、檔案清單與上傳方式，請先聯絡您的 LumiTure 窗口。

[`gcp/`](../gcp/)、[`azure/`](../azure/) 的引導流程都需要**授權 LumiTure 讀取帳單資料**。若貴司資安政策不允許授權，改走這條路：**由貴司在自己的身分下匯出帳單檔，再送到 LumiTure**。貴司不需授予 LumiTure 任何存取雲端的權限，LumiTure 也不會讀取貴司的雲端。

適用：**一次性匯入**過去幾個月；若能持續送檔，也可作**定期傳送**。

## 流程

1. 依下方各雲指南，在自己的雲端**匯出**帳單檔。
2. **告知 LumiTure** 要送什麼。各雲分別說明：資料所屬的帳戶（AWS 管理帳戶 ID、Azure 匯出範圍、GCP 帳單帳戶 ID）、月份、每個檔案來自哪一份匯出，以及檔名與大小。
3. **約定傳送方式**。LumiTure 會為每個檔案提供一個上傳網址，或讓貴司自己的身分把檔案直接複製到 LumiTure 的位置（見[如何傳送](#如何傳送)）。一個網址只對應一個檔名且會過期，因此要等檔案清單確定後才能核發。GCP 一個月有數十個檔，請用直接複製。
4. **傳送**檔案：用 [`upload.sh`](upload.sh) 把每個檔案上傳到對應的網址，或用一個複製指令送出整個資料夾。

## 要匯出什麼

| 雲 | 匯出內容 | 格式 | 指南 |
|---|---|---|---|
| AWS | **CUR 2.0** 與 **FOCUS 1.0** 兩份匯出（Data Exports） | Parquet | [`aws.md`](aws.md) |
| Azure | **Cost and usage details (actual)** 與 **FOCUS** 兩份成本匯出（Cost Management）；actual 目前讀得到 MCA 帳戶與 CSP 訂閱，見 [`azure.md`](azure.md) | CSV（可 gzip） | [`azure.md`](azure.md) |
| GCP | **Detailed usage cost** 與 **Pricing** 兩份 BigQuery 匯出（不是 FOCUS 檔） | Avro | [`gcp.md`](gcp.md) |

GCP 請送這兩份 BigQuery 匯出，而不是 FOCUS 檔。用 Avro 而非 CSV，是為了保留 `labels`、`credits`、`project` 等巢狀欄位。資源使用率（rightsizing）資料**不在**這條路徑內；上表的 detailed usage cost 屬於帳單資料，**包含在內**。異常偵測只看最近幾天，所以月結後才上傳的月份不會產生警示。LumiTag 仍可在成本頁面依標籤分組上傳的月份，但值的建議與預覽只涵蓋最近 30 天，所以月結後的月份需要自行輸入值，預覽也會是空的。

## 開始之前

- **權限。** 各指南會列出執行者需要的權限。請及早詢問雲端管理員：建立匯出、bucket 與角色指派通常受到限制。
- **歷史資料。** 各雲能提供多少過去月份不同：新建的 AWS 匯出可能不含更早的月份；Azure 可針對過去月份重跑匯出，入口網站最多 13 個月；GCP 帳單匯出在剛啟用時會回補到上個月初（multi-region dataset），或從啟用當天開始（單一 region），所以已運作一段時間的匯出本來就含有更早的月份；新匯出最多可能要五天才補完，而 GCP pricing 完全不回補。匯出前請先與 LumiTure 確認您能提供什麼。
- **何時可以送某個月。** 雲端匯出在該月結束前會持續修正（Azure、AWS 的檔案是當月累計，GCP 的資料列可能延遲抵達：在一個測試月份中，略少於 0.1% 的資料列晚了 12 天以上才出現）。請在該月已結束、帳單定案後再送。
- **重送某個月。** 要重送前請先告知 LumiTure。同一批檔案原樣重送不會有問題；會出錯的是檔名不同或檔案變少的重送：前一次留下的檔案會和新檔案一起被匯入，費用重複計算，而且不會出現任何錯誤。
- **在哪裡執行。** 腳本需要 `bash` 與 `curl`；[`gcp-export-run.sh`](gcp-export-run.sh) 另需 Google Cloud SDK（`bq`、`gsutil`）與 `python3`，Google Cloud Shell 都已內建。Windows 使用者請用 AWS CloudShell、Azure Cloud Shell 或 Google Cloud Shell。

## 取得上傳腳本

在 AWS CloudShell、Azure Cloud Shell、Google Cloud Shell 或任何 Linux、macOS shell：

```bash
git clone https://github.com/CloudMile-Product/lumiture-cloud-onboard.git && cd lumiture-cloud-onboard/file-upload
```

或只下載腳本並加上執行權限：

```bash
curl -fsSLO https://raw.githubusercontent.com/CloudMile-Product/lumiture-cloud-onboard/main/file-upload/upload.sh && chmod +x upload.sh
```

接著在該資料夾執行 `./upload.sh <檔案>`。

## 如何傳送

細節由 LumiTure 私下提供；本 repo 不公開任何 LumiTure 儲存位置。傳送方式有兩種，適合哪一種取決於一個月有多少個檔：

| 雲 | 一個月的檔案數 | 建議方式 |
|---|---|---|
| AWS | 每份匯出數個 | 兩種皆可 |
| Azure | 每份匯出數個分割檔 | 上傳網址：每檔一個，或整個執行資料夾一個 |
| GCP | 數十個（見 [`gcp.md`](gcp.md#how-many-files-you-get)） | 直接複製 |

1. **上傳網址**：LumiTure 提供已簽名、只允許**上傳**且**會過期**的網址。執行 `./upload.sh <檔案>`，在提示時貼上網址：腳本不接受把網址當作參數，所以網址不會留在 shell 歷史紀錄與 process 列表中。若要寫成腳本，可用管線傳入：`printf '%s' "$URL" | ./upload.sh <檔案>`。網址在過期前等同密碼，請妥善保管。
   - **重複使用與覆寫。** 網址不是一次性的：在過期前可以再次使用。第二次上傳會不會覆寫第一次，取決於雲端與簽名方式：S3 預先簽名的 PUT 網址與具寫入權限的 Azure SAS 網址會覆寫；只有建立權限的 Azure SAS 網址，以及只有 `roles/storage.objectCreator` 的 GCS 簽名網址，會拒絕第二次上傳。
   - **Header。** 若網址簽名時包含 header（例如 `Content-Type`），需把相同的 header 當作額外參數傳給 `upload.sh`。
   - **大小。** 一次上傳就是一個 HTTP PUT，請先告知 LumiTure 檔案大小；非常大的檔案可能需要其他方式。
   - **一個網址送整個資料夾（Azure）。** LumiTure 可以為一個執行資料夾核發一個網址，不必每個分割檔一個：見 [`azure.md`](azure.md#send-a-whole-run-with-one-url)。
2. **以貴司自己的身分直接複製（檔案多，或定期傳送時）**：貴司指定自己雲端裡的一個身分（service account、IAM role），LumiTure 讓它可以**寫入**同一個雲裡的 LumiTure 位置；它讀不到、也列不出那裡的內容。之後用一個指令把匯出資料夾從貴司的 bucket 複製到該位置，不需要下載。GCP 與 AWS 已實測，指令與限制見 [`gcp.md`](gcp.md#send) 與 [`aws.md`](aws.md#send-by-direct-copy)。Azure 要授權給另一個 tenant 的身分較複雜，尚未實測，請改用上面的資料夾網址。

## 檔案

| 檔案 | 用途 |
|---|---|
| [`aws.md`](aws.md)、[`azure.md`](azure.md)、[`gcp.md`](gcp.md) | 如何產生檔案（英文） |
| [`aws-export.example.json`](aws-export.example.json) | 完整的 AWS Data Exports 請求範例：FOCUS 1.0（請先替換 `YOUR_BUCKET`） |
| [`aws-cur2-export.example.json`](aws-cur2-export.example.json) | 同上，CUR 2.0 版（請先替換 `YOUR_BUCKET`） |
| [`upload.sh`](upload.sh) | 把一個檔案上傳到簽名網址。不內嵌任何憑證；網址本身就是憑證 |
| [`gcp-export-run.sh`](gcp-export-run.sh) | 定期傳送 GCP 資料時，匯出一次 billing 或 pricing 並產生 manifest（見 [`gcp.md`](gcp.md#for-a-recurring-feed)，英文） |
