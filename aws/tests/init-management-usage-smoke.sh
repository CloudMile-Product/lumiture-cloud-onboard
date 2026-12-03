#!/usr/bin/env bash
# Offline smoke coverage for the management-account usage role.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture_path="${repo_root}/tests/fixtures:${PATH}"

run_case() {
  local state="$1"
  shift
  PATH="${fixture_path}" AWS_SMOKE_STATE="${state}" AWS_SMOKE_USAGE_ID=usage-id AWS_SMOKE_SCENARIO="${AWS_SMOKE_SCENARIO:-}" \
    "${repo_root}/init.sh" --with-usage --usage-external-id usage-id "$@" 2>&1
}

state=$(mktemp -d)
trap 'rm -rf "${state}"' EXIT
out=$(run_case "${state}")
grep -F 'Management usage stack created' <<<"${out}" >/dev/null
grep -F 'management usage stack is CREATE_COMPLETE' <<<"${out}" >/dev/null
grep -F -- '--template-url https://lumiture-stackset-template.s3.us-east-1.amazonaws.com/member_role_template.yaml' "${state}/commands" >/dev/null
grep -F 'cloudformation create-stack --stack-name LumiTureMemberMonitoring-mgmt' "${state}/commands" | grep -F 'ParameterKey=ExternalId,ParameterValue=usage-id' >/dev/null

wrongid=$(mktemp -d)
if PATH="${fixture_path}" AWS_SMOKE_STATE="${wrongid}" AWS_SMOKE_USAGE_ID=other-id \
  "${repo_root}/init.sh" --with-usage --usage-external-id usage-id >"${wrongid}/out" 2>&1; then exit 1; fi
grep -F 'Management monitoring role ExternalId differs from the usage ExternalId' "${wrongid}/out" >/dev/null
rm -rf "${wrongid}"

rollback=$(mktemp -d)
touch "${rollback}/management-stack"
if AWS_SMOKE_SCENARIO=rollback run_case "${rollback}" >"${rollback}/out" 2>&1; then exit 1; fi
grep -F 'is ROLLBACK_COMPLETE and cannot be updated' "${rollback}/out" >/dev/null
rm -rf "${rollback}"

# Re-run without the ID: the existing kit stack keeps its own ExternalId.
out=$(PATH="${fixture_path}" AWS_SMOKE_STATE="${state}" AWS_SMOKE_USAGE_ID=usage-id \
  "${repo_root}/init.sh" --with-usage 2>&1)
grep -F 'Management usage stack already matches (idempotent)' <<<"${out}" >/dev/null
grep -F 'cloudformation update-stack' "${state}/commands" | grep -F 'ParameterKey=ExternalId,UsePreviousValue=true' >/dev/null
if grep -F 'NOT checked or created' <<<"${out}" >/dev/null; then exit 1; fi

# Discover-only and dry-run with the stack present must not crash or write.
: > "${state}/commands"
out=$(PATH="${fixture_path}" AWS_SMOKE_STATE="${state}" "${repo_root}/init.sh" --with-usage --discover-only 2>&1)
grep -F 'Management usage stack LumiTureMemberMonitoring-mgmt: CREATE_COMPLETE (discovery only; unchanged)' <<<"${out}" >/dev/null
if grep -E ' (create|update|put|attach|activate|delete)-' "${state}/commands" >/dev/null; then exit 1; fi
: > "${state}/commands"
out=$(run_case "${state}" --dry-run)
grep -F 'DRY-RUN: aws cloudformation update-stack --stack-name LumiTureMemberMonitoring-mgmt' <<<"${out}" >/dev/null
if grep -E ' (create|update|put|attach|activate|delete)-' "${state}/commands" >/dev/null; then exit 1; fi

# An explicit ID that differs from the live role trust is refused.
conflict=$(mktemp -d); cp -R "${state}/." "${conflict}/"; : > "${conflict}/commands"
if PATH="${fixture_path}" AWS_SMOKE_STATE="${conflict}" AWS_SMOKE_USAGE_ID=usage-id \
  "${repo_root}/init.sh" --with-usage --usage-external-id typo-id >"${conflict}/out" 2>&1; then exit 1; fi
grep -F 'already trusts LumiTure with a different usage ExternalId' "${conflict}/out" >/dev/null
if grep -F 'update-stack' "${conflict}/commands" >/dev/null; then exit 1; fi
rm -rf "${conflict}"

# A live trust with no ExternalId fails even when the expected ID is unknown.
noeid=$(mktemp -d); cp -R "${state}/." "${noeid}/"
if PATH="${fixture_path}" AWS_SMOKE_STATE="${noeid}" AWS_SMOKE_SCENARIO=no-eid \
  "${repo_root}/init.sh" --with-usage >"${noeid}/out" 2>&1; then exit 1; fi
