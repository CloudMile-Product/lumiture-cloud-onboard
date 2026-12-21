# File upload — fallback when you cannot grant access

> 繁體中文（IT SOP）：[`README.zh-TW.md`](README.zh-TW.md)

> **Preview.** LumiTure confirms the scope, the file list and the upload method with you before you start. Contact your LumiTure representative first.

The guided flows ([`gcp/`](../gcp/), [`azure/`](../azure/)) need you to **grant LumiTure access** to your billing data. If your security policy does not allow that, use this path instead: **you export the billing files yourself, in your own identity, and send them to LumiTure.** You grant LumiTure no access to your cloud, and LumiTure never reads it.

Use it for a **one-time import** of past months, or, if you can keep sending files, a **recurring feed**.

## How it works

1. **Export** the billing files in your own cloud, following the guide for each cloud below.
2. **Tell LumiTure** what you are sending. For each cloud: the account the data belongs to (AWS payer account ID, Azure export scope, GCP billing account ID), the month, which export each file comes from, and the file names and sizes.
3. **Agree how to send.** LumiTure either sends you one upload URL per file, or lets an identity of yours copy the files straight to a LumiTure location (see [How to send](#how-to-send)). A URL is valid for one file name and expires, so URLs can only be issued once the file list is known. A GCP month is dozens of files: use the direct copy there.
4. **Send** the files: each one to its URL with [`upload.sh`](upload.sh), or the whole folder with one copy command.

## What to export

| Cloud | Export | Format | Guide |
|---|---|---|---|
| AWS | **CUR 2.0** and **FOCUS 1.0** exports (Data Exports) | Parquet | [`aws.md`](aws.md) |
| Azure | **Cost and usage details (actual)** and **FOCUS** cost exports (Cost Management); actual cost is read from MCA billing accounts and CSP subscriptions today, see [`azure.md`](azure.md) | CSV (gzip optional) | [`azure.md`](azure.md) |
| GCP | **Detailed usage cost** and **Pricing** BigQuery exports (not a FOCUS file) | Avro | [`gcp.md`](gcp.md) |

For GCP send the two BigQuery exports, not a FOCUS file. Avro (not CSV) keeps nested columns such as `labels`, `credits` and `project`. Resource utilization (rightsizing) data is **not** part of this path; the detailed usage cost export above is billing data and is included. Anomaly detection looks only at the most recent days, so a month uploaded after it has closed raises no alerts. LumiTag still groups an uploaded month in the cost views, but its value suggestions and preview cover only the last 30 days, so for a closed month you type the values yourself and the preview is empty.

## Before you start

- **Permissions.** Each guide lists what the person running it needs. Ask your cloud administrator early: creating exports, buckets and role assignments is often restricted.
- **History.** How many past months exist depends on the cloud: a new AWS export may not contain earlier months; Azure can re-run an export for up to 13 past months in the portal; when a GCP billing export is first enabled it is backfilled to the start of the previous month (multi-region dataset) or starts on the enable day (single region), so an export that has been running for a while already holds older months (a new one can take up to five days to finish backfilling), and GCP pricing is never backfilled. Check with LumiTure what you can supply before you export.
- **When a month is ready.** Cloud exports restate a month until it closes (Azure and AWS files are month-to-date, GCP rows can arrive late: in one test month just under 0.1% of the rows arrived 12 or more days after their usage day). Send a month once it has closed and your invoice is final.
- **Sending a month again.** Tell LumiTure before you resend anything. Sending the same set of files again is harmless. What goes wrong is a resend with different file names or fewer files: the files left over from the earlier send are loaded together with the new ones, and costs are counted twice without any error.
- **Where to run it.** The scripts need `bash` and `curl`; [`gcp-export-run.sh`](gcp-export-run.sh) also needs the Google Cloud SDK (`bq`, `gsutil`) and `python3`, which Cloud Shell has. On Windows, use AWS CloudShell, Azure Cloud Shell or Google Cloud Shell.

## Get the upload script

In AWS CloudShell, Azure Cloud Shell, Google Cloud Shell or any Linux or macOS shell:

```bash
git clone https://github.com/CloudMile-Product/lumiture-cloud-onboard.git && cd lumiture-cloud-onboard/file-upload
```

or download just the script and make it executable:

```bash
curl -fsSLO https://raw.githubusercontent.com/CloudMile-Product/lumiture-cloud-onboard/main/file-upload/upload.sh && chmod +x upload.sh
```

Then run it as `./upload.sh <file>` from that folder.

## How to send

LumiTure gives you the details privately; nothing about LumiTure's storage is published in this repo. There are two ways to send, and which one fits depends on how many files a month has:

| Cloud | Files in a month | Use |
|---|---|---|
| AWS | a few per export | either way |
| Azure | a few partitions per export | upload URLs: one per file, or one for a whole run folder |
| GCP | dozens (see [`gcp.md`](gcp.md#how-many-files-you-get)) | direct copy |

1. **Upload URL.** LumiTure sends a signed URL that allows an **upload** only and **expires**. Run `./upload.sh <file>` and paste the URL when prompted: the script never takes the URL as an argument, so it stays out of your shell history and the process list. To script it, pipe the URL in: `printf '%s' "$URL" | ./upload.sh <file>`. Treat the URL as a password until it expires.
   - **Reuse and overwrite.** A URL is not single-use: until it expires it can be used again. Whether a second upload overwrites the first depends on the cloud and how the URL was signed: an S3 presigned PUT URL and an Azure SAS URL with write permission overwrite; an Azure create-only SAS URL and a GCS signed URL for an identity that only has `roles/storage.objectCreator` refuse the second upload.
   - **Headers.** A URL signed with headers (for example `Content-Type`) needs the same headers passed to `upload.sh` as extra arguments.
   - **Size.** A single upload is one HTTP PUT, so tell LumiTure the file sizes first; very large files may need another method.
   - **A whole folder with one URL (Azure).** LumiTure can issue one URL for a run folder instead of one per partition: see [`azure.md`](azure.md#send-a-whole-run-with-one-url).
2. **Direct copy with an identity of your own (many files, or a recurring feed).** You name an identity in your cloud (a service account, an IAM role) and LumiTure lets it **write** to a LumiTure location in the **same cloud**; it cannot read or list what is there. You then copy the export folder from your bucket to that location with one command, without downloading anything. This has been tested on GCP and AWS: the commands and their limits are in [`gcp.md`](gcp.md#send) and [`aws.md`](aws.md#send-by-direct-copy). On Azure, a grant to an identity from another tenant is more involved and has not been tested: use the folder URL above.

## Files here

| File | Purpose |
|---|---|
| [`aws.md`](aws.md), [`azure.md`](azure.md), [`gcp.md`](gcp.md) | How to produce the files |
| [`aws-export.example.json`](aws-export.example.json) | A complete AWS Data Exports request to copy: FOCUS 1.0 (replace `YOUR_BUCKET` first) |
| [`aws-cur2-export.example.json`](aws-cur2-export.example.json) | The same for CUR 2.0 (replace `YOUR_BUCKET` first) |
| [`upload.sh`](upload.sh) | Uploads one file to a signed URL. Embeds no credentials; the URL is the credential |
| [`gcp-export-run.sh`](gcp-export-run.sh) | Exports one GCP billing or pricing run, with its manifest, for a recurring feed (see [`gcp.md`](gcp.md#for-a-recurring-feed)) |
