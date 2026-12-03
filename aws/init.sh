#!/usr/bin/env bash
# LumiTure AWS Onboarding — automated billing-data integration
#
# Automates the customer-side setup for the AWS billing integration:
#   1. Confirm this is the Organization MANAGEMENT (or a standalone) account
#   2. Check bcm-data-exports quota headroom (LumiTure creates 1 CUR + 1 FOCUS export)
#   3. Create the customer-managed IAM policy LumiTure requires (exact document)
#   4. Create the cross-account IAM role trusting LumiTure (+ ExternalId), attach the policy
#   5. (Optional, --with-usage) Deploy monitoring roles to member and management accounts
#   6. Collect form values
#   7. (Optional) Submit to LumiTure
#
# Unlike the GCP/Azure flows, the customer does NOT provision the data pipeline:
# LumiTure's backend assumes the role created here and creates the S3 buckets +
# billing exports itself. That is why the policy below is not purely read-only —
# it allows S3 writes, but ONLY on the two dedicated lumiture-<account>-cur/-focus
# buckets, plus billing-export management. Nothing touches your workloads.
#
# Usage:
#   init.sh [options]
#
# Optional (everything defaults for production):
#   --role-name         <name>   IAM role to create (default: LumiTureIntegrationRole)
#   --policy-name       <name>   IAM policy to create (default: LumiTureIntegrationPolicy).
#                                Must start with "LumiTure" — the script owns this policy's document and versions.
#   --external-id       <id>     ExternalId for the role trust. Default: reuse the one
#                                already on the role (re-runs), else fetch from the
#                                LumiTure API (with --lumiture-jwt), else generate locally.
#   --with-usage                 ALSO deploy the CloudFormation StackSet that creates a
#                                read-only monitoring role in EVERY member account
#                                (rightsizing/usage data). Off by default: it flips on
#                                org-wide StackSets trusted access — larger blast radius
#                                than the billing role. Requires an AWS Organization.
#   --stackset-name     <name>   default: LumiTureAccountMemberMonitoringSet-<account-id>
#                                (LumiTure requires StackSet names to be unique across
#                                customers; an existing un-suffixed StackSet is reused)
#   --member-role-name  <name>   default: LumiTureAccountMemberMonitoringRole
#   --management-usage-stack-name <name>
#                                default: LumiTureMemberMonitoring-mgmt. Normal stack
#                                for EC2 in the management account.
#   --no-management-usage-role   do not create the management-account monitoring role
#   --usage-external-id <id>     ExternalId for the member roles (SEPARATE from the
#                                billing one). Default: generated locally. When the
#                                StackSet already exists, pass the value it was created
#                                with to submit usage LumiTure hasn't registered yet.
#   --ou-ids            <id,..>  StackSet deployment targets (default: the org root —
#                                every account). Comma-separated OU ids to narrow.
#   --lumiture-api      <https://api.lumiture.ai>   for auto-submit; omit to skip submit
#   --lumiture-jwt      <token>  provide to auto-submit; omit to finish in the wizard
#   --discover-only     run discovery + report only; no create, no submit
#   --dry-run           print commands without executing
#   --verbose           set -x
#   --help              print this and exit

set -euo pipefail

# -----------------------------------------------------------------------------
# Constants — LumiTure's AWS account each customer's role trusts. The account ID
# is public by design (also shown in the in-product wizard), analogous to the
# GCP service-account email and the Azure multi-tenant App ID. NOT a secret.
# -----------------------------------------------------------------------------

readonly LUMITURE_AWS_ACCOUNT_ID="536697256548"
readonly LUMITURE_PRINCIPAL_ARN="arn:aws:iam::${LUMITURE_AWS_ACCOUNT_ID}:root"
readonly LUMITURE_API_PROD="https://api.lumiture.ai"
readonly LUMITURE_WIZARD_URL="https://app.lumiture.ai/authorization/billing-integration/aws"
readonly LUMITURE_USAGE_WIZARD_URL="https://app.lumiture.ai/authorization/usage-integration/aws"
# The StackSet template is validated server-side against THIS hosted copy
# (byte-compared) — always deploy by URL, never from a local file.
readonly STACKSET_TEMPLATE_URL="https://lumiture-stackset-template.s3.us-east-1.amazonaws.com/member_role_template.yaml"
readonly DEFAULT_MANAGEMENT_USAGE_STACK_NAME="LumiTureMemberMonitoring-mgmt"
readonly MANAGEMENT_USAGE_TAG_KEY="LumiTureManaged"
readonly MANAGEMENT_USAGE_TAG_VALUE="usage-monitoring-role"
readonly MANAGEMENT_USAGE_TEMPLATE_TAG_KEY="LumiTureTemplateUrl"
# Billing exports, their buckets and the StackSets API all live in us-east-1
# (IAM / STS / Organizations are global). Pinned; the CloudShell region doesn't matter.
readonly AWS_REGION="us-east-1"
# LumiTure creates 1 CUR + 1 FOCUS export in this account; AWS caps them at 5 / 2.
readonly CUR_LIMIT=5
readonly FOCUS_LIMIT=2

# Non-fatal failures accumulate here; the final Phase 5 self-check reports them and
# exits non-zero, so a partially-broken onboarding never masquerades as complete.
FAILURES=()
fail() { FAILURES+=("$1"); err "$1"; }

# -----------------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------------

c_red='\033[0;31m'; c_grn='\033[0;32m'; c_ylw='\033[0;33m'; c_blu='\033[0;34m'; c_off='\033[0m'
log()  { printf "%b %s\n" "${c_blu}[lumiture]${c_off}" "$*" >&2; }
ok()   { printf "%b %s\n" "${c_grn}[ ok ]${c_off}"     "$*" >&2; }
warn() { printf "%b %s\n" "${c_ylw}[warn]${c_off}"     "$*" >&2; }
err()  { printf "%b %s\n" "${c_red}[err ]${c_off}"     "$*" >&2; }
die()  { err "$*"; exit 1; }

# -----------------------------------------------------------------------------
# Args
# -----------------------------------------------------------------------------

ROLE_NAME="LumiTureIntegrationRole"
POLICY_NAME="LumiTureIntegrationPolicy"
EXTERNAL_ID=""
EXTERNAL_ID_EXPLICIT=0
WITH_USAGE=0
STACKSET_NAME=""
readonly LEGACY_STACKSET_NAME="LumiTureAccountMemberMonitoringSet"
MEMBER_ROLE_NAME="LumiTureAccountMemberMonitoringRole"
MANAGEMENT_USAGE_STACK_NAME="${DEFAULT_MANAGEMENT_USAGE_STACK_NAME}"
MANAGEMENT_USAGE_ROLE=1
USAGE_EXTERNAL_ID=""
USAGE_EXTERNAL_ID_EXPLICIT=0
OU_IDS=""
LUMITURE_API=""
LUMITURE_JWT=""
DISCOVER_ONLY=0
DRY_RUN=0
VERBOSE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --role-name|--policy-name|--external-id|--stackset-name|--member-role-name|--management-usage-stack-name|--usage-external-id|--ou-ids|--lumiture-api|--lumiture-jwt)
      [[ $# -ge 2 ]] || die "Option $1 requires a value"
      case "$1" in
        --role-name) ROLE_NAME="$2" ;;
        --policy-name) POLICY_NAME="$2" ;;
        --external-id) EXTERNAL_ID="$2"; EXTERNAL_ID_EXPLICIT=1 ;;
        --stackset-name) STACKSET_NAME="$2" ;;
        --member-role-name) MEMBER_ROLE_NAME="$2" ;;
        --management-usage-stack-name) MANAGEMENT_USAGE_STACK_NAME="$2" ;;
        --usage-external-id) USAGE_EXTERNAL_ID="$2"; USAGE_EXTERNAL_ID_EXPLICIT=1 ;;
        --ou-ids) OU_IDS="$2" ;;
        --lumiture-api) LUMITURE_API="$2" ;;
        --lumiture-jwt) LUMITURE_JWT="$2" ;;
      esac
      shift 2 ;;
    --with-usage) WITH_USAGE=1; shift ;;
    --no-management-usage-role) MANAGEMENT_USAGE_ROLE=0; shift ;;
    --discover-only) DISCOVER_ONLY=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --verbose) VERBOSE=1; shift ;;
    --help|-h) sed -n '2,/^$/p' "$0"; exit 0 ;;
    *) die "Unknown option: $1 — try --help" ;;
  esac
done

# Defaults target LumiTure production; override with --lumiture-api if needed.
[[ -n "${LUMITURE_API}" ]] || LUMITURE_API="${LUMITURE_API_PROD}"

# Names are validated to the IAM/CloudFormation charset so they can be interpolated safely.
# Only the policy keeps a LumiTure prefix: the kit rewrites its document and prunes its versions.
[[ "${ROLE_NAME}" =~ ^[A-Za-z0-9_+=,.@-]{1,64}$ ]] \
  || die "--role-name must be a valid IAM role name (letters, digits, _+=,.@-; max 64)"
[[ "${POLICY_NAME}" =~ ^LumiTure[A-Za-z0-9_+=,.@-]{0,55}$ ]] \
  || die "--policy-name must start with LumiTure (this script rewrites and prunes that policy's versions)"
[[ -z "${STACKSET_NAME}" || "${STACKSET_NAME}" =~ ^[A-Za-z][A-Za-z0-9-]{0,127}$ ]] \
  || die "--stackset-name must be a valid StackSet name (letters, digits, hyphens; max 128)"
