#!/usr/bin/env bash
set -uo pipefail

ACT_DIR="tool/terraform/import"
ACTION_YAML="$ACT_DIR/action.yml"
IMPORT_SH="$ACT_DIR/import.sh"
PASS=0
FAIL=0

assert() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✓ $msg"
    PASS=$((PASS + 1))
  else
    echo "  ✗ $msg"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== Assertion 1: action.yml exists and has correct name ==="
assert "action.yml exists" test -f "$ACTION_YAML"
assert "name is 'Terraform Import'" grep -q "name: 'Terraform Import'" "$ACTION_YAML"

echo "=== Assertion 2: action.yml declares correct inputs ==="
assert "terraform_dir input is declared" grep -q 'terraform_dir:' "$ACTION_YAML"
assert "terraform_dir is required" grep -A3 'terraform_dir:' "$ACTION_YAML" | grep -q 'required: true'
assert "manifest_path input is declared" grep -q 'manifest_path:' "$ACTION_YAML"
assert "manifest_path is required" grep -A3 'manifest_path:' "$ACTION_YAML" | grep -q 'required: true'
assert "fail_on_error input is declared" grep -q 'fail_on_error:' "$ACTION_YAML"
assert "fail_on_error default is 'true'" grep -A3 'fail_on_error:' "$ACTION_YAML" | grep -q "default: 'true'"

echo "=== Assertion 3: action.yml declares correct outputs ==="
assert "imported_count output is declared" grep -q 'imported_count:' "$ACTION_YAML"
assert "failed_count output is declared" grep -q 'failed_count:' "$ACTION_YAML"
assert "import_results_path output is declared" grep -q 'import_results_path:' "$ACTION_YAML"

echo "=== Assertion 4: action.yml runs import.sh as a composite step ==="
assert "runs using composite" grep -q "using: 'composite'" "$ACTION_YAML"
assert "runs import.sh" grep -q "import.sh" "$ACTION_YAML"
assert "env MANIFEST_PATH is passed" grep -q 'MANIFEST_PATH:' "$ACTION_YAML"
assert "env TERRAFORM_DIR is passed" grep -q 'TERRAFORM_DIR:' "$ACTION_YAML"
assert "env FAIL_ON_ERROR is passed" grep -q 'FAIL_ON_ERROR:' "$ACTION_YAML"

echo "=== Assertion 5: import.sh exists and is executable ==="
assert "import.sh exists" test -f "$IMPORT_SH"
assert "import.sh is executable" test -x "$IMPORT_SH"

echo "=== Assertion 6: import.sh reads MANIFEST_PATH from env ==="
assert "MANIFEST_PATH is read from env" grep -q 'MANIFEST_PATH="\${MANIFEST_PATH:-}"' "$IMPORT_SH"

echo "=== Assertion 7: import.sh skips comments and blank lines ==="
assert "skips comments and blank lines" grep -q "grep -v -E" "$IMPORT_SH"
assert "strips carriage returns" grep -q "sed 's/\\\\r" "$IMPORT_SH"

echo "=== Assertion 8: import.sh exits 0 when manifest is empty/comment-only ==="
assert "exits 0 for empty manifest" grep -q 'exit 0' "$IMPORT_SH"
assert "handles empty manifest with notice" grep -q "::notice::Manifest is empty" "$IMPORT_SH"
assert "sets imported_count=0 for empty manifest" grep -q '"imported_count=0" >>' "$IMPORT_SH"
assert "sets failed_count=0 for empty manifest" grep -q '"failed_count=0" >>' "$IMPORT_SH"

echo "=== Assertion 9: import.sh writes counts to GITHUB_OUTPUT ==="
assert "writes imported_count to GITHUB_OUTPUT" grep -q '"imported_count=\$IMPORTED" >> "\$GITHUB_OUTPUT"' "$IMPORT_SH"
assert "writes failed_count to GITHUB_OUTPUT" grep -q '"failed_count=\$FAILED" >> "\$GITHUB_OUTPUT"' "$IMPORT_SH"

echo "=== Assertion 10: import.sh writes a CSV with correct header ==="
assert "CSV header is status,address,gcp_id,error" grep -q '"status,address,gcp_id,error"' "$IMPORT_SH"
assert "writes results path to GITHUB_OUTPUT" grep -q '"import_results_path=\$RESULTS" >> "\$GITHUB_OUTPUT"' "$IMPORT_SH"

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
echo "========================================"

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
