#!/usr/bin/env bash
# =============================================================================
# Regression guard for the pre-flight's service-account name handling.
# =============================================================================
# The pre-flight's check_gcp_resource used to extract the `name` attribute
# from `terraform state show` for a `google_service_account` resource and
# append `@${project}.iam.gserviceaccount.com` to it unconditionally.
# But the GCP provider's `name` attribute for a service account is the
# FULL EMAIL (e.g. `my-sa@my-project.iam.gserviceaccount.com`), so the
# result was a double-suffixed email like
# `my-sa@my-project.iam.gserviceaccount.com@my-project.iam.gserviceaccount.com`,
# which always 404s. The fallback only worked when the SAs were uniquely
# named, not deterministically.
#
# Effect: false-positive "stale entry" warnings for every service account
# in state. The apply then tried to (re)create them, hit 409 already-exists,
# and the plan file became stale on retry. Discovered 2026-06-15 on the
# eai dispatch (DarojaAI/rag_research_tool run 27571090118) for
# google_service_account.cloudrun_sa and
# module.postgres.module.postgres.google_service_account.postgres_vm.
#
# The fix: when state_name contains `@`, use it directly (it's the full
# email). When it doesn't, append @${project}.iam.gserviceaccount.com.
# Fall back to a project-scoped list-filter when neither matches.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# v1.20.6 refactor: the service-account handler was extracted from
# action.yml into a separate audit.sh script. Update 2026-06-16:
# the handler lives in audit.sh; this test must point there to
# find the actual code. The comment block ("BUG history:")
# documenting the fix is also in audit.sh now.
SCRIPT="${REPO_ROOT}/tool/terraform/pre-flight/audit.sh"

fail() { echo "::error::$1"; exit 1; }

[[ -f "$SCRIPT" ]] || fail "audit.sh not found at $SCRIPT"

# 1. The google_service_account branch must not unconditionally append
#    @${project}.iam.gserviceaccount.com to state_name. It must check
#    for the @-in-name case (which means state_name is the full email).
SA_BLOCK=$(sed -n '/Service accounts$/,/Storage buckets$/p' "$SCRIPT")
echo "$SA_BLOCK" | grep -q 'google_service_account\.' \
  || fail "pre-flight's service-account handler block is missing"

# The unconditional append bug: a `describe` line that appends
# @${project}.iam.gserviceaccount.com to ${state_name} WITHOUT first
# checking for @ in state_name. The fix is to use `[[ "$state_name" == *@* ]]`
# to detect the full-email case and skip the append.
#
# Acceptable: a bare `describe "$state_name" --project ...` (full email case)
# Acceptable: the append happening only AFTER an `if [[ "$state_name" == *@* ]]`
#             check (e.g. inside the else branch when state_name has no @)
# Unacceptable: a top-level `describe "${state_name}@${project}.iam.gserviceaccount.com"`
#                with no @-guard anywhere in the handler.
if echo "$SA_BLOCK" | grep -qE 'gcloud iam service-accounts describe[[:space:]]+"?\$\{state_name\}@\$\{project\}\.iam\.gserviceaccount\.com"?'; then
  if ! echo "$SA_BLOCK" | grep -qE 'state_name.*\*@\*'; then
    fail "pre-flight's service-account handler appends '\${project}.iam.gserviceaccount.com' to \${state_name} without any @-guard. This is the 2026-06-15 eai false-positive bug."
  fi
fi

# 2. The fix must explicitly handle the case where state_name already
#    contains @ (it's the full email). Look for the @-guard pattern.
if ! echo "$SA_BLOCK" | grep -qE 'state_name.*\*@\*|\*"\*@\*"'; then
  fail "pre-flight's service-account handler does not detect the case where state_name is already the full email (contains @). Without this, the full-email case is handled incorrectly."
fi

# 3. There must be a backstop (list filter) for the bare account_id case
#    so a partial match across projects doesn't false-positive.
if ! echo "$SA_BLOCK" | grep -qE 'gcloud iam service-accounts list'; then
  fail "pre-flight's service-account handler is missing the list-filter backstop. Without it, a bare account_id in a multi-project env could still false-positive."
fi

echo "✅ tool/terraform/pre-flight/audit.sh passes the service-account name-handling regression test."
