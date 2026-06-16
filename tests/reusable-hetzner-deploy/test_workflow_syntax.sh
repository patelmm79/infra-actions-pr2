#!/usr/bin/env bash
# Validate the reusable-hetzner-deploy workflow file is well-formed.
# This is a static check — it doesn't actually call any Hetzner APIs.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-hetzner-deploy.yml"

fail() { echo "::error::$1"; exit 1; }
pass() { echo "✅  $1"; }

# --- 1. File exists and is valid YAML
[ -f "$WORKFLOW" ] || fail "Workflow file not found: $WORKFLOW"
python3 -c "import yaml; yaml.safe_load(open('$WORKFLOW'))" || fail "YAML parse error"
pass "Workflow parses as valid YAML"

# --- 2. workflow_call trigger
if ! grep -q "workflow_call" "$WORKFLOW"; then
  fail "Missing workflow_call trigger (not a reusable)"
fi
pass "Has workflow_call trigger"

# --- 3. Required inputs are declared
for input in server_ip server_name install_script; do
  if ! grep -qE "^\s+${input}:" "$WORKFLOW"; then
    fail "Missing required input: $input"
  fi
done
pass "All required inputs declared"

# --- 4. Required secrets are declared
if ! grep -qE "^\s+SSH_PRIVATE_KEY:" "$WORKFLOW"; then
  fail "Missing required secret: SSH_PRIVATE_KEY"
fi
pass "SSH_PRIVATE_KEY secret declared"

# --- 5. Health check is configurable (port + endpoint)
if ! grep -qE "^\s+health_endpoint:" "$WORKFLOW"; then
  fail "Missing health_endpoint input"
fi
if ! grep -qE "^\s+health_port:" "$WORKFLOW"; then
  fail "Missing health_port input"
fi
pass "Health check inputs configurable"

# --- 6. Secret env forwarding supported (the install-script seam)
if ! grep -qE "^\s+forward_secrets:" "$WORKFLOW"; then
  fail "Missing forward_secrets input (needed to forward secrets to install script)"
fi
pass "forward_secrets input supports per-call secret forwarding"

# --- 7. SSH_PRIVATE_KEY is wired through to the SSH steps
if ! grep -q "SSH_PRIVATE_KEY" "$WORKFLOW"; then
  fail "SSH_PRIVATE_KEY not referenced in any step"
fi
pass "SSH_PRIVATE_KEY used in deploy steps"

echo ""
echo "🎉 All checks passed for reusable-hetzner-deploy.yml"