[[ "${MEMBER_ROLE_NAME}" =~ ^[A-Za-z0-9_+=,.@-]{1,64}$ ]] \
  || die "--member-role-name must be a valid IAM role name (letters, digits, _+=,.@-; max 64)"
[[ "${MANAGEMENT_USAGE_STACK_NAME}" =~ ^[A-Za-z][A-Za-z0-9-]{0,127}$ ]] \
  || die "--management-usage-stack-name must be a valid CloudFormation stack name (letters, digits, hyphens; max 128)"
[[ -z "${OU_IDS}" || "${OU_IDS}" =~ ^ou-[a-z0-9]{4,32}-[a-z0-9]{8,32}(,ou-[a-z0-9]{4,32}-[a-z0-9]{8,32})*$ ]] \
  || die "--ou-ids must be comma-separated AWS OU IDs"
[[ "${LUMITURE_API}" =~ ^https://([A-Za-z0-9-]+\.)*lumiture\.ai(:[0-9]+)?(/[^\?#]*)?$ ]] \
  || die "--lumiture-api must be an HTTPS LumiTure.ai endpoint"
if [[ "${VERBOSE}" -eq 1 && -n "${LUMITURE_JWT}" ]]; then
  warn "--verbose is disabled while a LumiTure JWT is present to keep the token out of shell tracing"
elif [[ "${VERBOSE}" -eq 1 ]]; then
  set -x
fi

# -----------------------------------------------------------------------------
# Run helper — respects --dry-run
# -----------------------------------------------------------------------------

run() {
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "DRY-RUN: $*"
  else
    "$@"
  fi
}

# Trim leading/trailing whitespace of a whole (possibly multi-line) string —
# mirrors the server-side .strip() used to compare the StackSet template body.
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

# 12-char alphanumeric, the same shape LumiTure's own generator produces.
# (dd a fixed block first so tr/cut never die on SIGPIPE under pipefail.)
gen_external_id() { dd if=/dev/urandom bs=256 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-12; }

# -----------------------------------------------------------------------------
# The IAM policy LumiTure validates — EXACT-MATCH CONTRACT
#
# LumiTure's permission check compares this document to the live policy with
# strict equality, not a superset check. Every action, the statement order, and
# even "Resource" being a string ("*") vs a one-element list (["*"]) must match
# what the backend expects. Do not "clean up" the inconsistencies below — they
# mirror the server-side document verbatim.
# -----------------------------------------------------------------------------

expected_policy_json() {
  cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetBucketLocation",
        "s3:ListBucket",
        "s3:GetObject",
        "s3:CreateBucket",
        "s3:PutBucketPolicy",
        "s3:PutBucketNotification",
        "s3:GetBucketNotification"
      ],
      "Resource": [
        "arn:aws:s3:::lumiture-${ACCOUNT_ID}-cur",
        "arn:aws:s3:::lumiture-${ACCOUNT_ID}-focus"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "bcm-data-exports:CreateExport",
        "bcm-data-exports:ListExports",
        "bcm-data-exports:GetExport",
        "bcm-data-exports:DeleteExport",
        "bcm-data-exports:UpdateExport",
        "cur:PutReportDefinition",
        "cur:DeleteReportDefinition",
        "cur:ModifyReportDefinition",
        "cur:DescribeReportDefinitions"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "organizations:ListAccounts",
        "iam:ListAttachedRolePolicies",
        "iam:GetPolicy",
        "iam:GetPolicyVersion",
        "iam:ListAccountAliases",
        "account:GetAccountInformation"
      ],
      "Resource": ["*"]
    },
    {
      "Effect": "Allow",
      "Action": [
        "cloudformation:DescribeStackInstance",
        "cloudformation:DescribeStackSet",
        "cloudformation:DescribeStacks",
        "cloudformation:ListStackInstances",
        "cloudformation:ListStackSets",
        "cloudformation:ListStacks",
        "cloudformation:UpdateStackSet",
        "cloudwatch:Describe*",
        "cloudwatch:Get*",
        "cloudwatch:List*",
        "ec2:DescribeInstances",
        "ec2:DescribeInstanceStatus"
      ],
      "Resource": "*"
    }
  ]
}
EOF
}

trust_policy_json() {
  jq -n --arg principal "${LUMITURE_PRINCIPAL_ARN}" --arg external_id "${EXTERNAL_ID}" \
    '{Version: "2012-10-17", Statement: [{Effect: "Allow", Principal: {AWS: $principal}, Action: "sts:AssumeRole", Condition: {StringEquals: {"sts:ExternalId": $external_id}}}]}'
}

# Returns 0 when the live default policy version equals the expected document.
# jq -S sorts object keys (equality ignores key order, like the server check)
# but preserves list order and string-vs-list shape (which the server check
# is sensitive to).
policy_doc_matches() {
  local vid live
  vid=$(aws iam get-policy --policy-arn "${POLICY_ARN}" --query Policy.DefaultVersionId --output text 2>/dev/null) || return 1
  live=$(aws iam get-policy-version --policy-arn "${POLICY_ARN}" --version-id "${vid}" \
           --query PolicyVersion.Document --output json 2>/dev/null) || return 1
  [[ "$(jq -S . <<<"${live}")" == "$(expected_policy_json | jq -S .)" ]]
}

# -----------------------------------------------------------------------------
# Pre-flight checks
# -----------------------------------------------------------------------------

preflight() {
  log "Pre-flight checks…"

  command -v aws >/dev/null || die "AWS CLI not found — AWS CloudShell has it preinstalled"
  command -v jq >/dev/null || die "jq not found — install via 'brew install jq' / 'apt install jq'"
  aws --version 2>&1 | grep -q '^aws-cli/2' \
    || die "AWS CLI v2 required (v1 lacks the bcm-data-exports commands) — AWS CloudShell has v2"
  ok "Required tools installed (aws v2, jq)"

  local ident_json
  ident_json=$(aws sts get-caller-identity --output json 2>/dev/null) \
    || die "No AWS credentials — run this in AWS CloudShell, or configure the CLI first"
  ACCOUNT_ID=$(jq -r '.Account' <<<"${ident_json}")
  ok "Active AWS identity: $(jq -r '.Arn' <<<"${ident_json}") (account ${ACCOUNT_ID})"

  [[ "${ACCOUNT_ID}" =~ ^[0-9]{12}$ ]] || die "Could not resolve a 12-digit account id"
  [[ "${ACCOUNT_ID}" != "${LUMITURE_AWS_ACCOUNT_ID}" ]] \
    || die "Refusing to onboard LumiTure's own AWS account (${LUMITURE_AWS_ACCOUNT_ID})"

  # ARNs are deterministic — usable even before the resources exist (dry-run, discover).
  ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE_NAME}"
  POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"
}

# -----------------------------------------------------------------------------
# Phase 0 — Management-account gate
#
# Onboarding a MEMBER account as if it were the management account has
# historically destroyed billing data (the member's export displaced the
# management account's). LumiTure's backend also rejects it — refuse early,
# with a clear message. Standalone (no Organization) accounts are fine.
# Sets global: IS_ORG
# -----------------------------------------------------------------------------

check_management_account() {
  log "Phase 0 — Confirming this is the Organization management account…"
  local org_out
  if org_out=$(aws organizations describe-organization --output json 2>&1); then
    local mgmt
    mgmt=$(jq -r '.Organization.MasterAccountId' <<<"${org_out}")
    if [[ "${mgmt}" != "${ACCOUNT_ID}" ]]; then
      err "This is a MEMBER account of an AWS Organization (management account: ${mgmt})."
      err "Billing data for the whole Organization lives in the management (payer) account."
      die "Re-run this script from account ${mgmt} — onboarding a member account is refused."
    fi
    IS_ORG=1
    ok "Management account confirmed (org $(jq -r '.Organization.Id' <<<"${org_out}"))"
  elif grep -q 'AWSOrganizationsNotInUseException' <<<"${org_out}"; then
    IS_ORG=0
    warn "No AWS Organization — standalone account. Billing onboarding works; the usage StackSet does not apply."
  elif grep -q 'AccessDeniedException' <<<"${org_out}"; then
    # Only member accounts get AccessDenied on describe-organization when the
    # caller is an admin; management-account admins can always call it.
    err "organizations:DescribeOrganization was denied. If you are an admin, this usually"
    err "means you are in a MEMBER account (member accounts cannot read org details)."
    die "Run this from the Organization management (payer) account."
  else
    die "Could not determine the account's Organization role: ${org_out}"
  fi
}

# -----------------------------------------------------------------------------
# Phase 0.5 — Export quota headroom
#
# LumiTure will create 1 CUR 2.0 export + 1 FOCUS export in this account (it
# provisions them itself after assuming the role). AWS caps an account at
# 5 CUR / 2 FOCUS exports — if the account is already at the cap, LumiTure's
# permission check fails later with a quota error. Check now, loudly.
# -----------------------------------------------------------------------------

