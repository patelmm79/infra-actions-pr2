#!/usr/bin/env bash
# =============================================================================
# Regression tests for reusable-sync-environment-options.yml permissions
# and security guards.
#
# The bug being guarded against (2026-06-25, DarojaAI/rag_research_tool
# run 28182646957):
#   The reusable workflow had only `contents: write` permission and shipped
#   the raw 403 JSON body (from a failed `gh api` env-list call) verbatim
#   into the YAML OPTIONS_BLOCK, which then got embedded as a YAML list
#   item in workflow files. Additionally, the workflow attempted to
#   direct-push to main, which is rejected by the repo rule "Changes
#   must be made through a pull request".
#
# The fix:
#   - Update the github-token secret description to require workflows:write
#     (PAT/GitHub-App scope, not available to GITHUB_TOKEN) and
#     environments:read.
#   - Capture stderr separately from `gh api`, fail loudly on non-zero
#     exit, fall back to default-env on failure.
#   - Reject any env name with JSON braces, double quotes, or backslashes
#     before letting it into OPTIONS_BLOCK (defense-in-depth against the
#     403-leak case).
#   - Convert the commit step from direct-push to peter-evans/create-pull-request
#     to satisfy the "Changes must be made through a pull request" repo rule.
#
# These tests assert the textual shape of the workflow file (full workflow
# execution requires a real repo with environments, gh CLI, and `gh api`
# access).
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-sync-environment-options.yml"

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

echo "=== Assertion 1: github-token secret description mentions workflows:write ==="
assert "github-token description requires workflows:write scope" \
  "grep -q 'workflows:write' '$WORKFLOW'"

echo "=== Assertion 2: github-token secret description mentions environments:read ==="
assert "github-token description requires environments:read scope" \
  "grep -q 'environments:read' '$WORKFLOW'"

echo "=== Assertion 3: github-token description notes GITHUB_TOKEN is insufficient ==="
assert "github-token description warns that GITHUB_TOKEN is insufficient" \
  "grep -q 'GITHUB_TOKEN' '$WORKFLOW' && grep -q 'PAT or GitHub App' '$WORKFLOW'"

echo "=== Assertion 4: gh api call captures stderr to a separate file ==="
assert "stderr is redirected to a tempfile (GH_API_STDERR)" \
  "grep -q 'GH_API_STDERR=\$(mktemp)' '$WORKFLOW'"

echo "=== Assertion 5: gh api call fails loudly on non-zero exit ==="
# Strip comment lines before checking for the legacy || true pattern
assert "gh api call uses if ! ... ; then form (no bare || true in code)" \
  "python3 -c \"
import sys
with open('$WORKFLOW') as f:
    code_lines = [l for l in f.read().splitlines() if not l.lstrip().startswith('#')]
has_if_not = any('if ! ENVS=' in l for l in code_lines)
has_or_true = any('|| true' in l for l in code_lines)
sys.exit(0 if (has_if_not and not has_or_true) else 1)
\""

echo "=== Assertion 6: OPTIONS_BLOCK rejects JSON-poisoned env names ==="
# Check that the grep pattern used to filter env names contains all three
# JSON-poison chars (brace, double-quote, backslash). Use a python check
# so the escaping is unambiguous.
assert "OPTIONS_BLOCK grep filter rejects braces, quotes, backslashes" \
  "python3 << 'PYEOF'
import re
with open('$WORKFLOW') as f:
    content = f.read()
m = re.search(r\"echo \\\"\\\$env\\\" \\\| grep -qE '(.+?)'\", content)
if not m:
    import sys; sys.exit(1)
pattern = m.group(1)
has_brace = '{' in pattern
has_quote = chr(34) in pattern
has_backslash = chr(92) in pattern
import sys; sys.exit(0 if (has_brace and has_quote and has_backslash) else 1)
PYEOF"

echo "=== Assertion 7: workflow uses peter-evans/create-pull-request (not direct git push) ==="
assert "uses peter-evans/create-pull-request@v6 instead of 'git push origin'" \
  "grep -q 'peter-evans/create-pull-request@v6' '$WORKFLOW' && ! grep -q 'git push origin' '$WORKFLOW'"

echo "=== Assertion 8: changed_files output is emitted from the Python step ==="
assert "changed_files heredoc output is written to GITHUB_OUTPUT" \
  "grep -q 'changed_files<<EOF' '$WORKFLOW'"

echo "=== Assertion 9: FIX comment references run 28182646957 ==="
assert "FIX comment cites run 28182646957 as the original reproduction" \
  "grep -q '28182646957' '$WORKFLOW'"

echo "=== Assertion 10: FIX comment mentions GITHUB_TOKEN limitation ==="
assert "FIX comment notes GITHUB_TOKEN cannot grant environments:read" \
  "grep -q 'GITHUB_TOKEN does NOT grant' '$WORKFLOW'"

echo
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
echo "========================================"

exit "$FAIL"
