#!/usr/bin/env bash
# Export one GCP billing or pricing run as Avro into your own bucket, with the manifest LumiTure needs.
#
#   ./gcp-export-run.sh --kind billing|pricing --table PROJECT.DATASET.TABLE \
#       --billing-account XXXXXX-XXXXXX-XXXXXX --bucket YOUR_BUCKET --location LOCATION \
#       --from 2026-10-01T00:00:00Z [--to 2026-12-01T00:00:00Z]
#
# Selects the rows whose export_time is in (from, to]. The window ends at the newest export_time
# already in the table (an earlier --to ends it sooner); use the printed value as the next run's
# --from. Writes the run to
#   gs://YOUR_BUCKET/lumiture/<billing account>/<kind>/<run id>/part-*.avro and _manifest.json
# Needs bq and gsutil (Google Cloud SDK) and python3. Run it once per kind.
set -euo pipefail

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }
die() { echo "$*" >&2; exit 1; }

# bq prints its errors on stdout: keep its output, and show it if the command fails.
bqrun() {
  local out
  if ! out="$(bq "$@" 2>&1)"; then
    printf '%s\n' "$out" >&2
    die "bq failed (see above)."
  fi
  printf '%s\n' "$out"
}

kind='' table='' ba='' bucket='' location='' from='' to=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage 0 ;;
    --kind|--table|--billing-account|--bucket|--location|--from|--to)
      [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value"
      case "$1" in
        --kind) kind="$2" ;;
        --table) table="$2" ;;
        --billing-account) ba="$2" ;;
        --bucket) bucket="${2#gs://}"; bucket="${bucket%/}" ;;
        --location) location="$2" ;;
        --from) from="$2" ;;
        --to) to="$2" ;;
      esac
      shift 2 ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done
[[ -n "$kind" && -n "$table" && -n "$ba" && -n "$bucket" && -n "$location" && -n "$from" ]] || usage
[[ "$kind" == billing || "$kind" == pricing ]] || die "--kind must be billing or pricing"
[[ "$table" =~ ^[^.]+\.[^.]+\.[^.]+$ ]] || die "--table must be PROJECT.DATASET.TABLE"
ba="$(printf '%s' "$ba" | tr '[:lower:]' '[:upper:]')"
[[ "$ba" =~ ^[0-9A-F]{6}-[0-9A-F]{6}-[0-9A-F]{6}$ ]] || die "--billing-account must look like XXXXXX-XXXXXX-XXXXXX"