check_export_quota() {
  log "Phase 0.5 — Checking bcm-data-exports quota headroom (LumiTure adds 1 CUR + 1 FOCUS)…"
  local arns arn cur_count=0 focus_count=0 lumiture_count=0
  # AWS CLI v2 auto-paginates list calls — no manual NextToken loop needed.
  if ! arns=$(aws bcm-data-exports list-exports --region "${AWS_REGION}" \
                --query 'Exports[].ExportArn' --output json 2>&1); then
    warn "Could not list existing exports (${arns})"
    warn "  Skipping the quota check — LumiTure's own permission check will still enforce it."
    return 0
  fi

  while IFS= read -r arn; do
    local export_json name table
    export_json=$(aws bcm-data-exports get-export --export-arn "${arn}" --region "${AWS_REGION}" \
      --query 'Export.{Name:Name,Table:DataQuery.TableConfigurations | keys(@) | [0]}' --output json 2>/dev/null || true)
    name=$(jq -r '.Name // empty' <<<"${export_json}" 2>/dev/null || true)
    case "${name}" in
      lumiture_focus_report|lumiture_cost_and_usage_report)
        lumiture_count=$((lumiture_count + 1))
        continue
        ;;
    esac
    table=$(jq -r '.Table // empty' <<<"${export_json}" 2>/dev/null || true)
    case "${table}" in
      COST_AND_USAGE_REPORT) cur_count=$((cur_count + 1)) ;;
      FOCUS_1_0_AWS) focus_count=$((focus_count + 1)) ;;
    esac
  done < <(jq -r '.[]' <<<"${arns}")

  log "  Existing non-LumiTure exports: ${cur_count}/${CUR_LIMIT} CUR, ${focus_count}/${FOCUS_LIMIT} FOCUS (excluding ${lumiture_count} LumiTure-named export(s))"
  [[ "${cur_count}" -lt "${CUR_LIMIT}" ]] \
    || die "This account already has ${cur_count} CUR exports (AWS cap ${CUR_LIMIT}) — delete one or onboarding will fail at LumiTure's quota check."
  [[ "${focus_count}" -lt "${FOCUS_LIMIT}" ]] \
    || die "This account already has ${focus_count} FOCUS exports (AWS cap ${FOCUS_LIMIT}) — delete one or onboarding will fail at LumiTure's quota check."
  [[ "${cur_count}" -eq $((CUR_LIMIT - 1)) ]] && warn "  Only 1 CUR export slot left — LumiTure's export will take the last one."
  [[ "${focus_count}" -eq $((FOCUS_LIMIT - 1)) ]] && warn "  Only 1 FOCUS export slot left — LumiTure's export will take the last one."
  ok "Quota headroom confirmed"
}

# -----------------------------------------------------------------------------
# Phase 1 — External ID
# Precedence: --external-id > the value already on an existing role's trust
# (re-run safety — the previously submitted value stays valid) > fetch from the
# LumiTure API (JWT) > generate locally. Any 12-char alphanumeric works; the
# value only becomes binding when it is submitted with the form.
# -----------------------------------------------------------------------------

resolve_external_id() {
  log "Phase 1 — Resolving the ExternalId for the role trust…"

  if [[ "${EXTERNAL_ID_EXPLICIT}" -eq 1 ]]; then
    ok "Using the ExternalId passed via --external-id"
    return 0
  fi

  # Scan every trust statement for the one naming LumiTure's principal — the
  # LumiTure statement isn't guaranteed to be Statement[0] on a pre-existing
  # role. Reuse only an unambiguous (single distinct) ExternalId.
  local existing
  existing=$(aws iam get-role --role-name "${ROLE_NAME}" \
      --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null \
    | jq -r --arg p "${LUMITURE_PRINCIPAL_ARN}" \
        '[.Statement[]? | select((.Principal.AWS // empty) == $p)
          | .Condition.StringEquals."sts:ExternalId" // empty | select(. != "")]
         | unique | if length == 1 then .[0] else "" end' 2>/dev/null || true)
  if [[ -n "${existing}" ]]; then
    EXTERNAL_ID="${existing}"
    ok "Reusing the ExternalId already on role ${ROLE_NAME} (re-run detected; the value you may have already submitted stays valid)"
    return 0
  fi

  if [[ -n "${LUMITURE_JWT}" ]]; then
    EXTERNAL_ID=$(curl -fsS --max-time 30 -H "Authorization: Bearer ${LUMITURE_JWT}" \
      "${LUMITURE_API}/platforms/aws/authorization/external-id/" \
      | jq -r '.data.external_id // .data.externalId // .external_id // empty' 2>/dev/null || true)
    if [[ -n "${EXTERNAL_ID}" ]]; then
      ok "Fetched a fresh ExternalId from the LumiTure API"
      return 0
    fi
    warn "Could not fetch an ExternalId from the API — generating one locally instead."
  fi

  EXTERNAL_ID=$(gen_external_id)
  ok "Generated ExternalId locally (same 12-char shape the wizard produces)"
}

# -----------------------------------------------------------------------------
# Phase 2 — Customer-managed policy (exact document, idempotent)
# -----------------------------------------------------------------------------

ensure_policy() {
  log "Phase 2 — Ensuring IAM policy ${POLICY_NAME} matches LumiTure's expected document…"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    run aws iam create-policy --policy-name "${POLICY_NAME}" --policy-document "$(expected_policy_json)"
    return 0
  fi

  local out
  if out=$(aws iam create-policy --policy-name "${POLICY_NAME}" \
             --description "LumiTure FinOps integration — billing-export management, restricted to the dedicated lumiture-* buckets" \
             --policy-document "$(expected_policy_json)" --output json 2>&1); then
    ok "Policy created: ${POLICY_ARN}"
    return 0
  fi

  grep -q 'EntityAlreadyExists' <<<"${out}" || die "Policy create failed: ${out}"

  log "  Policy ${POLICY_NAME} already exists — comparing its document…"
  if policy_doc_matches; then
    ok "Existing policy already matches the expected document (idempotent)"
    return 0
  fi

  warn "  Existing LumiTure policy differs from the expected document — updating (new default version)…"
  # Managed policies hold at most 5 versions; prune the oldest non-default first.
  local nver
  nver=$(aws iam list-policy-versions --policy-arn "${POLICY_ARN}" --query 'length(Versions)' --output text)
  if [[ "${nver}" -ge 5 ]]; then
    # Pick the oldest by CreateDate explicitly — the API doesn't promise the
    # list's ordering, and deleting the wrong version would drop a rollback point.
    local oldest
    oldest=$(aws iam list-policy-versions --policy-arn "${POLICY_ARN}" --output json \
      | jq -r '[.Versions[] | select(.IsDefaultVersion | not)] | sort_by(.CreateDate) | first.VersionId')
    log "  At the 5-version cap — deleting oldest non-default version ${oldest}"
    run aws iam delete-policy-version --policy-arn "${POLICY_ARN}" --version-id "${oldest}"
  fi
  run aws iam create-policy-version --policy-arn "${POLICY_ARN}" \
    --policy-document "$(expected_policy_json)" --set-as-default --output json >/dev/null
  ok "Policy updated to the expected document"
}

# -----------------------------------------------------------------------------
# Phase 3 — Cross-account role
# -----------------------------------------------------------------------------

ensure_role() {
  log "Phase 3 — Ensuring role ${ROLE_NAME} trusts LumiTure (${LUMITURE_PRINCIPAL_ARN}) with the ExternalId…"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    run aws iam create-role --role-name "${ROLE_NAME}" --assume-role-policy-document "$(trust_policy_json)"
    run aws iam attach-role-policy --role-name "${ROLE_NAME}" --policy-arn "${POLICY_ARN}"
    return 0
  fi

  local out
  if out=$(aws iam create-role --role-name "${ROLE_NAME}" \
             --description "Cross-account role assumed by LumiTure (FinOps billing integration)" \
             --assume-role-policy-document "$(trust_policy_json)" --output json 2>&1); then
    ok "Role created: ${ROLE_ARN}"
  elif grep -q 'EntityAlreadyExists' <<<"${out}"; then
    # Re-run: refresh the trust only when it differs from what we resolved.
    local live_trust
    live_trust=$(aws iam get-role --role-name "${ROLE_NAME}" \
                   --query 'Role.AssumeRolePolicyDocument' --output json)
    if [[ "$(jq -S . <<<"${live_trust}")" == "$(trust_policy_json | jq -S .)" ]]; then
      ok "Role exists with the expected trust policy (idempotent)"
    else
      if [[ "${EXTERNAL_ID_EXPLICIT}" -eq 1 ]]; then
        fail "Role ${ROLE_NAME} already trusts LumiTure with a different ExternalId; refusing to replace it (a prior submission would stop working). Re-run without --external-id to keep the existing one."
        return 0
      fi
      warn "  Trust policy differs from the expected shape — rewriting it (ExternalId preserved: ${EXTERNAL_ID})."
      run aws iam update-assume-role-policy --role-name "${ROLE_NAME}" \
        --policy-document "$(trust_policy_json)"
      ok "Trust policy updated"
    fi
  else
    die "Role create failed: ${out}"
  fi

  # attach-role-policy is a no-op success when already attached.
  run aws iam attach-role-policy --role-name "${ROLE_NAME}" --policy-arn "${POLICY_ARN}"
  ok "Policy attached to role"
}

# -----------------------------------------------------------------------------
# Phase 3.5 — Usage monitoring StackSet (opt-in: --with-usage)
#
# Deploys LumiTure's HOSTED member-role template as a SERVICE_MANAGED StackSet:
# every targeted member account gets a read-only monitoring role (CloudWatch +
# EC2 describe) trusting LumiTure with the usage ExternalId. LumiTure validates
# the deployed template byte-for-byte against its hosted copy, so this always
# deploys by --template-url. Side effect to know about: enabling StackSets
# trusted access for the whole Organization (one-time, org-wide).
# Sets global: USAGE_DEPLOYED
# -----------------------------------------------------------------------------

# Prints "<total> <current>" for the StackSet's instances. Counted with jq over
# the merged JSON so CLI auto-pagination can't split the number across pages.
# The backend marks a StackSet CONNECTED (and collects usage) only when EVERY
# instance's Status is CURRENT.
count_stack_instances() {
  aws cloudformation list-stack-instances --stack-set-name "${STACKSET_NAME}" \
    --region "${AWS_REGION}" --output json 2>/dev/null \
    | jq -r '[.Summaries | length, (map(select(.Status == "CURRENT")) | length)] | @tsv' \
    || printf '0\t0\n'
}

# Default StackSet name: reuse an un-suffixed StackSet from an earlier run,
# otherwise suffix the account id (LumiTure rejects a name any customer has used).
resolve_stackset_name() {
  [[ -z "${STACKSET_NAME}" ]] || return 0
  local out
  if out=$(aws cloudformation describe-stack-set --stack-set-name "${LEGACY_STACKSET_NAME}" \
             --region "${AWS_REGION}" --output json 2>&1); then
    STACKSET_NAME="${LEGACY_STACKSET_NAME}"
    log "  Found existing StackSet ${STACKSET_NAME} from an earlier run — reusing that name."
  elif grep -q 'StackSetNotFoundException' <<<"${out}"; then
    STACKSET_NAME="${LEGACY_STACKSET_NAME}-${ACCOUNT_ID}"
  else
    # Guessing here could create a second StackSet that collides on the member role name.
    die "Could not check for an existing StackSet ${LEGACY_STACKSET_NAME}: ${out}"
  fi
}

# An existing StackSet is touched only if it is LumiTure's: service-managed, our
# principal, our member role. Anything else may be the customer's own StackSet.
verify_stackset_ownership() {
  local ss model p_role p_arn
  ss=$(aws cloudformation describe-stack-set --stack-set-name "${STACKSET_NAME}" \
         --region "${AWS_REGION}" --output json 2>&1) \
    || { fail "Could not read existing StackSet ${STACKSET_NAME}: ${ss}"; return 1; }
  model=$(jq -r '.StackSet.PermissionModel // empty' <<<"${ss}")
  p_role=$(jq -r '[.StackSet.Parameters[]? | select(.ParameterKey=="RoleName").ParameterValue] | first // empty' <<<"${ss}")
  p_arn=$(jq -r '[.StackSet.Parameters[]? | select(.ParameterKey=="ThirdPartyPrincipalArn").ParameterValue] | first // empty' <<<"${ss}")
  if [[ "${model}" != "SERVICE_MANAGED" || "${p_role}" != "${MEMBER_ROLE_NAME}" || "${p_arn}" != "${LUMITURE_PRINCIPAL_ARN}" ]]; then
    fail "StackSet ${STACKSET_NAME} exists but is not LumiTure's (model=${model:-?}, RoleName=${p_role:-?}, principal=${p_arn:-?}) — refusing to touch it. Pass a different --stackset-name."
    return 1
  fi
  ok "  Existing StackSet is LumiTure's (service-managed, LumiTure principal, role ${MEMBER_ROLE_NAME})"
}

# Compares the StackSet's live template with LumiTure's hosted copy the way the
# server does: live body stripped, hosted bytes as-is (held in files, since
# command substitution would drop the hosted copy's trailing newlines).
# Sets TEMPLATE_STATE to match | differs | live_unreadable | hosted_unreachable.
compare_stackset_template() {
  local live tmp
  live=$(aws cloudformation describe-stack-set --stack-set-name "${STACKSET_NAME}" \
           --region "${AWS_REGION}" --output json 2>/dev/null | jq -r '.StackSet.TemplateBody // empty') || live=""
  if [[ -z "${live}" ]]; then TEMPLATE_STATE=live_unreadable; return 0; fi
  tmp=$(mktemp -d)
  if ! curl -fsS --max-time 30 -o "${tmp}/hosted" "${STACKSET_TEMPLATE_URL}" 2>/dev/null; then
    rm -rf "${tmp}"; TEMPLATE_STATE=hosted_unreachable; return 0
  fi
  printf '%s' "$(trim "${live}")" > "${tmp}/live"
  if cmp -s "${tmp}/live" "${tmp}/hosted"; then TEMPLATE_STATE=match; else TEMPLATE_STATE=differs; fi
  rm -rf "${tmp}"
}

# Polls a StackSet operation for up to 15 minutes; returns 0 only on SUCCEEDED.
wait_stackset_operation() {
  local op_id="$1" status="RUNNING" i
  for i in $(seq 1 30); do
    status=$(aws cloudformation describe-stack-set-operation --stack-set-name "${STACKSET_NAME}" \
      --operation-id "${op_id}" --region "${AWS_REGION}" \
      --query 'StackSetOperation.Status' --output text 2>/dev/null || echo "UNKNOWN")
    case "${status}" in
      SUCCEEDED) return 0 ;;
      FAILED|STOPPED) fail "StackSet operation ${op_id} ended ${status} — check the CloudFormation console."; return 1 ;;
    esac
    log "  operation ${status} (${i}/30)…"
    sleep 30
  done
  # A non-terminal operation must never lead to a usage submit.
  fail "StackSet operation still ${status} after 15min — usage will NOT be auto-submitted. Watch it finish in the CloudFormation console, then re-run."
  return 1
}

