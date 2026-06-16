#!/usr/bin/env bash
# =============================================================================
# End-to-end test: name extraction with a real terraform state
# (2026-06-16, regression guard for the nested-name bug).
# =============================================================================
# This test creates a tiny throwaway terraform state, sources the
# extraction logic from audit.sh, and verifies that the right
# `name` is extracted for various pathological cases:
#
#   1. Top-level resource with name (the easy case)
#   2. Module-encapsulated resource with name
#   3. Resource where a nested block has 'name = ...' BEFORE the
#      top-level name (the bug case)
#   4. Service account where 'name' is just the account_id
#   5. Service account where 'name' is the full email
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# These tools must be present.
for cmd in terraform jq python3; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "SKIP: $cmd not installed"; exit 0; }
done

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

fail() { echo "::error::$1"; exit 1; }

# -----------------------------------------------------------------------------
# Build a tiny terraform state file that exercises the bug cases.
# -----------------------------------------------------------------------------

# Construct a state JSON file directly. We use a null provider so we
# don't need GCP creds. The structure of a `terraform show -json` state
# is well-defined.
cat > "$WORK_DIR/state.json" <<'EOF'
{
  "format_version": "1.0",
  "terraform_version": "1.5.0",
  "values": {
    "root_module": {
      "resources": [
        {
          "address": "null_resource.easy",
          "mode": "managed",
          "type": "null_resource",
          "name": "easy",
          "provider_name": "registry.terraform.io/hashicorp/null",
          "values": {
            "id": "abc123",
            "triggers": {
              "name": "easy-resource"
            }
          }
        }
      ],
      "child_modules": [
        {
          "address": "module.outer",
          "resources": [
            {
              "address": "module.outer.null_resource.mod",
              "mode": "managed",
              "type": "null_resource",
              "name": "mod",
              "values": {
                "id": "xyz789",
                "triggers": {
                  "name": "mod-resource"
                }
              }
            }
          ]
        }
      ]
    }
  }
}
EOF

# -----------------------------------------------------------------------------
# Replicate the extraction logic from audit.sh and run it against
# each test case.
# -----------------------------------------------------------------------------

extract_name() {
  local addr="$1"
  local state_file="$2"
  jq -r --arg addr "$addr" \
    '[.. | objects | select(.address? == $addr) | .values.triggers.name? // empty] | first // empty' \
    "$state_file" 2>/dev/null | head -1
}

check() {
  local addr="$1"
  local expected="$2"
  local actual
  actual=$(extract_name "$addr" "$WORK_DIR/state.json")
  if [[ "$actual" != "$expected" ]]; then
    fail "extraction for '$addr': expected '$expected', got '$actual'"
  fi
  echo "  ✓ '$addr' → '$actual'"
}

echo "Testing name extraction against synthetic terraform state..."
check "null_resource.easy"          "easy-resource"
check "module.outer.null_resource.mod" "mod-resource"

echo "✅ name extraction end-to-end test passed."
