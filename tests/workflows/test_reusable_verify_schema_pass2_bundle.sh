#!/usr/bin/env bash
# =============================================================================
# Regression tests for reusable-verify-schema.yml Pass 2 bundle construction.
#
# The bug being guarded against (2026-06-25, issue #1018 in
# DarojaAI/rag_research_tool):
#   PR #187 (commit 573bc08b, 2026-06-21) introduced the bundle:b64:
#   sentinel for the Pass 2 bundle but shipped the raw $B64 (the SQL
#   queries base64-encoded) instead of $BUNDLE_STR (the bash-loop script
#   base64-encoded). The vpc-runner ENTRYPOINT decodes the sentinel
#   payload to /tmp/bundle.sh and runs `bash /tmp/bundle.sh`, so the
#   decoded content must be a shell script. The bug shipped raw SQL,
#   producing the "SELECT: command not found" signature at /tmp/bundle.sh
#   lines 1-N (bash can't execute SQL).
#
# The fix:
#   The BUNDLE= line now ships $BUNDLE_STR (the bash loop script) through
#   the sentinel, not raw $B64 (the raw SQL). The decoded bundle is
#   once again a shell script that reads /tmp/validations.txt and runs
#   psql per query, emitting VERIFY_RESULT lines for the GHA aggregate
#   step to parse.
#
# These tests assert the fix is in place and that the original broken
# pattern is gone. They assert the textual shape of the workflow file
# (full workflow execution requires a real Postgres + Cloud Run Job
# environment).
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-verify-schema.yml"

PASS=0
FAIL=0

assert() {
  local desc="$1"
  local cmd="$2"
  if eval "$cmd" >/dev/null 2>&1; then
    echo "  ✅ $desc"
    PASS=$((PASS + 1))
  else
    echo "  ❌ $desc"
    echo "     CMD: $cmd"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== Assertion 1: BUNDLE_STR_B64 line is present ==="
assert "BUNDLE_STR_B64 base64-encodes BUNDLE_STR (not raw B64)" \
  "grep -q 'BUNDLE_STR_B64=\$(printf .%s. \"\\\$BUNDLE_STR\" | base64 -w0)' '$WORKFLOW'"

echo "=== Assertion 2: BUNDLE line uses BUNDLE_STR_B64 (not raw B64) ==="
assert "BUNDLE line uses BUNDLE_STR_B64 in the sentinel payload" \
  "grep -q 'jq -nc --arg s \"bundle:b64:\$BUNDLE_STR_B64\"' '$WORKFLOW'"

echo "=== Assertion 3: bug pattern (bundle:b64:\$B64) is GONE ==="
assert "old broken pattern bundle:b64:\$B64 is NOT present" \
  "! grep -q 'jq -nc --arg s \"bundle:b64:\$B64\"' '$WORKFLOW'"

echo "=== Assertion 4: FIX comment references issue #1018 ==="
assert "FIX comment cites issue #1018 in rag_research_tool" \
  "grep -q 'issue #1018' '$WORKFLOW'"

echo "=== Assertion 5: FIX comment references PR #187 ==="
assert "FIX comment cites PR #187 and commit 573bc08b" \
  "grep -q 'PR #187' '$WORKFLOW' && grep -q '573bc08b' '$WORKFLOW'"

echo "=== Assertion 6: workflow still emits BUNDLE_STR (was already correct) ==="
assert "BUNDLE_STR= line is still present" \
  "grep -q 'BUNDLE_STR=\$(printf' '$WORKFLOW'"

echo "=== Assertion 7: workflow still emits args=\$BUNDLE to GITHUB_OUTPUT ==="
assert "args=\$BUNDLE line is still present" \
  "grep -q 'args=\$BUNDLE' '$WORKFLOW' && grep -q 'echo \"args=\$BUNDLE\" >>' '$WORKFLOW' || grep -q 'echo \"args=\$BUNDLE\" >>' '$WORKFLOW'"

echo
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
echo "========================================"

exit "$FAIL"
