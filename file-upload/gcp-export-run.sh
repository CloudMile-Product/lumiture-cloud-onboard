#!/usr/bin/env bash
# Export one GCP billing or pricing run as Avro into your own bucket, with the manifest LumiTure needs.
#
#   ./gcp-export-run.sh --kind billing|pricing --table PROJECT.DATASET.TABLE \
#       --billing-account XXXXXX-XXXXXX-XXXXXX --bucket YOUR_BUCKET --location LOCATION \
#       --from 2026-10-01T00:00:00Z [--to 2026-12-01T00:00:00Z]
#
# Selects the rows whose export_time is in (from, to]. --to defaults to now. Writes the Avro files to
#   gs://YOUR_BUCKET/lumiture/<billing account>/<kind>/<run id>/part-*.avro
# and the manifest next to that folder (not inside it), so you can send it last:
#   gs://YOUR_BUCKET/lumiture/<billing account>/<kind>/<run id>.manifest.json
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

# Normalise both bounds to UTC ISO 8601. The run id is the current UTC time, so a re-export of the
# same window gets a new id; LumiTure replaces that window, it does not count it twice.
read -r from to run_id < <(python3 - "$from" "${to:-}" <<'PY'
import sys
from datetime import datetime, timezone
def parse(s):
    d = datetime.fromisoformat(s.replace('Z', '+00:00'))
    return (d if d.tzinfo else d.replace(tzinfo=timezone.utc)).astimezone(timezone.utc).replace(microsecond=0)
f = parse(sys.argv[1])
t = parse(sys.argv[2]) if sys.argv[2] else datetime.now(timezone.utc).replace(microsecond=0)
if f >= t:
    sys.exit('--from must be before --to')
now = datetime.now(timezone.utc)
print(f.strftime('%Y-%m-%dT%H:%M:%SZ'), t.strftime('%Y-%m-%dT%H:%M:%SZ'), now.strftime('%Y%m%dT%H%M%SZ'))
PY
)

[[ -n "${run_id:-}" ]] || exit 2

project="${table%%.*}"
run_prefix="gs://${bucket}/lumiture/${ba}/${kind}/${run_id}"
manifest_uri="${run_prefix}.manifest.json"
if gsutil ls "${run_prefix}/" >/dev/null 2>&1 || gsutil -q stat "$manifest_uri" 2>/dev/null; then
  echo "${run_prefix} already exists (two runs in the same second). Run it again." >&2
  exit 1
fi

# Ingestion-time partitioned tables (no partition field): prune from one day before --from.
# A table partitioned on a column is scanned in full; the export_time filter still selects the rows.
partition_field="$(bq show --format=json "${table/./:}" | python3 -c 'import json,sys; print((json.load(sys.stdin).get("timePartitioning") or {}).get("field", ""))')"
prune=''
if [[ -z "$partition_field" ]]; then
  prune="AND _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(TIMESTAMP('${from}'), DAY), INTERVAL 1 DAY)"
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
python3 - "$ba" "$kind" "$run_id" "$from" "$to" "$stats" "$files" > /tmp/lumiture-manifest-$$.json <<'PY'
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
gsutil -q cp /tmp/lumiture-manifest-$$.json "$manifest_uri"
rows="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["row_count"])' /tmp/lumiture-manifest-$$.json)"
count="$(printf '%s\n' "$files" | grep -c . )"
rm -f /tmp/lumiture-manifest-$$.json

cat <<EOF

Done: ${rows} rows in ${count} files.
  files:    ${run_prefix}/
  manifest: ${manifest_uri}

Send it with the identity LumiTure granted (data files first, the manifest last):
  gsutil -m -i SERVICE_ACCOUNT_EMAIL cp '${run_prefix}/part-*.avro' gs://LUMITURE_DESTINATION/${ba}/${kind}/${run_id}/
  gsutil -i SERVICE_ACCOUNT_EMAIL cp '${manifest_uri}' gs://LUMITURE_DESTINATION/${ba}/${kind}/${run_id}/_manifest.json
EOF
