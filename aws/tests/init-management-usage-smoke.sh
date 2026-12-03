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

out=$(PATH="${fixture_path}" AWS_SMOKE_STATE="${state}" AWS_SMOKE_USAGE_ID=usage-id \
  "${repo_root}/init.sh" --with-usage 2>&1)
grep -F 'usage ExternalId unknown (existing StackSet); skipping the management usage stack' <<<"${out}" >/dev/null
if tail -n +1 "${state}/commands" | grep -F 'cloudformation update-stack' >/dev/null; then exit 1; fi

foreign=$(mktemp -d)
if AWS_SMOKE_SCENARIO=foreign-stack run_case "${foreign}" >"${foreign}/out" 2>&1; then exit 1; fi
grep -F "exists but is not LumiTure's hosted monitoring stack" "${foreign}/out" >/dev/null
rm -rf "${foreign}"

collision=$(mktemp -d)
if AWS_SMOKE_SCENARIO=role-collision run_case "${collision}" >"${collision}/out" 2>&1; then exit 1; fi
grep -F 'already exists but is not managed by stack' "${collision}/out" >/dev/null
rm -rf "${collision}"

unknown=$(mktemp -d)
touch "${unknown}/stackset" "${unknown}/instances" "${unknown}/management-stack"
if PATH="${fixture_path}" AWS_SMOKE_STATE="${unknown}" AWS_SMOKE_SCENARIO=unknown-external \
  "${repo_root}/init.sh" --with-usage >"${unknown}/out" 2>&1; then :; else exit 1; fi
grep -F 'usage ExternalId unknown (existing StackSet)' "${unknown}/out" >/dev/null
rm -rf "${unknown}"

noid=$(mktemp -d)
touch "${noid}/stackset" "${noid}/instances"
PATH="${fixture_path}" AWS_SMOKE_STATE="${noid}" "${repo_root}/init.sh" --with-usage >"${noid}/out" 2>&1 || true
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
rm -rf "${dry}"

printf '%s\n' 'AWS management usage smoke: PASS'