# An existing StackSet deployed before LumiTure last changed its hosted template
# fails the server's byte-compare on submit. Update it in place; UsePreviousValue
# keeps the NoEcho ExternalId, so an already-connected integration keeps working.
refresh_stackset_template() {
  compare_stackset_template
  case "${TEMPLATE_STATE}" in
    match) ok "  StackSet template matches LumiTure's hosted copy"; return 0 ;;
    live_unreadable) fail "Could not read StackSet ${STACKSET_NAME}'s template — not updating it; re-run."; return 1 ;;
    hosted_unreachable) fail "Could not fetch LumiTure's hosted template (${STACKSET_TEMPLATE_URL}) — the StackSet can't be verified, so usage won't be submitted; re-run."; return 1 ;;
  esac
  log "  StackSet template is older than LumiTure's hosted copy — updating every instance (parameters kept)…"
  local op_id
  op_id=$(aws cloudformation update-stack-set \
    --stack-set-name "${STACKSET_NAME}" \
    --template-url "${STACKSET_TEMPLATE_URL}" \
    --capabilities CAPABILITY_NAMED_IAM \
    --region "${AWS_REGION}" \
    --parameters \
      ParameterKey=RoleName,UsePreviousValue=true \
      ParameterKey=ThirdPartyPrincipalArn,UsePreviousValue=true \
      ParameterKey=ExternalId,UsePreviousValue=true \
    --operation-preferences FailureTolerancePercentage=50 \
    --query OperationId --output text 2>&1) || {
      if grep -q 'OperationInProgressException' <<<"${op_id}"; then
        fail "Another operation is running on StackSet ${STACKSET_NAME} — wait for it to finish in the CloudFormation console, then re-run."
      else
        fail "update-stack-set failed: ${op_id}"
      fi
      return 1
    }
  wait_stackset_operation "${op_id}" || return 1
  ok "  StackSet updated to LumiTure's current template"
}

