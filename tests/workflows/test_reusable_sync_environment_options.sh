#!/usr/bin/env bash
# =============================================================================
# Regression tests for reusable-sync-environment-options.yml.
#
# The bug being guarded against (2026-06-18, issue #167):
#   The reusable wrote `json_array` to $GITHUB_OUTPUT as a single-line
#   `key=value` pair, but the value contained embedded newlines (the JSON
#   array has one entry per environment + an empty trailing element from
#   the input newline). The runner rejects this with:
#     ##[error]Unable to process file command 'output' successfully.
#     ##[error]Invalid format '  "prod"'
#   This breaks the workflow for any consumer that has ≥1 environment
#   configured.
#
# The fix:
#   Output `json_array` as a heredoc-delimited GITHUB_OUTPUT value, matching
#   the pattern the same step already uses for `options_block`. Embedded
#   newlines now survive intact and the runner accepts the value.
#
# These tests assert the fix is in place and that the original broken
# pattern is gone. They do NOT exercise the full workflow (that needs a
# real repo with environments and `gh api` access); they assert the
# textual shape of the workflow file.
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-sync-environment-options.yml"

PASS=0
FAIL=0

assert() {
  local msg="$1"
  local cmd="$2"
  if bash -c "$cmd" >/dev/null 2>&1; then
    echo "  ✅ $msg"
    PASS=$((PASS + 1))
  else
    echo "  ❌ $msg"
    FAIL=$((FAIL + 1))
  fi
}

[[ -f "$WORKFLOW" ]] || { echo "::error::Workflow file not found at $WORKFLOW"; exit 1; }

# ----------------------------------------------------------------------------
# Locate the "Fetch environments" step's run-block by line range, so we can
# grep inside just that block (the file has multiple `run: |` blocks).
# ----------------------------------------------------------------------------
FETCH_RUN_LINE=$(grep -n "^        run: |" "$WORKFLOW" | head -1 | cut -d: -f1)
NEXT_STEP_LINE=$(awk -v start="$FETCH_RUN_LINE" 'NR > start && /^      - name:/{print NR; exit}' "$WORKFLOW")
STEP_BODY=$(sed -n "$((FETCH_RUN_LINE + 1)),$((NEXT_STEP_LINE - 1))p" "$WORKFLOW")
export STEP_BODY

# ----------------------------------------------------------------------------
# Shape: file exists, workflow_call declared, expected inputs declared.
# ----------------------------------------------------------------------------
echo "=== Assertion 1: workflow file exists ==="
assert "workflow file exists" "test -f $WORKFLOW"

echo ""
echo "=== Assertion 2: workflow has on: workflow_call ==="
assert "on: workflow_call is declared" "grep -q 'workflow_call:' $WORKFLOW"

echo ""
echo "=== Assertion 3: required inputs declared ==="
for input in workflow-files input-name default-env branch; do
  assert "input '${input}' is declared" "grep -qE '^      ${input}:' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# Regression: json_array GITHUB_OUTPUT writing. Pre-fix used a single-line
# `key=value` form which the runner rejects when the value has embedded
# newlines. Post-fix uses a heredoc.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 4: pre-fix single-line json_array write is GONE ==="
assert "no single-line json_array GITHUB_OUTPUT write" \
  "! printf '%s\n' \"\$STEP_BODY\" | grep -qE '^[[:space:]]*echo \"json_array=.*\" >> \"\\\$GITHUB_OUTPUT\"'"

echo ""
echo "=== Assertion 5: post-fix heredoc json_array write is PRESENT ==="
assert "heredoc marker json_array<<EOF is present" \
  "printf '%s\n' \"\$STEP_BODY\" | grep -q 'echo \"json_array<<EOF\"'"
assert "heredoc closing EOF marker is present (after json_array)" \
  "printf '%s\n' \"\$STEP_BODY\" | grep -q 'echo \"EOF\"' && printf '%s\n' \"\$STEP_BODY\" | grep -q 'json_array<<EOF'"
assert "json_array block is wrapped in { ... } >> \$GITHUB_OUTPUT" \
  "printf '%s\n' \"\$STEP_BODY\" | grep -B1 'json_array<<EOF' | grep -q '{'"

# ----------------------------------------------------------------------------
# Sanity: the existing options_block heredoc is untouched.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 6: sibling options_block heredoc still works ==="
assert "options_block<<EOF marker still present" \
  "printf '%s\n' \"\$STEP_BODY\" | grep -q 'options_block<<EOF'"

# ----------------------------------------------------------------------------
# Comment / intent: the file should reference the issue so future maintainers
# know why the heredoc form is required.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 7: file references issue #167 ==="
assert "issue #167 is referenced in the workflow" \
  "grep -qE '#167|issue 167' $WORKFLOW"

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
echo ""
echo "==============================="
echo "  Passed: $PASS"
echo "  Failed: $FAIL"
echo "==============================="
if [[ $FAIL -gt 0 ]]; then
  exit 1
fi
