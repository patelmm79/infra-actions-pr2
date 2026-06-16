#!/usr/bin/env bash
# Validate the reusable-hetzner-terraform-apply workflow file is well-formed.
# This is a static check — it doesn't actually call any Hetzner APIs.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-hetzner-terraform-apply.yml"

fail() { echo "::error::$1"; exit 1; }
pass() { echo "✅  $1"; }

# --- 1. File exists and is valid YAML
[ -f "$WORKFLOW" ] || fail "Workflow file not found: $WORKFLOW"
python3 -c "import yaml; yaml.safe_load(open('$WORKFLOW'))" || fail "YAML parse error"
pass "Workflow parses as valid YAML"

# --- 2. workflow_call trigger (this is a reusable, not a standalone)
if ! grep -qE "^\s*on:" "$WORKFLOW"; then
  fail "Missing on: trigger"
fi
if ! grep -q "workflow_call" "$WORKFLOW"; then
  fail "Missing workflow_call trigger (not a reusable)"
fi
pass "Has workflow_call trigger"

# --- 3. Required inputs are declared
for input in action environment tf_state_bucket tf_state_key hcx_storage_url server_name hetzner_ssh_key_name; do
  if ! grep -qE "^\s+${input}:" "$WORKFLOW"; then
    fail "Missing required input: $input"
  fi
done
pass "All required inputs declared"

# --- 4. Required secrets are declared
for secret in HETZNER_API_TOKEN HCX_ACCESS_KEY HCX_SECRET_KEY SSH_PRIVATE_KEY; do
  if ! grep -qE "^\s+${secret}:" "$WORKFLOW"; then
    fail "Missing required secret: $secret"
  fi
done
pass "All required secrets declared"

# --- 5. Outputs are surfaced (caller reads these)
for output in deployed server_ip server_id; do
  if ! grep -qE "^\s+${output}:" "$WORKFLOW"; then
    fail "Missing output: $output"
  fi
done
pass "All required outputs surfaced"

# --- 6. Hetzner-specific seams are present (for future v3 extraction)
# These comments mark the cross-provider structure that a v3 would extract.
if ! grep -qE "Hetzner-specific" "$WORKFLOW"; then
  fail "Missing Hetzner-specific seam comments (v3 needs these to know what to extract)"
fi
pass "Hetzner-specific seams documented for v3"

# --- 7. Required GitHub Actions permissions
if ! grep -q "id-token: write" "$WORKFLOW"; then
  fail "Missing 'id-token: write' permission (needed for OIDC)"
fi
pass "id-token: write permission declared"

echo ""
echo "🎉 All checks passed for reusable-hetzner-terraform-apply.yml"