deploy_usage_stackset() {
  USAGE_DEPLOYED=0
  [[ "${WITH_USAGE}" -eq 1 ]] || return 0
  if [[ "${IS_ORG}" -eq 0 ]]; then
    warn "Phase 3.5 — --with-usage needs an AWS Organization; standalone account → skipping usage."
    return 0
  fi

  resolve_stackset_name
  [[ -n "${USAGE_EXTERNAL_ID}" ]] || USAGE_EXTERNAL_ID=$(gen_external_id)

  log "Phase 3.5 — Checking CloudFormation StackSets trusted access for the Organization…"
  local access
  access=$(aws cloudformation describe-organizations-access --region "${AWS_REGION}" \
             --query Status --output text 2>/dev/null || echo "UNKNOWN")
  if [[ "${access}" != "ENABLED" ]]; then
    log "  Trusted access is ${access} — activating (org-wide, one-time)…"
    run aws cloudformation activate-organizations-access --region "${AWS_REGION}"
    local i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
      [[ "${DRY_RUN}" -eq 1 ]] && break
      access=$(aws cloudformation describe-organizations-access --region "${AWS_REGION}" \
                 --query Status --output text 2>/dev/null || echo "UNKNOWN")
      [[ "${access}" == "ENABLED" ]] && break
      log "  waiting for trusted access to activate (${i}/12)…"
      sleep 10
    done
    [[ "${access}" == "ENABLED" || "${DRY_RUN}" -eq 1 ]] \
      || { fail "StackSets trusted access did not reach ENABLED — the usage StackSet cannot deploy."; return 0; }
  fi
  ok "StackSets trusted access ENABLED"

  log "Phase 3.5 — Creating StackSet ${STACKSET_NAME} from LumiTure's hosted template…"
  local out
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    if [[ "${USAGE_EXTERNAL_ID_EXPLICIT}" -eq 0 ]] && aws cloudformation describe-stack-set \
         --stack-set-name "${STACKSET_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
      USAGE_EXTERNAL_ID=""
      log "DRY-RUN: StackSet ${STACKSET_NAME} exists — a real run would reuse it and emit no usage values"
    fi
    run aws cloudformation create-stack-set --stack-set-name "${STACKSET_NAME}" --template-url "${STACKSET_TEMPLATE_URL}"
  elif out=$(aws cloudformation create-stack-set \
        --stack-set-name "${STACKSET_NAME}" \
        --template-url "${STACKSET_TEMPLATE_URL}" \
        --permission-model SERVICE_MANAGED \
        --auto-deployment Enabled=true,RetainStacksOnAccountRemoval=true \
        --capabilities CAPABILITY_NAMED_IAM \
        --region "${AWS_REGION}" \
        --parameters \
          ParameterKey=RoleName,ParameterValue="${MEMBER_ROLE_NAME}" \
          ParameterKey=ThirdPartyPrincipalArn,ParameterValue="${LUMITURE_PRINCIPAL_ARN}" \
          ParameterKey=ExternalId,ParameterValue="${USAGE_EXTERNAL_ID}" \
        --output json 2>&1); then
    ok "StackSet created"
  elif grep -q 'NameAlreadyExistsException' <<<"${out}"; then
    # The ExternalId parameter is NoEcho — it cannot be read back, so a re-run
    # cannot prove the existing StackSet carries the id we resolved this run.
    warn "  StackSet ${STACKSET_NAME} already exists — reusing it."
    if [[ "${USAGE_EXTERNAL_ID_EXPLICIT}" -eq 0 ]]; then
      # The id generated this run is NOT the one on the StackSet; never emit or submit it.
      USAGE_EXTERNAL_ID=""
      warn "  Its ExternalId cannot be read back (NoEcho), so this run will NOT emit or submit usage values."
      warn "  If usage is already connected, nothing to do. Otherwise re-run with --usage-external-id <the value from the run that created it>."
    fi
    verify_stackset_ownership || return 0
    refresh_stackset_template || return 0
  else
    fail "StackSet create failed: ${out}"
    return 0
  fi

  # Targets: explicit OUs, or the org root (= every account, incl. future ones).
  local targets
  if [[ -n "${OU_IDS}" ]]; then
    targets="${OU_IDS//,/ }"
  else
    targets=$(aws organizations list-roots --query 'Roots[0].Id' --output text)
  fi

  local total current
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    read -r total current < <(count_stack_instances)
    if [[ "${total}" -gt 0 ]]; then
      log "  StackSet already has ${total} instance(s) — skipping instance creation"
      check_instances_current "${total}" "${current}"
      return 0
    fi
  fi

  log "Phase 3.5 — Deploying stack instances to: ${targets} (${AWS_REGION})…"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    run aws cloudformation create-stack-instances --stack-set-name "${STACKSET_NAME}" --deployment-targets "OrganizationalUnitIds=${targets}"
    return 0
  fi

  # FailureTolerancePercentage defaults to 0, which would stop the whole
  # operation on the first failed account — 50% lets the healthy accounts
  # finish; the tally below still requires every instance CURRENT.
  local op_id
  op_id=$(aws cloudformation create-stack-instances \
    --stack-set-name "${STACKSET_NAME}" \
    --deployment-targets OrganizationalUnitIds="${targets// /,}" \
    --regions "${AWS_REGION}" \
    --region "${AWS_REGION}" \
    --operation-preferences FailureTolerancePercentage=50 \
    --query OperationId --output text 2>&1) \
    || { fail "create-stack-instances failed: ${op_id}"; return 0; }

  log "  Waiting for the StackSet operation (each member account deploys a stack; can take minutes)…"
  wait_stackset_operation "${op_id}" || return 0

  read -r total current < <(count_stack_instances)
  check_instances_current "${total}" "${current}"
}

# LumiTure collects usage only once every instance is CURRENT; anything less
# stays IN_PROGRESS server-side with no data, so treat it as a failure here.
check_instances_current() {
  local total="$1" current="$2"
  if [[ "${total}" -eq 0 ]]; then
    fail "StackSet has no instances — no member account got the monitoring role."
  elif [[ "${current}" -lt "${total}" ]]; then
    fail "StackSet instances: only ${current}/${total} CURRENT — LumiTure collects no usage data until all are. If a StackSet operation is still running, wait for it; otherwise fix the failed accounts in the CloudFormation console (or narrow --ou-ids). Then re-run."
  else
    ok "StackSet instances deployed: ${current}/${total} CURRENT"
    USAGE_DEPLOYED=1
  fi
}

# -----------------------------------------------------------------------------
# Phase 3.6 — Management-account monitoring stack
#
# Service-managed StackSets deliberately exclude the Organization management
# account. A normal stack using the exact same hosted template fills that gap.
# Tags make the kit's ownership explicit; parameters, resources, and template
# are checked before an existing stack is ever updated.
# -----------------------------------------------------------------------------

management_stack_json() {
  aws cloudformation describe-stacks --stack-name "${MANAGEMENT_USAGE_STACK_NAME}" \
    --region "${AWS_REGION}" --output json 2>&1
}

management_stack_has_kit_tags() {
  local stack="$1" managed source
  managed=$(jq -r --arg k "${MANAGEMENT_USAGE_TAG_KEY}" '[.Stacks[0].Tags[]? | select(.Key == $k).Value] | first // empty' <<<"${stack}")
  source=$(jq -r --arg k "${MANAGEMENT_USAGE_TEMPLATE_TAG_KEY}" '[.Stacks[0].Tags[]? | select(.Key == $k).Value] | first // empty' <<<"${stack}")
  [[ "${managed}" == "${MANAGEMENT_USAGE_TAG_VALUE}" && "${source}" == "${STACKSET_TEMPLATE_URL}" ]]
}

compare_management_stack_template() {
  local live tmp
  live=$(aws cloudformation get-template --stack-name "${MANAGEMENT_USAGE_STACK_NAME}" \
           --region "${AWS_REGION}" --output json 2>/dev/null | jq -r '.TemplateBody // empty') || live=""
  if [[ -z "${live}" ]]; then MANAGEMENT_TEMPLATE_STATE=live_unreadable; return 0; fi
  tmp=$(mktemp -d)
  if ! curl -fsS --max-time 30 -o "${tmp}/hosted" "${STACKSET_TEMPLATE_URL}" 2>/dev/null; then
    rm -rf "${tmp}"; MANAGEMENT_TEMPLATE_STATE=hosted_unreachable; return 0
  fi
  printf '%s' "$(trim "${live}")" > "${tmp}/live"
  if cmp -s "${tmp}/live" "${tmp}/hosted"; then MANAGEMENT_TEMPLATE_STATE=match; else MANAGEMENT_TEMPLATE_STATE=differs; fi
  rm -rf "${tmp}"
}

management_stack_owns_role() {
  local resources role
  resources=$(aws cloudformation describe-stack-resources --stack-name "${MANAGEMENT_USAGE_STACK_NAME}" \
                --region "${AWS_REGION}" --output json 2>&1) || return 1
  role=$(jq -r --arg n "${MEMBER_ROLE_NAME}" '[.StackResources[]? | select(.ResourceType == "AWS::IAM::Role" and .PhysicalResourceId == $n)] | length' <<<"${resources}")
  [[ "${role}" -ge 1 ]]
}

verify_management_stack_ownership() {
  local stack="$1" p_role p_arn
  p_role=$(jq -r '[.Stacks[0].Parameters[]? | select(.ParameterKey == "RoleName").ParameterValue] | first // empty' <<<"${stack}")
  p_arn=$(jq -r '[.Stacks[0].Parameters[]? | select(.ParameterKey == "ThirdPartyPrincipalArn").ParameterValue] | first // empty' <<<"${stack}")
  if ! management_stack_has_kit_tags "${stack}" || [[ "${p_role}" != "${MEMBER_ROLE_NAME}" ]] \
     || [[ "${p_arn}" != "${LUMITURE_PRINCIPAL_ARN}" ]] || ! management_stack_owns_role; then
    fail "Management usage stack ${MANAGEMENT_USAGE_STACK_NAME} exists but is not LumiTure's hosted monitoring stack for role ${MEMBER_ROLE_NAME} — refusing to touch it. Pass --management-usage-stack-name with an unused name, or --no-management-usage-role to skip it."
    return 1
  fi
  compare_management_stack_template
  case "${MANAGEMENT_TEMPLATE_STATE}" in
    match) ok "  Existing management usage stack is LumiTure's (hosted template, role ${MEMBER_ROLE_NAME})" ;;
    differs) ok "  Existing management usage stack is LumiTure's (role ${MEMBER_ROLE_NAME}); template differs — refreshing it from the hosted copy" ;;
    *) warn "  Existing management usage stack is LumiTure's (role ${MEMBER_ROLE_NAME}); template could not be compared (${MANAGEMENT_TEMPLATE_STATE}) — updating from the hosted copy anyway" ;;
  esac
}

# ExternalId currently in the role's trust for LumiTure's principal (empty if none); non-zero if unreadable.
management_role_trust_eid() {
  local trust
  trust=$(aws iam get-role --role-name "${MEMBER_ROLE_NAME}" \
    --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null) || return 1
  jq -r --arg p "${LUMITURE_PRINCIPAL_ARN}" \
    '[.Statement[]? | select(((.Principal | objects | .AWS) // empty) == $p) | .Condition.StringEquals."sts:ExternalId" // empty] | first // empty' <<<"${trust}"
}

