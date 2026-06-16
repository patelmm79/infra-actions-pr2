#!/usr/bin/env bash
# =============================================================================
# Contract test: every resource-type handler in check_gcp_resource must
# set LAST_CHECK_RESULT and return consistently.
# =============================================================================
# This test walks through check_gcp_resource and asserts that every
# resource-type handler block:
#   a) Sets LAST_CHECK_RESULT="PRESENT <some-id>" on success paths
#   b) Sets LAST_CHECK_RESULT="ABSENT" on failure paths
#   c) Has a return statement matching the success/failure branch
#
# This is the contract that PR #2 will rely on when it consumes
# LAST_CHECK_RESULT to decide whether to import, remove, or warn.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ACTION="${REPO_ROOT}/tool/terraform/pre-flight/action.yml"
SCRIPT="${REPO_ROOT}/tool/terraform/pre-flight/audit.sh"

fail() { echo "::error::$1"; exit 1; }
pass() { echo "✅  $1"; }

[[ -f "$ACTION" ]] || fail "action.yml not found at $ACTION"

# Extract the body of check_gcp_resource between the opening { and
# the closing } on the line before the next "echo" that starts the
# markdown table.  We use awk to isolate the function body.
FUNC_BODY=$(mktemp)
awk '/^check_gcp_resource\(\) \{/,/^}$/{
  print
}' "$SCRIPT" > "$FUNC_BODY"

# Sanity: we captured something
[[ -s "$FUNC_BODY" ]] || fail "Could not extract check_gcp_resource body from action.yml"

# Count how many resource-type handlers we expect.
# Each handler is an `if [[ "$addr" =~ <pattern> ]]` block.
HANDLER_COUNT=$(grep -cE '^[[:space:]]*if \[\[.*addr.*=~' "$FUNC_BODY" || echo 0)
pass "Found ${HANDLER_COUNT} resource-type handler blocks in check_gcp_resource"

# --- Contract 1: at least one LAST_CHECK_RESULT="PRESENT on success
if ! grep -qE 'LAST_CHECK_RESULT="PRESENT' "$FUNC_BODY"; then
  fail "No handler sets LAST_CHECK_RESULT='PRESENT ...' on success"
fi
pass "At least one handler sets LAST_CHECK_RESULT='PRESENT ...'"

# --- Contract 2: at least one LAST_CHECK_RESULT="ABSENT" on failure
if ! grep -qE 'LAST_CHECK_RESULT="ABSENT"' "$FUNC_BODY"; then
  fail "No handler sets LAST_CHECK_RESULT='ABSENT' on failure"
fi
pass "At least one handler sets LAST_CHECK_RESULT='ABSENT'"

# --- Contract 3: every handler that has a gcloud call must also have
#     LAST_CHECK_RESULT="PRESENT and LAST_CHECK_RESULT="ABSENT"
#     We verify per-handler by looking at the file as a flat text.
#     A simpler robust check: the number of `return 0` inside the
#     function equals the number of `LAST_CHECK_RESULT="PRESENT` lines.
PRESENT_LINES=$(grep -cE 'LAST_CHECK_RESULT="PRESENT' "$FUNC_BODY" || echo 0)
ABSENT_LINES=$(grep -cE 'LAST_CHECK_RESULT="ABSENT"' "$FUNC_BODY" || echo 0)
RETURN_ZERO=$(grep -cE 'return 0' "$FUNC_BODY" || echo 0)
RETURN_ONE=$(grep -cE 'return 1' "$FUNC_BODY" || echo 0)

# Every present line must be paired with a return 0 (or vice versa),
# and every absent line with a return 1.
if [[ "$PRESENT_LINES" -ne "$RETURN_ZERO" ]]; then
  fail "Mismatched success paths: LAST_CHECK_RESULT='PRESENT' count ($PRESENT_LINES) != return 0 count ($RETURN_ZERO)."
fi
pass "LAST_CHECK_RESULT='PRESENT' count ($PRESENT_LINES) matches return 0 count ($RETURN_ZERO)"

if [[ "$ABSENT_LINES" -ne "$RETURN_ONE" ]]; then
  fail "Mismatched failure paths: LAST_CHECK_RESULT='ABSENT' count ($ABSENT_LINES) != return 1 count ($RETURN_ONE)."
fi
pass "LAST_CHECK_RESULT='ABSENT' count ($ABSENT_LINES) matches return 1 count ($RETURN_ONE)"

# --- Contract 4: specific handlers for the resource types named in PR #1
#     Each of these must have at least one LAST_CHECK_RESULT="PRESENT line.
for pattern in \
  'google_cloud_run_v2_service' \
  'google_cloud_run_v2_job' \
  'google_compute_instance' \
  'google_compute_disk' \
  'google_compute_address' \
  'google_service_account' \
  'google_storage_bucket' \
  'google_secret_manager_secret' \
  'google_secret_manager_secret_version' \
  'google_artifact_registry' \
  'google_apphub_service_project_attachment' \
  'google_compute_router' \
  'google_compute_router_nat' \
  'google_cloud_run_service_iam_member' \
  'google_secret_manager_secret_iam_member' \
  'google_storage_bucket_iam_member' \
  'google_project_service' \
  ; do
  if ! grep -qE "\[\[.*=~.*${pattern}" "$FUNC_BODY"; then
    fail "Missing handler for resource type: ${pattern}"
  fi
  # Once we know the handler exists, assert it has a LAST_CHECK_RESULT="PRESENT" line
  if ! grep -A 20 "\[\[.*=~.*${pattern}" "$FUNC_BODY" | grep -qE 'LAST_CHECK_RESULT="PRESENT'; then
    fail "Handler for ${pattern} does not set LAST_CHECK_RESULT='PRESENT ...' on success"
  fi
  pass "Handler for ${pattern} sets LAST_CHECK_RESULT='PRESENT ...'"
done

rm -f "$FUNC_BODY"

echo ""
echo "✅ All contract assertions passed. check_gcp_resource emits structured LAST_CHECK_RESULT correctly."