grep -F 'trusts LumiTure without an ExternalId condition' "${noeid}/out" >/dev/null
rm -rf "${noeid}"

# Hosted template changed: the kit stack is refreshed, and update keeps existing tags.
drift=$(mktemp -d); cp -R "${state}/." "${drift}/"; : > "${drift}/commands"
out=$(AWS_SMOKE_SCENARIO=drift run_case "${drift}")
grep -F 'refreshing it from the hosted copy' <<<"${out}" >/dev/null
grep -F 'Management usage stack updated' <<<"${out}" >/dev/null
grep -F 'cloudformation update-stack --stack-name LumiTureMemberMonitoring-mgmt' "${drift}/commands" >/dev/null
if grep -F 'update-stack' "${drift}/commands" | grep -F -- '--tags' >/dev/null; then exit 1; fi
rm -rf "${drift}"

foreign=$(mktemp -d)
if AWS_SMOKE_SCENARIO=foreign-stack run_case "${foreign}" >"${foreign}/out" 2>&1; then exit 1; fi
grep -F "exists but is not LumiTure's hosted monitoring stack" "${foreign}/out" >/dev/null
rm -rf "${foreign}"

collision=$(mktemp -d)
if AWS_SMOKE_SCENARIO=role-collision run_case "${collision}" >"${collision}/out" 2>&1; then exit 1; fi
grep -F 'but is not managed by stack' "${collision}/out" >/dev/null
rm -rf "${collision}"

unknown=$(mktemp -d)
touch "${unknown}/stackset" "${unknown}/instances" "${unknown}/management-stack"
if PATH="${fixture_path}" AWS_SMOKE_STATE="${unknown}" AWS_SMOKE_SCENARIO=unknown-external \
  "${repo_root}/init.sh" --with-usage >"${unknown}/out" 2>&1; then :; else exit 1; fi
grep -F 'Management usage stack already matches (idempotent)' "${unknown}/out" >/dev/null
grep -F 'ExternalId,UsePreviousValue=true' "${unknown}/commands" >/dev/null
rm -rf "${unknown}"

noid=$(mktemp -d)
touch "${noid}/stackset" "${noid}/instances"
if PATH="${fixture_path}" AWS_SMOKE_STATE="${noid}" "${repo_root}/init.sh" --with-usage >"${noid}/out" 2>&1; then :; else exit 1; fi
grep -F 'usage ExternalId unknown (existing StackSet); skipping the management usage stack' "${noid}/out" >/dev/null
grep -F 'Management-account usage role NOT checked or created' "${noid}/out" >/dev/null
if grep -F 'cloudformation create-stack ' "${noid}/commands" >/dev/null; then exit 1; fi
rm -rf "${noid}"

standalone=$(mktemp -d)
PATH="${fixture_path}" AWS_SMOKE_STATE="${standalone}" AWS_SMOKE_SCENARIO=standalone "${repo_root}/init.sh" --with-usage --usage-external-id usage-id >"${standalone}/out" 2>&1 || true
if grep -F 'cloudformation create-stack ' "${standalone}/commands" 2>/dev/null; then exit 1; fi
grep -F 'standalone account → skipping usage' "${standalone}/out" >/dev/null
rm -rf "${standalone}"

manual=$(mktemp -d)
AWS_SMOKE_SCENARIO=manual-role run_case "${manual}" >"${manual}/out"
grep -F 'trusts LumiTure with the usage ExternalId — keeping it' "${manual}/out" >/dev/null
grep -F 'management monitoring role carries the usage ExternalId' "${manual}/out" >/dev/null
if grep -F 'cloudformation create-stack ' "${manual}/commands" >/dev/null; then exit 1; fi
rm -rf "${manual}"

optout=$(mktemp -d)
out=$(run_case "${optout}" --no-management-usage-role)
if grep -F 'cloudformation create-stack ' "${optout}/commands" >/dev/null; then exit 1; fi
rm -rf "${optout}"

dry=$(mktemp -d)
out=$(PATH="${fixture_path}" AWS_SMOKE_STATE="${dry}" "${repo_root}/init.sh" --with-usage --dry-run 2>&1)
grep -F 'DRY-RUN: aws cloudformation create-stack --stack-name LumiTureMemberMonitoring-mgmt' <<<"${out}" >/dev/null
[[ ! -e "${dry}/management-stack" ]]
if grep -E ' (create|update|put|attach|activate|delete)-' "${dry}/commands" >/dev/null 2>&1; then exit 1; fi
rm -rf "${dry}"

printf '%s\n' 'AWS management usage smoke: PASS'