management_role_collision() {
  aws iam get-role --role-name "${MEMBER_ROLE_NAME}" --output json >/dev/null 2>&1
}

# A role from the old manual README step is fine if it already trusts LumiTure with this usage ExternalId.
management_role_already_trusts() {
  local trust n
  trust=$(aws iam get-role --role-name "${MEMBER_ROLE_NAME}" \
    --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null) || return 1
  n=$(jq -r --arg p "${LUMITURE_PRINCIPAL_ARN}" --arg e "${USAGE_EXTERNAL_ID}" \
    '[.Statement[]? | select(((.Principal | objects | .AWS) // empty) == $p and (.Condition.StringEquals."sts:ExternalId" // empty) == $e)] | length' <<<"${trust}")
  [[ "${n}" -ge 1 ]]
}

wait_management_stack() {
  local action="$1" expected
  case "${action}" in
    create) expected="CREATE_COMPLETE" ;;
    update) expected="UPDATE_COMPLETE" ;;
    *) return 1 ;;
  esac
  if ! aws cloudformation wait "stack-${action}-complete" --stack-name "${MANAGEMENT_USAGE_STACK_NAME}" \
       --region "${AWS_REGION}"; then
    fail "Management usage stack ${MANAGEMENT_USAGE_STACK_NAME} did not reach ${expected} — check the CloudFormation console."
    return 1
  fi
}

ensure_management_usage_role() {
  MANAGEMENT_USAGE_DEFERRED=0
  MANAGEMENT_USAGE_VERIFY=0
  MANAGEMENT_ROLE_ONLY=0
  [[ "${WITH_USAGE}" -eq 1 && "${MANAGEMENT_USAGE_ROLE}" -eq 1 && "${IS_ORG}" -eq 1 ]] || return 0
  if [[ "${USAGE_DEPLOYED:-0}" -ne 1 && "${DRY_RUN}" -eq 0 ]]; then
    warn "Phase 3.6 — skipping the management usage stack because the member StackSet step did not complete (see the problems above)."
    return 0
  fi

  log "Phase 3.6 — Ensuring management-account monitoring stack ${MANAGEMENT_USAGE_STACK_NAME} uses LumiTure's hosted template…"
  local stack out status eid_param current_eid
  local -a cfn_args
  cfn_args=(--stack-name "${MANAGEMENT_USAGE_STACK_NAME}" --template-url "${STACKSET_TEMPLATE_URL}"
    --capabilities CAPABILITY_NAMED_IAM --region "${AWS_REGION}")

  if stack=$(management_stack_json); then
    status=$(jq -r '.Stacks[0].StackStatus // empty' <<<"${stack}")
    case "${status}" in
      CREATE_COMPLETE|UPDATE_COMPLETE|UPDATE_ROLLBACK_COMPLETE) ;;
      *_IN_PROGRESS)
        fail "Management usage stack ${MANAGEMENT_USAGE_STACK_NAME} is ${status} — another operation is running; wait for it to finish, then re-run."
        return 0 ;;
      *)
        fail "Management usage stack ${MANAGEMENT_USAGE_STACK_NAME} is ${status:-unknown} and cannot be updated — check its events in the CloudFormation console, delete it, then re-run."
        return 0 ;;
    esac
    verify_management_stack_ownership "${stack}" || return 0
    if ! current_eid=$(management_role_trust_eid) && [[ "${USAGE_EXTERNAL_ID_EXPLICIT}" -eq 1 ]]; then
      fail "Could not read the trust of management monitoring role ${MEMBER_ROLE_NAME} to compare it with --usage-external-id; refusing to update the stack. Re-run when the role is readable."
      return 0
    fi
    if [[ -z "${USAGE_EXTERNAL_ID}" ]]; then
      # Unknown ID (existing StackSet): keep the stack's own value, as the StackSet refresh does.
      eid_param="ParameterKey=ExternalId,UsePreviousValue=true"
    elif [[ "${USAGE_EXTERNAL_ID_EXPLICIT}" -eq 1 && -n "${current_eid}" && "${current_eid}" != "${USAGE_EXTERNAL_ID}" ]]; then
      fail "Management monitoring role ${MEMBER_ROLE_NAME} already trusts LumiTure with a different usage ExternalId than --usage-external-id; refusing to replace it. Check the value, or use --no-management-usage-role."
      return 0
    else
      eid_param="ParameterKey=ExternalId,ParameterValue=${USAGE_EXTERNAL_ID}"
    fi
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      run aws cloudformation update-stack "${cfn_args[@]}" \
        --parameters "ParameterKey=RoleName,ParameterValue=${MEMBER_ROLE_NAME}" \
          "ParameterKey=ThirdPartyPrincipalArn,ParameterValue=${LUMITURE_PRINCIPAL_ARN}" "${eid_param}"
      return 0
    fi
    MANAGEMENT_USAGE_VERIFY=1
    if out=$(aws cloudformation update-stack "${cfn_args[@]}" \
          --parameters "ParameterKey=RoleName,ParameterValue=${MEMBER_ROLE_NAME}" \
            "ParameterKey=ThirdPartyPrincipalArn,ParameterValue=${LUMITURE_PRINCIPAL_ARN}" "${eid_param}" 2>&1); then
      wait_management_stack update || return 0
      ok "Management usage stack updated"
    elif grep -q 'No updates are to be performed' <<<"${out}"; then
      ok "Management usage stack already matches (idempotent)"
    else
      fail "Management usage stack update failed: ${out}"
    fi
    return 0
  fi

  if ! grep -q 'does not exist\|Stack with id' <<<"${stack}"; then
    fail "Could not read management usage stack ${MANAGEMENT_USAGE_STACK_NAME}: ${stack}"
    return 0
  fi
  # No stack yet. An existing StackSet without --usage-external-id leaves the ID unknown; never create the role with a guessed one.
  if [[ -z "${USAGE_EXTERNAL_ID}" ]]; then
    warn "Phase 3.6 — usage ExternalId unknown (existing StackSet); skipping the management usage stack. Re-run with --usage-external-id <the value from the run that created the StackSet> to create it."
    MANAGEMENT_USAGE_DEFERRED=1
    return 0
  fi
  if management_role_collision; then
    if management_role_already_trusts; then
      ok "  Role ${MEMBER_ROLE_NAME} already exists in the management account and trusts LumiTure with the usage ExternalId — keeping it (not managed by this kit)"
      MANAGEMENT_ROLE_ONLY=1
      [[ "${DRY_RUN}" -eq 1 ]] || MANAGEMENT_USAGE_VERIFY=1
      return 0
    fi
    fail "IAM role ${MEMBER_ROLE_NAME} already exists in the management account but is not managed by stack ${MANAGEMENT_USAGE_STACK_NAME} and does not trust LumiTure with this usage ExternalId; refusing to collide with it. Check --usage-external-id, or use --no-management-usage-role."
    return 0
  fi
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    run aws cloudformation create-stack "${cfn_args[@]}" \
      --parameters "ParameterKey=RoleName,ParameterValue=${MEMBER_ROLE_NAME}" \
        "ParameterKey=ThirdPartyPrincipalArn,ParameterValue=${LUMITURE_PRINCIPAL_ARN}" \
        "ParameterKey=ExternalId,ParameterValue=${USAGE_EXTERNAL_ID}" \
      --tags "Key=${MANAGEMENT_USAGE_TAG_KEY},Value=${MANAGEMENT_USAGE_TAG_VALUE}" \
        "Key=${MANAGEMENT_USAGE_TEMPLATE_TAG_KEY},Value=${STACKSET_TEMPLATE_URL}"
    return 0
  fi
  if out=$(aws cloudformation create-stack "${cfn_args[@]}" \
        --parameters "ParameterKey=RoleName,ParameterValue=${MEMBER_ROLE_NAME}" \
          "ParameterKey=ThirdPartyPrincipalArn,ParameterValue=${LUMITURE_PRINCIPAL_ARN}" \
          "ParameterKey=ExternalId,ParameterValue=${USAGE_EXTERNAL_ID}" \
        --tags "Key=${MANAGEMENT_USAGE_TAG_KEY},Value=${MANAGEMENT_USAGE_TAG_VALUE}" \
          "Key=${MANAGEMENT_USAGE_TEMPLATE_TAG_KEY},Value=${STACKSET_TEMPLATE_URL}" 2>&1); then
    MANAGEMENT_USAGE_VERIFY=1
    wait_management_stack create || return 0
    ok "Management usage stack created"
  else
    fail "Management usage stack create failed: ${out}"
  fi
}

discover_management_usage_role() {
  [[ "${WITH_USAGE}" -eq 1 && "${MANAGEMENT_USAGE_ROLE}" -eq 1 && "${IS_ORG}" -eq 1 ]] || return 0
  local stack status
  if stack=$(management_stack_json); then
    status=$(jq -r '.Stacks[0].StackStatus // "unknown"' <<<"${stack}")
    log "  Management usage stack ${MANAGEMENT_USAGE_STACK_NAME}: ${status} (discovery only; unchanged)"
  elif grep -q 'does not exist\|Stack with id' <<<"${stack}"; then
    log "  Management usage stack ${MANAGEMENT_USAGE_STACK_NAME}: absent (discovery only; unchanged)"
  else
    warn "  Could not read management usage stack ${MANAGEMENT_USAGE_STACK_NAME}: ${stack}"
  fi
}

