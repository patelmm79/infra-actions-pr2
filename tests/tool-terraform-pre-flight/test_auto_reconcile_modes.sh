#!/usr/bin/env bash
# =============================================================================
# PR #2: Test auto_reconcile mode refactoring in pre-flight action.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ACTION="${REPO_ROOT}/tool/terraform/pre-flight/action.yml"
SCRIPT="${REPO_ROOT}/tool/terraform/pre-flight/audit.sh"

fail() { echo "::error::$1"; exit 1; }
pass() { echo "✅  $1"; }

[[ -f "$ACTION" ]] || fail "action.yml not found at $ACTION"

# --- 1. auto_reconcile input: documented as a free-form string with
# 'none' default, but with a description listing the valid values. The
# schema-level enforcement of valid values happens in the bash run block
# (the case statement below). We don't use `type: choice` because
# actionlint 1.7.12's local-action parser has a bug with `options:`
# at the same level as `type: choice` (false positive "unexpected key").
if ! grep -A 8 '^  auto_reconcile:' "$ACTION" | grep -q "default: 'none'"; then
  fail "auto_reconcile input does not default to 'none'"
fi
pass "auto_reconcile input defaults to 'none'"

if ! grep -A 8 '^  auto_reconcile:' "$ACTION" | grep -q "required: false"; then
  fail "auto_reconcile input is not optional"
fi
pass "auto_reconcile input is optional (required: false)"

# Verify the description documents all 4 modes
for mode in none absent present both; do
  if ! grep -A 8 '^  auto_reconcile:' "$ACTION" | grep -qE "'${mode}'"; then
    fail "auto_reconcile description does not document mode: $mode"
  fi
  pass "auto_reconcile description documents mode: $mode"
done

# --- 2. The action has the AUTO_RECONCILE normalization block (case statement)
if ! grep -q 'case "\$AUTO_RECONCILE" in' "$SCRIPT"; then
  fail "Missing AUTO_RECONCILE normalization case block"
fi
pass "AUTO_RECONCILE normalization case block exists"

if ! grep -q 'true)  AUTO_RECONCILE="both"' "$SCRIPT"; then
  fail "Normalization block does not map 'true' -> 'both'"
fi
pass "Normalization maps 'true' -> 'both'"

if ! grep -q 'false|"") AUTO_RECONCILE="none"' "$SCRIPT"; then
  fail "Normalization block does not map 'false' / empty -> 'none'"
fi
pass "Normalization maps 'false' / empty -> 'none'"

# --- 3. The drift loop has the new elif [[ "$LAST_CHECK_RESULT" == PRESENT* ]] branch
if ! grep -q 'elif \[\[ "\$LAST_CHECK_RESULT" == PRESENT\* \]\]; then' "$SCRIPT"; then
  fail "Missing elif LAST_CHECK_RESULT == PRESENT* branch in drift loop"
fi
pass "Drift loop has elif LAST_CHECK_RESULT == PRESENT* branch"

# --- 4. The drift loop's import-emission line uses PRESENT* glob match
# (already covered by #3, but double-check the glob specifically)
if ! grep -q 'PRESENT\*' "$SCRIPT"; then
  fail "No PRESENT* glob match found in audit.sh"
fi
pass "PRESENT* glob match found in audit.sh"

# --- 5. The action's outputs include import_manifest_path and import_count
if ! grep -q '^  import_manifest_path:' "$ACTION"; then
  fail "Missing output 'import_manifest_path'"
fi
pass "Output 'import_manifest_path' declared"

if ! grep -q '^  import_count:' "$ACTION"; then
  fail "Missing output 'import_count'"
fi
pass "Output 'import_count' declared"

# Ensure the outputs reference steps.audit.outputs
if ! grep -A 2 '^  import_manifest_path:' "$ACTION" | grep -q 'steps.audit.outputs.import_manifest_path'; then
  fail "import_manifest_path output does not reference steps.audit.outputs"
fi
pass "import_manifest_path references steps.audit.outputs"

if ! grep -A 2 '^  import_count:' "$ACTION" | grep -q 'steps.audit.outputs.import_count'; then
  fail "import_count output does not reference steps.audit.outputs"
fi
pass "import_count references steps.audit.outputs"

# --- 6. The action initializes IMPORT_MANIFEST=$(mktemp) before the loop
if ! grep -q 'IMPORT_MANIFEST=\$(mktemp)' "$SCRIPT"; then
  fail "Missing IMPORT_MANIFEST=\$(mktemp) initialization"
fi
pass "IMPORT_MANIFEST initialized with mktemp"

# Also verify IMPORT_COUNT and IMPORT_ENTRIES are initialized
if ! grep -q 'IMPORT_COUNT=0' "$SCRIPT"; then
  fail "Missing IMPORT_COUNT=0 initialization"
fi
pass "IMPORT_COUNT=0 initialized"

if ! grep -q 'IMPORT_ENTRIES=""' "$SCRIPT"; then
  fail "Missing IMPORT_ENTRIES=\"\" initialization"
fi
pass "IMPORT_ENTRIES=\"\" initialized"

# --- 7. The stale-branch uses absent/both instead of true
if grep -q 'AUTO_RECONCILE == "true"' "$ACTION"; then
  fail "Old boolean AUTO_RECONCILE == 'true' still present (should use absent/both)"
fi
pass "Stale branch uses absent/both instead of true"

# --- 8. The new output writes exist in the run block
if ! grep -q 'echo "import_manifest_path=.*\$GITHUB_OUTPUT"' "$SCRIPT"; then
  fail "Missing GITHUB_OUTPUT write for import_manifest_path"
fi
pass "GITHUB_OUTPUT write for import_manifest_path found"

if ! grep -q 'echo "import_count=.*\$GITHUB_OUTPUT"' "$SCRIPT"; then
  fail "Missing GITHUB_OUTPUT write for import_count"
fi
pass "GITHUB_OUTPUT write for import_count found"

# --- 9. Backward-compat warning uses 'none' instead of 'true'
if ! grep -q '\$AUTO_RECONCILE" == "none"' "$SCRIPT"; then
  fail "Backward-compat drift warning does not check against 'none'"
fi
pass "Backward-compat drift warning checks against 'none'"

echo ""
echo "✅ All auto_reconcile mode assertions passed."
