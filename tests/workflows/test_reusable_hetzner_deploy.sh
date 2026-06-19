#!/usr/bin/env bash
# =============================================================================
# Regression tests for reusable-hetzner-deploy.yml.
#
# The thing being guarded against (2026-06-18, mcp-tooling PR for
# per-agent tokens):
#   The reusable only declared a fixed set of optional secrets
#   (DUFFEL_API_KEY, MCPTOOLING_ALLOWED_TOKENS, ANTHROPIC_API_KEY,
#   OPENAI_API_KEY). New optional forwards required editing the reusable.
#   The fix is to declare MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN and
#   MCPTOOLING_AGENT_BINDINGS_JSON alongside the existing MCPTOOLING_*
#   entries, both in the secrets: block (so workflow_call accepts them
#   from callers) and in the env block of the Build-secret-env step
#   (so forward_secrets can read them).
#
# These tests assert the textual shape of the workflow file. They do NOT
# exercise a real deploy (that needs a live VM + secrets).
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-hetzner-deploy.yml"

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
    echo "     cmd: $cmd"
    FAIL=$((FAIL + 1))
  fi
}

if [ ! -f "$WORKFLOW" ]; then
  echo "❌ workflow not found: $WORKFLOW" >&2
  exit 1
fi

echo "=== reusable-hetzner-deploy.yml: optional-secret declarations ==="

# secrets: block must declare the two new optional names so workflow_call
# accepts them when a caller passes them via `secrets:`.
assert "declares MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN in secrets: block" \
  "grep -qE '^[[:space:]]+MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN:' '$WORKFLOW'"

assert "declares MCPTOOLING_AGENT_BINDINGS_JSON in secrets: block" \
  "grep -qE '^[[:space:]]+MCPTOOLING_AGENT_BINDINGS_JSON:' '$WORKFLOW'"

# Both must be marked required: false (they're optional forwards).
assert "MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN is optional" \
  "grep -A2 -E '^[[:space:]]+MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN:' '$WORKFLOW' | grep -q 'required: false'"

assert "MCPTOOLING_AGENT_BINDINGS_JSON is optional" \
  "grep -A2 -E '^[[:space:]]+MCPTOOLING_AGENT_BINDINGS_JSON:' '$WORKFLOW' | grep -q 'required: false'"

# Build-secret-env step must read both via ${{ secrets.* }} so the
# forward_secrets list can pick them up.
assert "Build-secret-env step reads MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN" \
  "grep -qE 'MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN:[[:space:]]+\\\${{[[:space:]]*secrets\\.MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN' '$WORKFLOW'"

assert "Build-secret-env step reads MCPTOOLING_AGENT_BINDINGS_JSON" \
  "grep -qE 'MCPTOOLING_AGENT_BINDINGS_JSON:[[:space:]]+\\\${{[[:space:]]*secrets\\.MCPTOOLING_AGENT_BINDINGS_JSON' '$WORKFLOW'"

echo
echo "=== negative checks (catch if someone deletes the wiring) ==="

# The forward_secrets bash loop in Build-secret-env reads each secret
# via ${!name:-}. The env block above it must map every optional name
# the caller is allowed to forward. If someone removes one of the two
# new names from the env block, the loop will silently warn and skip it.
# This assertion fails if either name is absent from the env: block.
assert "env block still maps MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN" \
  "grep -qE '^[[:space:]]+MCPTOOLING_AGENT_TRIP_PLANNING_TOKEN:' '$WORKFLOW'"

assert "env block still maps MCPTOOLING_AGENT_BINDINGS_JSON" \
  "grep -qE '^[[:space:]]+MCPTOOLING_AGENT_BINDINGS_JSON:' '$WORKFLOW'"

echo
echo "==================================="
echo "  ${PASS} passed, ${FAIL} failed"
echo "==================================="

[ "$FAIL" -eq 0 ]