discover_usage_stackset() {
  [[ "${WITH_USAGE}" -eq 1 && "${IS_ORG}" -eq 1 ]] || return 0
  local stack total current
  if stack=$(aws cloudformation describe-stack-set --stack-set-name "${STACKSET_NAME}" \
       --region "${AWS_REGION}" --output json 2>&1); then
    read -r total current < <(count_stack_instances)
    log "  Usage StackSet ${STACKSET_NAME}: present (${current}/${total} CURRENT; discovery only; unchanged)"
  elif grep -q 'StackSetNotFoundException' <<<"${stack}"; then
    log "  Usage StackSet ${STACKSET_NAME}: absent (discovery only; unchanged)"
  else
    warn "  Could not read usage StackSet ${STACKSET_NAME}: ${stack}"
  fi
}

# -----------------------------------------------------------------------------
# Phase 4 — Output / Submit
# -----------------------------------------------------------------------------

emit_form_values() {
  log "Phase 4 — Form values ready for the LumiTure AWS wizard or API:"
  log "  billing wizard: ${LUMITURE_WIZARD_URL}"
  [[ "${WITH_USAGE}" -eq 1 ]] && log "  usage wizard:   ${LUMITURE_USAGE_WIZARD_URL}"
  # USAGE_DEPLOYED is unset in --discover-only (nothing deployed yet) — emit then too.
  if [[ "${WITH_USAGE}" -eq 1 && "${USAGE_DEPLOYED:-1}" -eq 1 && -n "${USAGE_EXTERNAL_ID}" && -n "${STACKSET_NAME}" ]]; then
    jq -n --arg account_id "${ACCOUNT_ID}" --arg role_arn "${ROLE_ARN}" \
      --arg policy_arn "${POLICY_ARN}" --arg external_id "${EXTERNAL_ID}" \
      --arg stackset_name "${STACKSET_NAME}" --arg role_name "${MEMBER_ROLE_NAME}" \
      --arg usage_external_id "${USAGE_EXTERNAL_ID}" \
      '{billing: {account_id: $account_id, role_arn: $role_arn, policy_arn: $policy_arn, external_id: $external_id}, usage: {account_id: $account_id, stackset_name: $stackset_name, role_name: $role_name, external_id: $usage_external_id}}'
  else
    jq -n --arg account_id "${ACCOUNT_ID}" --arg role_arn "${ROLE_ARN}" \
      --arg policy_arn "${POLICY_ARN}" --arg external_id "${EXTERNAL_ID}" \
      '{billing: {account_id: $account_id, role_arn: $role_arn, policy_arn: $policy_arn, external_id: $external_id}}'
  fi
}

# Prints only the API's structured error fields; the raw body is never echoed.
api_error_summary() {
  local summary
  summary=$(jq -r '[.message?, .data.code?, (.data.detail.errorCode? // .data.detail.error_code? // [] | .[])] | map(select(. != null and . != "")) | join(" / ")' <<<"${HTTP_BODY}" 2>/dev/null || true)
  [[ -n "${summary}" ]] && err "  API said: ${summary}"
  return 0
}

# POST helper: api_post <path> <payload> <max_time> → sets HTTP_STATUS, HTTP_BODY
api_post() {
  local path="$1" payload="$2" max_time="${3:-60}" response
  if ! response=$(curl -s -w $'\n%{http_code}' --max-time "${max_time}" \
    -X POST "${LUMITURE_API}${path}" \
    -H "Authorization: Bearer ${LUMITURE_JWT}" \
    -H "Content-Type: application/json" \
    -d "${payload}"); then
    HTTP_STATUS=000
    HTTP_BODY=""
  else
    HTTP_STATUS="${response##*$'\n'}"
    HTTP_BODY="${response%$'\n'*}"
  fi
}

submit_to_lumiture() {
  [[ -n "${LUMITURE_JWT}" ]] || { ok "Setup done. No --lumiture-jwt → skipping auto-submit; enter the values above in the wizard to finish."; return 0; }
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "DRY-RUN: would POST permission-check + integration to ${LUMITURE_API}"
    return 0
  fi

  local payload
  payload=$(jq -n --arg account_id "${ACCOUNT_ID}" --arg role_arn "${ROLE_ARN}" \
    --arg policy_arn "${POLICY_ARN}" --arg external_id "${EXTERNAL_ID}" \
    '{account_id: $account_id, role_arn: $role_arn, policy_arn: $policy_arn, external_id: $external_id}')

  # Step 1 — permission check. A just-created role/trust regularly fails
  # AssumeRole for 10-60s (IAM eventual consistency), so retry that case.
  log "Phase 4.s — Submitting permission check to ${LUMITURE_API}/platforms/aws/billing/permission-check…"
  local attempt passed=0
  for attempt in 1 2 3 4 5 6; do
    api_post "/platforms/aws/billing/permission-check" "${payload}" 120
    if [[ "${HTTP_STATUS}" -ge 200 && "${HTTP_STATUS}" -lt 300 ]]; then
      ok "Permission check passed (HTTP ${HTTP_STATUS})"
      passed=1
      break
    fi
    if [[ "${HTTP_STATUS}" -eq 403 && "${attempt}" -lt 6 ]] \
       && jq -e '(.data.detail.errorCode // .data.detail.error_code // []) | index("PERMISSION_DENIED")' <<<"${HTTP_BODY}" >/dev/null 2>&1; then
      warn "  permission check not passing yet (likely IAM propagation) — retrying in 15s (${attempt}/6)…"
      sleep 15
      continue
    fi
    err "Permission check failed: HTTP ${HTTP_STATUS}"
    api_error_summary
    fail "LumiTure permission check rejected the setup — integration not submitted."
    return 0
  done
  [[ "${passed}" -eq 1 ]] || { fail "Permission check still failing after retries."; return 0; }

  # Step 2 — integration. Synchronous and slow: LumiTure assumes the role and
  # creates the two S3 buckets + CUR/FOCUS exports inside this call.
  log "Phase 4.s — Submitting integration (LumiTure now provisions buckets + exports; can take a minute)…"
  api_post "/platforms/aws/billing/integration" "${payload}" 300
  if [[ "${HTTP_STATUS}" -ge 200 && "${HTTP_STATUS}" -lt 300 ]]; then
    ok "Billing integration registered (HTTP ${HTTP_STATUS}) — first cost data lands in ~24h (current billing month to date; no prior-month history)"
  else
    err "Integration failed: HTTP ${HTTP_STATUS}"
    api_error_summary
    fail "LumiTure billing integration failed."
    return 0
  fi

  # Step 3 — usage, only after billing succeeded (the backend requires the
  # stored billing credential to validate the StackSet).
  if [[ "${USAGE_DEPLOYED:-0}" -eq 1 && -z "${USAGE_EXTERNAL_ID}" ]]; then
    warn "Skipping the usage submit — the existing StackSet's ExternalId is unknown (see Phase 3.5)."
  elif [[ "${USAGE_DEPLOYED:-0}" -eq 1 ]]; then
    log "Phase 4.s — Submitting usage integration…"
    local usage_payload
    usage_payload=$(jq -n --arg account_id "${ACCOUNT_ID}" --arg stackset_name "${STACKSET_NAME}" \
      --arg role_name "${MEMBER_ROLE_NAME}" --arg external_id "${USAGE_EXTERNAL_ID}" \
      '{account_id: $account_id, stackset_name: $stackset_name, role_name: $role_name, external_id: $external_id}')
    api_post "/platforms/aws/usage/integration" "${usage_payload}" 120
    if [[ "${HTTP_STATUS}" -ge 200 && "${HTTP_STATUS}" -lt 300 ]]; then
      ok "Usage integration registered (HTTP ${HTTP_STATUS})"
    else
      err "Usage integration failed: HTTP ${HTTP_STATUS}"
      api_error_summary
      fail "LumiTure usage integration failed — billing is connected; fix and submit usage in the wizard."
    fi
  fi
}

# -----------------------------------------------------------------------------
# Phase 5 — Structural self-check (independent read-back)
#
# The shell can't confirm DATA at onboarding time — LumiTure provisions the
# exports after submit and the first run lands ~24h later. But every failure
# that leaves an onboarding silently dead is STRUCTURAL and checkable now:
# a trust policy without the ExternalId, a detached or drifted policy (the #1
# cause of permission-check rejections), a StackSet whose parameters don't
# match what will be submitted. Read the live state back and record anything
# wrong into FAILURES so main() exits non-zero instead of printing a green
# "complete".
# -----------------------------------------------------------------------------

