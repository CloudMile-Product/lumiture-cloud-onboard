#!/usr/bin/env bash
# Export one GCP billing or pricing run as Avro into your own bucket, with the manifest LumiTure needs.
#
#   ./gcp-export-run.sh --kind billing|pricing --table PROJECT.DATASET.TABLE \
#       --billing-account XXXXXX-XXXXXX-XXXXXX --bucket YOUR_BUCKET --location LOCATION \
#       --from 2026-10-01T00:00:00Z [--to 2026-12-01T00:00:00Z]
#
# Selects the rows whose export_time is in (from, to]. Without --to, the window ends at the newest
# export_time already in the table, so it never closes over rows Google has not written yet; use that
# value as the next run's --from. Writes the run to
#   gs://YOUR_BUCKET/lumiture/<billing account>/<kind>/<run id>/part-*.avro and _manifest.json
# Needs bq and gsutil (Google Cloud SDK) and python3. Run it once per kind.
set -euo pipefail

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

kind='' table='' ba='' bucket='' location='' from='' to=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --kind) kind="$2"; shift 2 ;;
    --table) table="$2"; shift 2 ;;
    --billing-account) ba="$2"; shift 2 ;;
    --bucket) bucket="${2#gs://}"; bucket="${bucket%/}"; shift 2 ;;
    --location) location="$2"; shift 2 ;;
    --from) from="$2"; shift 2 ;;
    --to) to="$2"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done
[[ -n "$kind" && -n "$table" && -n "$ba" && -n "$bucket" && -n "$location" && -n "$from" ]] || usage
[[ "$kind" == billing || "$kind" == pricing ]] || { echo "--kind must be billing or pricing" >&2; exit 2; }
ba="$(printf '%s' "$ba" | tr '[:lower:]' '[:upper:]')"
[[ "$ba" =~ ^[0-9A-F]{6}-[0-9A-F]{6}-[0-9A-F]{6}$ ]] || { echo "--billing-account must look like XXXXXX-XXXXXX-XXXXXX" >&2; exit 2; }

# Bounds are UTC ISO 8601; a time without an offset is read as UTC. The run id is the current UTC
# time, so a re-export of the same window gets a new id: LumiTure replaces the window, it does not
# count it twice.
utc() {
  python3 - "$1" <<'PY'
import sys
from datetime import datetime, timezone
d = datetime.fromisoformat(sys.argv[1].strip().replace(' UTC', '').replace('Z', '+00:00').replace(' ', 'T'))
d = d if d.tzinfo else d.replace(tzinfo=timezone.utc)
print(d.astimezone(timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.%fZ'))
PY
}
from="$(utc "$from")"
run_id="$(date -u +%Y%m%dT%H%M%SZ)"
project="${table%%.*}"

# Ingestion-time partitioned tables (no partition field): prune from one day before --from. Rows
# still in the streaming buffer have no partition yet, so they are kept explicitly.
# A table partitioned on a column is scanned in full; the export_time filter still selects the rows.
partition_field="$(bq show --format=json "${table/./:}" | python3 -c 'import json,sys; print((json.load(sys.stdin).get("timePartitioning") or {}).get("field", ""))')"
prune=''
if [[ -z "$partition_field" ]]; then
  prune="AND (_PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(TIMESTAMP('${from}'), DAY), INTERVAL 1 DAY) OR _PARTITIONTIME IS NULL)"
fi

if [[ -z "$to" ]]; then
  to="$(bq query --project_id="$project" --location="$location" --use_legacy_sql=false --format=csv --quiet "
SELECT FORMAT_TIMESTAMP('%Y-%m-%dT%H:%M:%E6SZ', MAX(export_time)) FROM \`${table}\`
WHERE billing_account_id = '${ba}' AND export_time > TIMESTAMP('${from}') ${prune}" | tail -n 1 | tr -d '"')"
  [[ -n "$to" ]] || { echo "No rows with export_time after ${from} yet: nothing to send." >&2; exit 1; }
else
  to="$(utc "$to")"
fi
[[ "$from" < "$to" ]] || { echo "--from must be before --to" >&2; exit 2; }

run_prefix="gs://${bucket}/lumiture/${ba}/${kind}/${run_id}"
if gsutil ls "${run_prefix}/" >/dev/null 2>&1; then
  echo "${run_prefix} already exists (two runs in the same second). Run it again." >&2
  exit 1
fi

job_id="lumiture_export_${kind}_${run_id}_$RANDOM"
echo "Exporting ${kind} rows with export_time in (${from}, ${to}] from ${table} ..."
bq query --project_id="$project" --location="$location" --use_legacy_sql=false --job_id="$job_id" --quiet "
EXPORT DATA OPTIONS (uri = '${run_prefix}/part-*.avro', format = 'AVRO', use_avro_logical_types = true) AS
SELECT * FROM \`${table}\`
WHERE billing_account_id = '${ba}'
  AND export_time > TIMESTAMP('${from}') AND export_time <= TIMESTAMP('${to}')
  ${prune}
ORDER BY export_time" >/dev/null

# Row and file counts come from the export job itself, so the manifest matches what was written.
stats="$(bq show --format=json --project_id="$project" --location="$location" -j "$job_id")"
files="$(gsutil ls "${run_prefix}/" | sed 's#.*/##' | grep -E '^part-.*\.avro$' || true)"
manifest="$(mktemp)"
trap 'rm -f "$manifest"' EXIT
python3 - "$ba" "$kind" "$run_id" "$from" "$to" "$stats" "$files" > "$manifest" <<'PY'
import json, sys
ba, kind, run_id, frm, to, stats, files = sys.argv[1:]
export = json.loads(stats)['statistics']['query'].get('exportDataStatistics', {})
names = [f for f in files.split('\n') if f]
rows = int(export.get('rowCount', -1))
if rows < 0 or int(export.get('fileCount', -1)) != len(names):
    sys.exit(f'export statistics {export} do not match the {len(names)} files listed')
if rows == 0:
    sys.exit('no rows in this window: nothing to send (check the window and the billing account)')
print(json.dumps({'billing_account_id': ba, 'kind': kind, 'run_id': run_id,
                  'export_time_from': frm, 'export_time_to': to,
                  'row_count': rows, 'files': names}, indent=2))
PY
gsutil -q cp "$manifest" "${run_prefix}/_manifest.json"
rows="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["row_count"])' "$manifest")"
count="$(printf '%s\n' "$files" | grep -c . )"

cat <<EOF

Done: ${rows} rows in ${count} files, export_time (${from}, ${to}].
  run: ${run_prefix}/
  next run: --from ${to}

Send it with the identity LumiTure granted, data files first and the manifest last:
  gsutil -m -i SERVICE_ACCOUNT_EMAIL cp '${run_prefix}/part-*.avro' gs://LUMITURE_DESTINATION/${ba}/${kind}/${run_id}/
  gsutil -i SERVICE_ACCOUNT_EMAIL cp '${run_prefix}/_manifest.json' gs://LUMITURE_DESTINATION/${ba}/${kind}/${run_id}/
EOF