# Bounds are UTC ISO 8601; a time without an offset is read as UTC. The run id is the current UTC
# time, so a re-export of the same window gets a new id: LumiTure replaces the window, it does not
# count it twice.
utc() {
  python3 - "$1" <<'PY' || die "Cannot read '$1' as a time: use 2026-12-01T00:00:00Z"
import re, sys
from datetime import datetime, timezone
s = sys.argv[1].strip()
s = re.sub(r'\s*UTC$', '', s, flags=re.I)
s = re.sub(r'[zZ]$', '+00:00', s).replace(' ', 'T')
m = re.match(r'^(.*T\d\d:\d\d:\d\d)\.(\d+)(.*)$', s)  # Python < 3.11 wants 3 or 6 digits
if m:
    s = f'{m[1]}.{(m[2] + "000000")[:6]}{m[3]}'
s = re.sub(r'([+-]\d\d)(\d\d)$', r'\1:\2', s)
d = datetime.fromisoformat(s)
d = d if d.tzinfo else d.replace(tzinfo=timezone.utc)
print(d.astimezone(timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.%fZ'))
PY
}
from="$(utc "$from")"
[[ -z "$to" ]] || to="$(utc "$to")"
run_id="$(date -u +%Y%m%dT%H%M%SZ)"
project="${table%%.*}"

# Check the table, and prune partitions only on an ingestion-time partitioned table (one with a
# partition setting but no partition column), from one day before --from. Rows still in the streaming
# buffer have no partition yet, so they are kept. Other tables are scanned in full.
meta="$(bqrun show --format=json "${table/./:}")"
read -r partitioning columns < <(printf '%s' "$meta" | python3 -c '
import json, sys
t = json.load(sys.stdin)
p = t.get("timePartitioning")
kind = "column" if p and p.get("field") else ("ingestion" if p else "none")
print(kind, ",".join(f["name"] for f in t.get("schema", {}).get("fields", [])))')
if [[ "$kind" == billing && ",$columns," != *",resource,"* ]]; then
  die "${table} has no resource column: export the detailed usage cost table (gcp_billing_export_resource_v1_...)"
fi
prune=''
if [[ "$partitioning" == ingestion ]]; then
  prune="AND (_PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(TIMESTAMP('${from}'), DAY), INTERVAL 1 DAY) OR _PARTITIONTIME IS NULL)"
fi

# The window never ends after the newest export_time in the table, so the next run starts exactly
# where this one stops.
newest="$(bqrun query --project_id="$project" --location="$location" --use_legacy_sql=false --format=csv --quiet "
SELECT FORMAT_TIMESTAMP('%Y-%m-%dT%H:%M:%E6SZ', MAX(export_time)) FROM \`${table}\`
WHERE billing_account_id = '${ba}' AND export_time > TIMESTAMP('${from}') ${prune}" | tail -n 1 | tr -d '"')"
[[ -n "$newest" ]] || die "No rows with export_time after ${from} yet: nothing to send."
if [[ -z "$to" ]]; then
  to="$newest"
elif [[ "$newest" < "$to" ]]; then
  echo "--to ${to} is after the newest row; the window ends at ${newest} instead." >&2
  to="$newest"
fi
[[ "$from" < "$to" ]] || die "--from must be before --to"

run_prefix="gs://${bucket}/lumiture/${ba}/${kind}/${run_id}"
if listing="$(gsutil ls "${run_prefix}/" 2>&1)"; then
  die "${run_prefix} already exists (two runs in the same second). Run it again."
elif [[ "$listing" != *"matched no objects"* ]]; then
  printf '%s\n' "$listing" >&2
  die "Cannot list gs://${bucket}: the account running this needs storage.objects.list on it."
fi

job_id="lumiture_export_${kind}_${run_id}_$RANDOM"
echo "Exporting ${kind} rows with export_time in (${from}, ${to}] from ${table} ..."
bqrun query --project_id="$project" --location="$location" --use_legacy_sql=false --job_id="$job_id" --quiet "
EXPORT DATA OPTIONS (uri = '${run_prefix}/part-*.avro', format = 'AVRO', use_avro_logical_types = true) AS
SELECT * FROM \`${table}\`
WHERE billing_account_id = '${ba}'
  AND export_time > TIMESTAMP('${from}') AND export_time <= TIMESTAMP('${to}')
  ${prune}
ORDER BY export_time" >/dev/null

# Row and file counts come from the export job itself, so the manifest matches what was written.
stats="$(bqrun show --format=json --project_id="$project" --location="$location" -j "$job_id")"
files="$(gsutil ls "${run_prefix}/")" || die "Cannot list ${run_prefix}/ after the export."
files="$(printf '%s\n' "$files" | sed 's#.*/##' | grep -E '^part-.*\.avro$' || true)"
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
dest="gs://LUMITURE_DESTINATION/${ba}/${kind}/${run_id}/"

cat <<EOF

Done: ${rows} rows in ${count} files, export_time (${from}, ${to}].
  run: ${run_prefix}/
  next run: --from ${to}

Send it with the identity LumiTure granted. It is one command: the manifest goes only if every
data file was copied.
  gsutil -m -i SERVICE_ACCOUNT_EMAIL cp '${run_prefix}/part-*.avro' ${dest} && gsutil -i SERVICE_ACCOUNT_EMAIL cp '${run_prefix}/_manifest.json' ${dest}
EOF
