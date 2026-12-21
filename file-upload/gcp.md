# GCP — export billing + pricing as Avro

Send **two** datasets: the detailed usage cost export and the pricing export, both as Avro. A FOCUS file is not requested for GCP.

## Before you start

- **Detailed usage cost** export to BigQuery is enabled (table `gcp_billing_export_resource_v1_<BILLING_ACCOUNT_ID>`; the billing account ID in the table name uses underscores, not dashes).
- **Pricing** export to BigQuery is enabled (table `cloud_pricing_export`).
- **History.** How much billing history exists depends on the dataset location ([Google](https://docs.cloud.google.com/billing/docs/how-to/export-data-bigquery)). When the export is first enabled, a **multi-region (EU/US)** dataset is backfilled from the start of the *previous month*; a single-region dataset starts **on the day the export was enabled**. An export that has been running for a while already holds the months accumulated since. A new export can take up to five days to finish backfilling, and re-enabling an export does not backfill again, so wait before exporting a month right after enabling it. **Google does not backfill pricing**: there is no pricing data from before the day it was enabled. Tell LumiTure your dataset location and both enable dates before exporting. Enabling either export is Console-only ([Google docs](https://cloud.google.com/billing/docs/how-to/export-data-bigquery-setup)).
- **Permissions** (typically): the account that runs the SQL needs to run BigQuery jobs (`bigquery.jobs.create`) and read the export dataset, and needs `storage.objects.create` and `storage.objects.delete` on a Cloud Storage bucket in the **same location** as the dataset (Google lists both for an export to an existing bucket, for example through `roles/storage.objectAdmin`); [`gcp-export-run.sh`](#for-a-recurring-feed) also needs `storage.objects.list` there. Whichever identity downloads the files or [copies them directly](#send) also needs permission to list and read the objects in that bucket.

## Export to Avro in your own bucket

Run the SQL in the BigQuery console, or with `bq query --use_legacy_sql=false --location=DATASET_LOCATION` (for example `US` or `EU`; `bq` assumes `US` if you leave it out). Replace `PROJECT`, `DATASET`, `BILLING_ACCOUNT_ID`, `YOUR_BUCKET`, and use a **new, empty `RUN_DATE` folder for every run** (for example today's date): an export can leave files from an earlier run in a reused folder, and you would then upload them ([Google](https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/export-statements)). Keep every column (`SELECT *`) and use Avro logical types.

```sql
EXPORT DATA OPTIONS (
  uri = 'gs://YOUR_BUCKET/lumiture/RUN_DATE/billing/billing-*.avro',
  format = 'AVRO',
  use_avro_logical_types = true
) AS
SELECT * FROM `PROJECT.DATASET.gcp_billing_export_resource_v1_BILLING_ACCOUNT_ID`
WHERE usage_start_time >= TIMESTAMP('YYYY-MM-DD')   -- first day to send
  AND usage_start_time <  TIMESTAMP('YYYY-MM-DD')   -- first day NOT to send
ORDER BY export_time, usage_start_time;            -- usually fewer files, not guaranteed
```

The `billing-` and `pricing-` file prefixes keep the two datasets apart: each file goes to its own upload URL, so do not mix them up.

**Scan cost.** The billing table is also day-partitioned by ingestion time (check `timePartitioning` with `bq show`, as for pricing), so the `usage_start_time` filter alone still scans all of it. To scan less, add a `_PARTITIONTIME` predicate that starts at the first day to send and ends about a week after the last day to send (a row lands in the partition of the day it was ingested, which can be later than its usage day), and keep the `usage_start_time` filter.

### How many files you get

BigQuery decides how many files an export is written as; you cannot set the number. It grows with the amount of data, and `ORDER BY` reduces it a lot without bringing it down to one. In a test:

| Export | With `ORDER BY` | Without |
|---|---|---|
| Billing, one day (0.2 GB) | 3 files | 38 files |
| Billing, one month (7.5 GB) | 40 files | 1,076 files |
| Pricing, one day (0.1 GB) | 1 file | 4 files |
| Pricing, one month (2.4 GB) | 19 files | 117 files |

So expect dozens of files for a month even with `ORDER BY`, and no fewer in total if you export day by day. That is too many to handle one upload URL at a time: [send the folder by direct copy](#send). For a very large billing table the sort can fail with a "Resources exceeded" error: then export one day or one week at a time, or drop the `ORDER BY` and accept more files.

### The pricing export is large

The pricing table is day-partitioned and holds a price-list snapshot per day, so it can reach many GB. Check its size: `bq show --format=prettyjson PROJECT:DATASET.cloud_pricing_export` (`numBytes`). Send pricing for the **same dates as billing**: LumiTure matches each day's usage to that day's price list (in a test, sending the same month of both gave every row its list unit price and service category). Filter by partition:

- If `timePartitioning` in that output has **no `field`**, the table is ingestion-time partitioned: filter on `_PARTITIONTIME`. A filter on `export_time` then scans the whole table.
- If it has a `field`, filter on that column instead.

```sql
EXPORT DATA OPTIONS (
  uri = 'gs://YOUR_BUCKET/lumiture/RUN_DATE/pricing/pricing-*.avro',
  format = 'AVRO', use_avro_logical_types = true
) AS
SELECT * FROM `PROJECT.DATASET.cloud_pricing_export`
WHERE _PARTITIONTIME >= TIMESTAMP('YYYY-MM-DD')   -- first day to send; if timePartitioning has a field,
  AND _PARTITIONTIME <  TIMESTAMP('YYYY-MM-DD')   -- first day NOT to send; use that column instead of _PARTITIONTIME
ORDER BY export_time;                             -- fewer files, see above
```

## Send

### By direct copy (recommended)

This is for a one-time import that LumiTure loads by hand. For files that LumiTure loads automatically, use the [run layout](#for-a-recurring-feed) instead. Copy the whole `RUN_DATE` folder from your bucket to the LumiTure bucket, instead of handling dozens of files one by one. Tell LumiTure the email of the identity that will run the copy (a service account, for example). LumiTure lets it create objects at a destination and gives you that destination.

```bash
gsutil -m cp -r gs://YOUR_BUCKET/lumiture/RUN_DATE gs://<destination from LumiTure>/
```

The copy happens inside Cloud Storage, so nothing is downloaded: in a test, 41 files totalling 7.6 GB took 4 seconds. To run it as a service account from your own login, put `-i SERVICE_ACCOUNT_EMAIL` right after `gsutil` (you need the Service Account Token Creator role on that account).

- **Use `gsutil cp`, not `gcloud storage cp`.** This is deliberate, although `gcloud storage` is the newer tool: the identity may create objects but not read them, and `gcloud storage cp` reads the destination first, so it stops with a `storage.objects.get` permission error. Do not replace the command above with it.
- **A folder can be sent once.** The identity cannot overwrite, so sending the same file names again fails with a `storage.objects.delete` permission error. To resend, tell LumiTure first: a new `RUN_DATE` folder has different file names, so LumiTure removes the earlier folder before you send it, or both are loaded and costs are counted twice (see [Sending a month again](README.md#before-you-start)).

This was first tested with the identity and the destination in one project. A grant to a service account from a project outside any organization was then tested as well, and the identity could create objects at the destination but not list, read, overwrite or delete them.

**If `gsutil` is not available**, an identity that may only create objects can still upload through the Cloud Storage JSON API, one file per request, with `ifGenerationMatch=0` so that an existing object is never replaced (a second send of the same name returns HTTP 412):

```bash
curl -sS -X POST -H "Authorization: Bearer $(gcloud auth print-access-token --impersonate-service-account=SERVICE_ACCOUNT_EMAIL)" \
  -H 'Content-Type: application/octet-stream' -T part-000000000000.avro \
  "https://storage.googleapis.com/upload/storage/v1/b/DESTINATION_BUCKET/o?uploadType=media&ifGenerationMatch=0&name=URL_ENCODED_OBJECT_NAME"
```

### One file at a time

Download into a **fresh local folder** (`gcloud storage cp -r gs://YOUR_BUCKET/lumiture/RUN_DATE ./RUN_DATE`), then send each `billing-*.avro` and `pricing-*.avro` file with [`upload.sh`](upload.sh), each to its own URL.

## For a recurring feed

Billing rows can arrive late ([Google](https://docs.cloud.google.com/billing/docs/how-to/export-data-bigquery-tables)), and pricing gains a new snapshot every day. So a recurring feed is cut by **`export_time`**, the time Google appended each row, and not by usage date. A late usage row gets a new, later `export_time`, so the next window picks it up.

Each send is a **run**: the rows whose `export_time` falls in a window `(from, to]`, plus a small manifest that says what the run holds. LumiTure loads a run once its manifest has arrived, and **replaces** that window with the run's rows. Sending the same window again therefore does not count anything twice.

[`gcp-export-run.sh`](gcp-export-run.sh) exports a run into your own bucket and writes its manifest. Run it once for billing and once for pricing, from Cloud Shell or any shell with the Google Cloud SDK:

```bash
./gcp-export-run.sh --kind billing \
  --table PROJECT.DATASET.gcp_billing_export_resource_v1_BILLING_ACCOUNT_ID \
  --billing-account XXXXXX-XXXXXX-XXXXXX --bucket YOUR_BUCKET --location DATASET_LOCATION \
  --from 2026-12-01T00:00:00Z
./gcp-export-run.sh --kind pricing --table PROJECT.DATASET.cloud_pricing_export ...   # same --from
```

It prints the command that sends the run: two copies joined by `&&`, the data files first and then `_manifest.json`, each into the run's folder. **Run it as printed.** LumiTure reads a run as soon as its manifest is there, so the manifest must go last and only if every data file was copied: a manifest that lists a missing file stops loading for that billing account until LumiTure clears it. The command works for an identity that can only create objects at the destination. Do not change it to copy the manifest to a full object name: gsutil would then need to list the destination, and the copy fails.

- **Windows.** Leave `--to` out. The window then ends at the newest `export_time` already in your table, and the script prints that time as the next run's `--from`. Chain runs that way. An overlapping window is safe, because LumiTure replaces the whole window, so starting a run a little before the printed time (for example a day earlier) costs only a re-send. It also picks up any row whose `export_time` falls at or just before that time but that BigQuery had not shown yet when the previous run read the table. If you set `--to` later than the newest row, the script ends the window at the newest row instead.
- **Send runs in order, and send each run once.** LumiTure loads runs in run-id order. The run id is the time the script ran (`YYYYMMDDTHHMMSSZ`), so do not rename the folders. Never send an older run after a newer one that covers the same window: it would replace the newer rows with older ones. An identity that can only create objects cannot overwrite or delete, so if a send fails partway, do not send that run's manifest. Run the script again and send the new run instead.
- **Pricing.** Send pricing for every day you send billing: LumiTure matches each day's usage to that day's price list. Google does not backfill pricing (see [Before you start](#before-you-start)), so days before pricing was enabled have no list prices.
- **Billing account.** The script keeps only the rows of the billing account you name. If you bought through a reseller, export from your own billing account and pass its ID: its rows carry that ID (tested with a reseller subaccount). A reseller's own parent export is different, because its rows carry each subaccount's ID: tell LumiTure before sending one.
- **The first run** sets `--from` to before your oldest row, so that it covers your whole history. If you already sent a one-time import, agree the first `--from` with LumiTure: the one-time export is cut by usage date and this one by `export_time`. If BigQuery reports "Resources exceeded" while sorting, split the history into several runs with `--to`, sent in date order, and leave `--to` off the last one.
- **Impersonation.** `-i SERVICE_ACCOUNT_EMAIL` needs the Service Account Token Creator role on that account. `-m` copies in parallel; it was tested in Cloud Shell. If it stalls on your own machine (seen on one macOS laptop), leave it out.