verify_onboarding() {
  [[ "${DRY_RUN}" -eq 1 ]] && { log "Phase 5 — DRY-RUN, skipping verification."; return 0; }
  log "Phase 5 — Verifying the setup is structurally complete (cost data still lands ~1 day after submit)…"

  # Trust policy: LumiTure principal + our ExternalId, no MFA condition.
  local trust
  trust=$(aws iam get-role --role-name "${ROLE_NAME}" --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null) \
    || { fail "Role ${ROLE_NAME} not readable — was it created?"; trust=""; }
  if [[ -n "${trust}" ]]; then
    local principal eid
    principal=$(jq -r --arg p "${LUMITURE_PRINCIPAL_ARN}" '[.Statement[]? | (.Principal | objects | .AWS) // empty | select(. == $p)] | first // empty' <<<"${trust}")
    eid=$(jq -r --arg p "${LUMITURE_PRINCIPAL_ARN}" '[.Statement[]? | select(((.Principal | objects | .AWS) // empty) == $p) | .Condition.StringEquals."sts:ExternalId" // empty] | first // empty' <<<"${trust}")
    if [[ "${principal}" == "${LUMITURE_PRINCIPAL_ARN}" ]]; then
      ok "  ✓ role trusts ${LUMITURE_PRINCIPAL_ARN}"
    else
      fail "Role trust principal is '${principal}', expected ${LUMITURE_PRINCIPAL_ARN}."
    fi
    if [[ "${eid}" == "${EXTERNAL_ID}" ]]; then
      ok "  ✓ trust carries the emitted ExternalId"
    else
      fail "Trust ExternalId ('${eid}') differs from the emitted form value ('${EXTERNAL_ID}')."
    fi
    grep -q 'MultiFactorAuthPresent' <<<"${trust}" \
      && fail "Trust policy has an MFA condition — LumiTure's programmatic AssumeRole cannot satisfy it; remove it."
  fi

  # Policy attached + document equality — the exact check LumiTure's
  # permission-check runs; a mismatch here IS a rejection there.
  if aws iam list-attached-role-policies --role-name "${ROLE_NAME}" \
       --query 'AttachedPolicies[].PolicyArn' --output json 2>/dev/null | jq -e --arg p "${POLICY_ARN}" 'index($p)' >/dev/null; then
    ok "  ✓ policy is attached to the role"
  else
    fail "Policy ${POLICY_ARN} is NOT attached to role ${ROLE_NAME}."
  fi
  if policy_doc_matches; then
    ok "  ✓ policy document exactly matches LumiTure's expected document"
  else
    fail "Policy document DIFFERS from LumiTure's expected document (strict-equality check) — permission check will reject it. Re-run this script to rewrite it."
  fi

  # Usage StackSet: parameters + template must match what the backend validates.
  if [[ "${USAGE_DEPLOYED:-0}" -eq 1 ]]; then
    local ss
    ss=$(aws cloudformation describe-stack-set --stack-set-name "${STACKSET_NAME}" \
           --region "${AWS_REGION}" --output json 2>/dev/null) \
      || { fail "StackSet ${STACKSET_NAME} not readable after deploy."; ss=""; }
    if [[ -n "${ss}" ]]; then
      local p_role p_arn
      p_role=$(jq -r '.StackSet.Parameters[] | select(.ParameterKey=="RoleName").ParameterValue' <<<"${ss}")
      p_arn=$(jq -r '.StackSet.Parameters[] | select(.ParameterKey=="ThirdPartyPrincipalArn").ParameterValue' <<<"${ss}")
      if [[ "${p_role}" == "${MEMBER_ROLE_NAME}" ]]; then
        ok "  ✓ StackSet RoleName parameter matches the form value"
      else
        fail "StackSet RoleName parameter ('${p_role}') differs from the form value ('${MEMBER_ROLE_NAME}')."
      fi
      if [[ "${p_arn}" == "${LUMITURE_PRINCIPAL_ARN}" ]]; then
        ok "  ✓ StackSet ThirdPartyPrincipalArn is LumiTure's principal"
      else
        fail "StackSet ThirdPartyPrincipalArn ('${p_arn}') is not ${LUMITURE_PRINCIPAL_ARN}."
      fi
      compare_stackset_template
      case "${TEMPLATE_STATE}" in
        match) ok "  ✓ StackSet template matches LumiTure's hosted copy byte-for-byte" ;;
        differs) fail "StackSet template body differs from LumiTure's hosted copy — the usage submit would be rejected. Re-run to update it." ;;
        *) fail "Could not compare the StackSet template with LumiTure's hosted copy (${TEMPLATE_STATE}) — re-run." ;;
      esac
    fi
  fi

  # The management account is excluded from service-managed StackSets, so its
  # normal stack has an independent read-back and trust check.
  if [[ "${MANAGEMENT_USAGE_VERIFY:-0}" -eq 1 ]]; then
    local management_stack="" status management_trust management_principal management_eid
    if [[ "${MANAGEMENT_ROLE_ONLY:-0}" -eq 0 ]]; then
      management_stack=$(management_stack_json) \
        || { fail "Management usage stack ${MANAGEMENT_USAGE_STACK_NAME} is not readable after deploy."; management_stack=""; }
    fi
    if [[ -n "${management_stack}" ]]; then
      status=$(jq -r '.Stacks[0].StackStatus // empty' <<<"${management_stack}")
      case "${status}" in
        CREATE_COMPLETE|UPDATE_COMPLETE|UPDATE_ROLLBACK_COMPLETE) ok "  ✓ management usage stack is ${status}" ;;
        *) fail "Management usage stack ${MANAGEMENT_USAGE_STACK_NAME} status is ${status:-unknown}, expected CREATE_COMPLETE, UPDATE_COMPLETE or UPDATE_ROLLBACK_COMPLETE." ;;
      esac
      if management_stack_owns_role; then
        ok "  ✓ management usage stack owns role ${MEMBER_ROLE_NAME}"
      else
        fail "Management usage stack ${MANAGEMENT_USAGE_STACK_NAME} does not own role ${MEMBER_ROLE_NAME}."
      fi
    fi
    management_trust=$(aws iam get-role --role-name "${MEMBER_ROLE_NAME}" \
      --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null) \
      || { fail "Management monitoring role ${MEMBER_ROLE_NAME} not readable — was the stack created?"; management_trust=""; }
    if [[ -n "${management_trust}" ]]; then
      management_principal=$(jq -r --arg p "${LUMITURE_PRINCIPAL_ARN}" '[.Statement[]? | select(((.Principal | objects | .AWS) // empty) == $p) | .Principal.AWS] | first // empty' <<<"${management_trust}")
      management_eid=$(jq -r --arg p "${LUMITURE_PRINCIPAL_ARN}" '[.Statement[]? | select(((.Principal | objects | .AWS) // empty) == $p) | .Condition.StringEquals."sts:ExternalId" // empty] | first // empty' <<<"${management_trust}")
      if [[ "${management_principal}" == "${LUMITURE_PRINCIPAL_ARN}" ]]; then
        ok "  ✓ management monitoring role trusts ${LUMITURE_PRINCIPAL_ARN}"
      else
        fail "Management monitoring role ${MEMBER_ROLE_NAME} does not trust ${LUMITURE_PRINCIPAL_ARN}."
      fi
      if [[ -z "${management_eid}" ]]; then
        fail "Management monitoring role ${MEMBER_ROLE_NAME} trusts LumiTure without an ExternalId condition — LumiTure cannot assume it. Delete the stack and re-run with --usage-external-id."
      elif [[ -n "${USAGE_EXTERNAL_ID}" ]]; then
        if [[ "${management_eid}" == "${USAGE_EXTERNAL_ID}" ]]; then
          ok "  ✓ management monitoring role carries the usage ExternalId"
        else
          fail "Management monitoring role ExternalId differs from the usage ExternalId."
        fi
      else
        warn "  Management monitoring role ExternalId was not checked because the existing value is NoEcho; pass --usage-external-id <the value from the run that created it> to verify it."
      fi
    fi
  fi
}

# -----------------------------------------------------------------------------
# Main flow
# -----------------------------------------------------------------------------

main() {
  preflight
  check_management_account
  check_export_quota

  if [[ "${DISCOVER_ONLY}" -eq 1 ]]; then
    log "--discover-only mode — account gate + quota confirmed; emitting the values this run WOULD produce, then exiting"
    resolve_external_id
    if [[ "${WITH_USAGE}" -eq 1 ]]; then
      if [[ "${IS_ORG}" -eq 1 ]]; then
        resolve_stackset_name
        discover_usage_stackset
      fi
      discover_management_usage_role
    fi
    emit_form_values
    exit 0
  fi

  resolve_external_id
  ensure_policy
  ensure_role
  deploy_usage_stackset
  ensure_management_usage_role

  verify_onboarding

  emit_form_values

  # Don't submit a setup the read-back already proved broken.
  if [[ "${#FAILURES[@]}" -eq 0 ]]; then
    submit_to_lumiture
  else
    err "Skipping auto-submit — the structural check found problems (listed below)."
  fi

  # Never claim success we didn't verify. A failed create only warned above;
  # here it becomes a non-zero exit with a named summary, so a half-broken
  # onboarding (drifted policy, missing attachment, dead StackSet) can't read
  # as complete.
  if [[ "${#FAILURES[@]}" -gt 0 ]]; then
    err "AWS onboarding INCOMPLETE — ${#FAILURES[@]} problem(s):"
    for f in "${FAILURES[@]}"; do err "  • ${f}"; done
    err "Fix the above and re-run. LumiTure cannot connect until every item is resolved."
    exit 1
  fi
  if [[ "${MANAGEMENT_USAGE_DEFERRED:-0}" -eq 1 ]]; then
    warn "Management-account usage role NOT checked or created (usage ExternalId unknown) — EC2 in this payer account may have no usage data until you re-run with --usage-external-id."
  fi
  ok "AWS onboarding complete — structure verified. After submitting, LumiTure provisions the exports; first cost data lands in ~24h (current billing month to date; no prior-month history)."
}

main "$@"
