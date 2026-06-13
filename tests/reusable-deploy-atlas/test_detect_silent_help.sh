#!/usr/bin/env bash
# Tests for the "Detect silent-help failure" step in reusable-deploy-atlas.yml.
# Verifies the bash logic in isolation (without actually running the workflow).
# Run with: bash tests/reusable-deploy-atlas/test_detect_silent_help.sh
set -euo pipefail

TEST_DIR="$(mktemp -d)"
trap "rm -rf '$TEST_DIR'" EXIT

assert_exits_with() {
  local description="$1"
  local expected="$2"
  shift 2

  local log_content="$1"
  local atlas_log="$TEST_DIR/atlas.log"
  echo "$log_content" > "$atlas_log"

  # Replicate the step's logic
  local output exit_code=0
  output=$(
    if [ ! -f "$atlas_log" ]; then
      echo "::warning::atlas.log not found; skipping help-failure detection."
      exit 0
    fi
    if grep -q 'Use "atlas \[command\] --help"' "$atlas_log"; then
      echo "::error::Atlas CLI printed --help, which means it ran with no args."
      exit 1
    fi
    echo "::notice::No help-failure detected in atlas.log."
    exit 0
  ) || exit_code=$?

  if [ "$exit_code" = "$expected" ]; then
    echo "PASS: $description (exit=$exit_code)"
  else
    echo "FAIL: $description (expected exit=$expected, got $exit_code)"
    echo "  Output: $output"
    exit 1
  fi
}

# 1. atlas.log with the help text → should exit 1
assert_exits_with "atlas.log with help text triggers detection" 1 \
  "Manage your database schema as code
  atlas [command]
Available Commands:
  whoami      Show the current user and organization.
  migrate     Manage versioned migration files
Use \"atlas [command] --help\" for more information about a command."

# 2. atlas.log with normal atlas output → should exit 0
assert_exits_with "atlas.log with Migrating output passes" 0 \
  "2026-06-12T23:42:42Z INFO  Migrating to version 20250101000000
2026-06-12T23:42:43Z INFO  Migration completed"

# 3. Empty atlas.log → should exit 0
assert_exits_with "empty atlas.log passes" 0 \
  ""

# 4. atlas.log with a different error but not help text → should exit 0
assert_exits_with "atlas.log with non-help error passes" 0 \
  "2026-06-12T23:42:42Z ERROR connection refused
2026-06-12T23:42:42Z INFO Migration failed"

echo ""
echo "All tests passed."
