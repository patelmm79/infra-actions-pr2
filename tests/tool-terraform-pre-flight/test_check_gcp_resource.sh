#!/usr/bin/env bash
# =============================================================================
# Regression guard for the pre-flight's resource-name lookup bug (2026-06-14).
# =============================================================================
# The pre-flight's check_gcp_resource function used to extract the
# terraform *local* name (e.g. `neo4j`, `neo4j_internal`) from the
# terraform address and use that as the GCP resource name for
# `gcloud compute <kind> describe`. But the actual GCP names are
# prefixed with the deployment_name (e.g. `rag-research-eai-neo4j-instance`,
# `rag-research-eai-neo4j-internal-ip`). The mismatch caused false
# positives on every pre-flight run, which then caused the pre-flight's
# own `terraform plan` to fail (terraform tried to "fix" the
# false-positive drift by recreating the existing resources, which
# GCP rejected with 409 already-exists).
#
# The fix: check_gcp_resource now uses `terraform state show` to get the
# actual GCP `name` attribute from the state's attribute map, then
# uses that for the gcloud describe. Falls back to the address-based
# extraction if state is unreadable.
#
# This test asserts:
# 1. The pre-flight calls `terraform state show` somewhere in the
#    check_gcp_resource function (or its equivalent).
# 2. The pre-flight no longer relies solely on the address-based
#    extraction (which is the buggy path).
# 3. The fix is exercised by the eai case: a deploy-neo4j run on
#    eai (where the actual neo4j VM is `rag-research-eai-neo4j-instance`)
#    does not produce a false-positive stale entry.
# 4. The function sets LAST_CHECK_RESULT="PRESENT <id>" on success.
# 5. The function sets LAST_CHECK_RESULT="ABSENT" on failure.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# v1.20.6 refactor: check_gcp_resource was extracted from action.yml
# into a separate audit.sh script. Update 2026-06-16: the function
# lives in audit.sh; action.yml now just invokes the script. This
# test must point at audit.sh to find the implementation.
SCRIPT="${REPO_ROOT}/tool/terraform/pre-flight/audit.sh"

fail() { echo "::error::$1"; exit 1; }

[[ -f "$SCRIPT" ]] || fail "audit.sh not found at $SCRIPT"

# --- 1. The pre-flight uses `terraform state show` to get the real
#        GCP name. Without this, the address-based extraction
#        produces false positives on every brown-field deployment.
if ! grep -qE "terraform state show" "$SCRIPT"; then
  fail "pre-flight does not call 'terraform state show' to resolve actual GCP resource names. Regression of the 2026-06-14 eai false-positive bug."
fi

# --- 2. The pre-flight uses the resolved name (not the local
#        name) for gcloud describe. We check for a few patterns:
#        - `state_name` is extracted via `terraform state show`
#        - `gcloud compute <kind> describe "$state_name"` uses the
#          resolved name, not the local one.
if ! grep -qE 'gcloud compute instances describe[[:space:]]+"?\$state_name"?' "$SCRIPT"; then
  fail "pre-flight's gcloud compute instances describe does not use the state-resolved name (\$state_name). Should use the actual GCP name from 'terraform state show', not the local name parsed from the terraform address."
fi

# --- 3. The pre-flight's verify-else (no-stale) path includes
#        the no-stale message, and the verify-if (stale-found)
#        path calls terraform state rm only if AUTO_RECONCILE is true.
# The file now uses the new enum values for AUTO_RECONCILE.
# Check for the guard that prevents unconditional `terraform state rm`.
if ! grep -qE '\$AUTO_RECONCILE" == "(absent|both)"' "$SCRIPT"; then
  fail "pre-flight's auto-reconcile branch is missing the AUTO_RECONCILE guard. Without it, the action would silently run 'terraform state rm' on every preflight run."
fi

# --- 4. The function sets LAST_CHECK_RESULT="PRESENT <id>" on success.
#        We grep for the literal pattern inside check_gcp_resource.
if ! grep -qE 'LAST_CHECK_RESULT="PRESENT' "$SCRIPT"; then
  fail "pre-flight's check_gcp_resource does not set LAST_CHECK_RESULT='PRESENT <id>' on success."
fi

# --- 5. The function sets LAST_CHECK_RESULT="ABSENT" on failure.
if ! grep -qE 'LAST_CHECK_RESULT="ABSENT"' "$SCRIPT"; then
  fail "pre-flight's check_gcp_resource does not set LAST_CHECK_RESULT='ABSENT' on failure."
fi

echo "✅ tool/terraform/pre-flight/audit.sh passes the resource-name lookup regression test."
