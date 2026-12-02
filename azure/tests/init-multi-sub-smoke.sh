#!/usr/bin/env bash
# Minimal no-login smoke test for init.sh's sequential multi-subscription loop.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

out=$(PATH="${repo_root}/tests/fixtures:${PATH}" "${repo_root}/init.sh" --dry-run --skip-event-subscription --no-focus \
  --subscription-id 11111111-1111-1111-1111-111111111111 \
  --subscription-ids 22222222-2222-2222-2222-222222222222,33333333-3333-3333-3333-333333333333 \
  2>&1)

for sub in \
  11111111-1111-1111-1111-111111111111 \
  22222222-2222-2222-2222-222222222222 \
  33333333-3333-3333-3333-333333333333; do
  grep -F "${sub}" <<<"${out}" >/dev/null
done
grep -F 'Azure onboarding summary' <<<"${out}" >/dev/null
grep -F 'skipped --no-focus' <<<"${out}" >/dev/null
grep -F 'dry-run / OK' <<<"${out}" >/dev/null

# A customer's own role that shares the kit's name is never updated; the kit uses its per-sub name.
foreign='[{"roleName":"LumiTure FinOps Reader","description":"customer-owned","assignableScopes":["/subscriptions/11111111-1111-1111-1111-111111111111"],"permissions":[{"actions":["*/read"]}]}]'
out=$(AZ_FIXTURE_ROLE_DEFS="${foreign}" PATH="${repo_root}/tests/fixtures:${PATH}" "${repo_root}/init.sh" --dry-run \
  --skip-event-subscription --no-focus --subscription-id 11111111-1111-1111-1111-111111111111 2>&1)
grep -F 'not created by this kit' <<<"${out}" >/dev/null
grep -F '"Name":"LumiTure FinOps Reader (11111111)"' <<<"${out}" >/dev/null
if grep -F 'role definition update' <<<"${out}" >/dev/null; then exit 1; fi
