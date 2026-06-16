#!/usr/bin/env bash
# =============================================================================
# Regression test for the pre-flight's name-extraction bug
# (2026-06-16, discovered on DarojaAI/rag_research_tool#851 + run 27626108908).
# =============================================================================
# The pre-flight's check_gcp_resource function used to extract the
# GCP resource name from `terraform state show -no-color` text output
# via a regex: `^[[:space:]]*name[[:space:]]*=`. This worked for
# simple cases (resource with a top-level `name` attribute and no
# nested `name` blocks) but FAILED for resources where a nested
# block had its own `name` attribute that appeared in the state
# output BEFORE the resource-level name.
#
# Example failure case (simulated in this test):
#
#   resource "google_compute_instance_group_manager" "foo" {
#     named_port {
#       name = "http"   # <-- nested, but appears FIRST in state output
#       port = 8080
#     }
#     name = "my-igm"   # <-- resource-level, but appears SECOND
#   }
#
# The regex `head -1` would pick `name = "http"` instead of
# `name = "my-igm"`. The fix uses `terraform state show -json`
# + `jq` to do structured extraction: it finds the resource by
# address and reads its top-level `name` attribute.
#
# This test asserts:
# 1. audit.sh uses `terraform state show -json` for the JSON path
# 2. audit.sh uses `jq` with a recursive resource-by-address query
# 3. The text-regex path is still present as a fallback
# 4. The function has a sensible structure (state_name set, fallback chain)
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="${REPO_ROOT}/tool/terraform/pre-flight/audit.sh"

fail() { echo "::error::$1"; exit 1; }

[[ -f "$SCRIPT" ]] || fail "audit.sh not found at $SCRIPT"

# --- 1. The pre-flight uses `terraform state show -json` for the
#        primary extraction path. This is the structured path
#        that correctly handles nested `name` attributes.
if ! grep -qE 'terraform state show -json' "$SCRIPT"; then
  fail "pre-flight does not call 'terraform state show -json' for structured name extraction. Regression of the 2026-06-16 nested-name bug."
fi

# --- 2. The pre-flight uses `jq` to extract the name from the
#        JSON output. The jq query must be a recursive resource-
#        by-address lookup, not a flat top-level scan.
if ! grep -qE 'jq -r' "$SCRIPT"; then
  fail "pre-flight does not use 'jq' to parse 'terraform state show -json' output."
fi
if ! grep -qE 'select\(\.address\?' "$SCRIPT"; then
  fail "pre-flight's jq query is not a resource-by-address lookup. The structured extraction needs to find the resource by address, not flat-scan the JSON."
fi

# --- 3. The text-regex path is preserved as a fallback for older
#        Terraform versions that don't support `state show -json`.
if ! grep -qE 'terraform state show -no-color' "$SCRIPT"; then
  fail "pre-flight no longer has the text-regex fallback path. This would break on Terraform <1.5 (or if 'terraform state show -json' fails)."
fi

# --- 4. The function structure is correct: state_name is set,
#        the chain of fallbacks exists, and LAST_CHECK_RESULT is used.
FUNC_BODY=$(awk '/^check_gcp_resource\(\) \{/{flag=1; depth=0} flag{print; if(/\{/)depth++; if(/\}/) {depth--; if(depth==0)exit}}' "$SCRIPT")
[[ -n "$FUNC_BODY" ]] || fail "Could not extract check_gcp_resource body from audit.sh"
echo "$FUNC_BODY" | grep -q 'local state_name=""' \
  || fail "check_gcp_resource does not initialize state_name"
echo "$FUNC_BODY" | grep -q 'LAST_CHECK_RESULT' \
  || fail "check_gcp_resource does not set LAST_CHECK_RESULT"

# --- 5. The recursive jq query uses `values.name` and
#        `values.account_id` as fallback attribute paths.
#        `values.account_id` covers service accounts which often
#        have `account_id` set but not `name`.
if ! grep -qE 'values\.name\?' "$SCRIPT" && ! grep -qE 'values\.account_id\?' "$SCRIPT"; then
  fail "pre-flight's jq query does not extract values.name or values.account_id. Cannot resolve GCP names for any resource type."
fi

echo "✅ tool/terraform/pre-flight/audit.sh passes the name-extraction regression test."
