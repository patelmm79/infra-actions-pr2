#!/usr/bin/env bash
# =============================================================================
# PR #4: Test reusable-tf-self-heal workflow orchestrates pre-flight + import.
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-tf-self-heal.yml"

PASS=0
FAIL=0

assert() {
  local msg="$1"
  shift
  if "$@"; then
    echo "  ✅ $msg"
    PASS=$((PASS + 1))
  else
    echo "  ❌ $msg"
    FAIL=$((FAIL + 1))
  fi
}

[[ -f "$WORKFLOW" ]] || { echo "::error::Workflow file not found at $WORKFLOW"; exit 1; }

echo "=== Assertion 1: workflow file exists ==="
assert "workflow file exists" test -f "$WORKFLOW"

echo ""
echo "=== Assertion 2: workflow has on: workflow_call ==="
assert "on: workflow_call is declared" grep -q 'workflow_call:' "$WORKFLOW"

echo ""
echo "=== Assertion 3: all required inputs declared ==="
for input in terraform_dir environment project_id region; do
  assert "input '${input}' is declared" grep -q "^      ${input}:" "$WORKFLOW"
  assert "input '${input}' is required" grep -A3 "^      ${input}:" "$WORKFLOW" | grep -q 'required: true'
done

assert "input auto_reconcile is declared" grep -q "^      auto_reconcile:" "$WORKFLOW"
assert "input auto_reconcile default is 'none'" grep -A4 "^      auto_reconcile:" "$WORKFLOW" | grep -q "default: 'none'"

assert "input critical_resources is declared" grep -q "^      critical_resources:" "$WORKFLOW"
assert "input critical_resources default is ''" grep -A4 "^      critical_resources:" "$WORKFLOW" | grep -q "default: ''"

assert "input wif_provider is declared" grep -q "^      wif_provider:" "$WORKFLOW"
assert "input wif_service_account is declared" grep -q "^      wif_service_account:" "$WORKFLOW"

echo ""
echo "=== Assertion 4: all outputs declared ==="
for output in drift_detected stale_count import_count imported_count failed_import_count plan_safe report_path import_results_path state_aligned; do
  assert "output '${output}' is declared" grep -q "^      ${output}:" "$WORKFLOW"
done

echo ""
echo "=== Assertion 5: self-heal job has correct steps ==="
assert "job named 'self-heal' exists" grep -q "^  self-heal:" "$WORKFLOW"

# Extract the steps block for the self-heal job
# Find lines between "steps:" and the next top-level key (two-space indent) or EOF
STEP_BLOCK=$(awk '/^    steps:/,/^[a-z]/ { if (/^[a-z]/) exit; print }' "$WORKFLOW")

assert "Checkout step exists" grep -q '^      - name: Checkout' "$WORKFLOW"
assert "Pre-flight drift detection step exists" grep -q '^      - name: Pre-flight drift detection' "$WORKFLOW"
assert "Import orphan resources step exists" grep -q '^      - name: Import orphan resources' "$WORKFLOW"
assert "Compute state_aligned step exists" grep -q '^      - name: Compute state_aligned' "$WORKFLOW"

echo ""
echo "=== Assertion 6: pre-flight and import steps use cross-repo refs (not local) ==="
# Use DarojaAI/infra-actions/tool/...@vX.Y.Z (NOT local ./tool/...) so
# the reusable workflow can be called from a different repo's workflow.
# Local paths resolve to the consumer's checkout, which doesn't have
# the action code. Discovered 2026-06-16 on the eai dispatch.
assert "pre-flight uses DarojaAI/infra-actions/tool/terraform/pre-flight@v1.20.1 (not local)" grep -A20 '^      - name: Pre-flight drift detection' "$WORKFLOW" | grep -q 'uses: DarojaAI/infra-actions/tool/terraform/pre-flight@v1.20.1'
assert "import uses DarojaAI/infra-actions/tool/terraform/import@v1.20.1 (not local)" grep -A20 '^      - name: Import orphan resources' "$WORKFLOW" | grep -q 'uses: DarojaAI/infra-actions/tool/terraform/import@v1.20.1'

echo ""
echo "=== Assertion 7: import step uses ./tool/terraform/import ==="
assert "import uses ./tool/terraform/import" grep -A20 '^      - name: Import orphan resources' "$WORKFLOW" | grep -q 'uses: ./tool/terraform/import'

echo ""
echo "=== Assertion 8: import step is gated on import_count ==="
assert "import step has if: condition on import_count" grep -A2 '^      - name: Import orphan resources' "$WORKFLOW" | grep -q 'import_count'

echo ""
echo "=== Assertion 9: permissions block includes id-token: write ==="
assert "permissions: contents: read exists" grep -A5 '^permissions:' "$WORKFLOW" | grep -q 'contents: read'
assert "permissions: id-token: write exists" grep -A5 '^permissions:' "$WORKFLOW" | grep -q 'id-token: write'
assert "permissions: actions: read exists" grep -A5 '^permissions:' "$WORKFLOW" | grep -q 'actions: read'

echo ""
echo "=== Assertion 10: Compute state_aligned emits true when no drift ==="
assert "state_aligned=true when no drift" grep -A30 '^      - name: Compute state_aligned' "$WORKFLOW" | grep -q 'echo "state_aligned=true"'

echo ""
echo "=== Assertion 11: Compute state_aligned emits false when imports failed ==="
assert "state_aligned=false when imports failed" grep -A30 '^      - name: Compute state_aligned' "$WORKFLOW" | grep -q 'echo "state_aligned=false"'

echo ""
echo "=== Assertion 12: import step has continue-on-error: true ==="
assert "import step has continue-on-error: true" grep -A25 '^      - name: Import orphan resources' "$WORKFLOW" | grep -q 'continue-on-error: true'

echo ""
echo "=== Assertion 13: pre-flight step has continue-on-error: true ==="
assert "pre-flight step has continue-on-error: true" grep -A25 '^      - name: Pre-flight drift detection' "$WORKFLOW" | grep -q 'continue-on-error: true'

echo ""
echo "=== Assertion 14: job outputs map to correct step outputs ==="
assert "drift_detected maps to preflight outputs" grep -q 'drift_detected: \${{ steps.preflight.outputs.drift_detected }}' "$WORKFLOW"
assert "stale_count maps to preflight outputs" grep -q 'stale_count: \${{ steps.preflight.outputs.stale_count }}' "$WORKFLOW"
assert "import_count maps to preflight outputs" grep -q 'import_count: \${{ steps.preflight.outputs.import_count }}' "$WORKFLOW"
assert "imported_count maps to import outputs" grep -q 'imported_count: \${{ steps.import.outputs.imported_count }}' "$WORKFLOW"
assert "failed_import_count maps to import outputs" grep -q 'failed_import_count: \${{ steps.import.outputs.failed_count }}' "$WORKFLOW"
assert "plan_safe maps to preflight outputs" grep -q 'plan_safe: \${{ steps.preflight.outputs.plan_safe }}' "$WORKFLOW"
assert "report_path maps to preflight outputs" grep -q 'report_path: \${{ steps.preflight.outputs.report_path }}' "$WORKFLOW"
assert "import_results_path maps to import outputs" grep -q 'import_results_path: \${{ steps.import.outputs.import_results_path }}' "$WORKFLOW"
assert "state_aligned maps to alignment outputs" grep -q 'state_aligned: \${{ steps.alignment.outputs.state_aligned }}' "$WORKFLOW"

echo ""
echo "=== Assertion 15: import step passes manifest_path from preflight ==="
assert "import step receives manifest_path from preflight" grep -A20 '^      - name: Import orphan resources' "$WORKFLOW" | grep -q 'manifest_path: \${{ steps.preflight.outputs.import_manifest_path }}'

echo ""
echo "========================================"
# 9. The workflow uploads the pre-flight report and import-results
# CSV as artifacts (so consumers that call this at the JOB level
# don't have to re-upload them — and so the artifacts are visible
# on the consuming workflow's run page, not just the inner reusable
# runner).
if grep -q 'name: Upload pre-flight report' "$WORKFLOW"; then
  assert "Workflow uploads pre-flight report as artifact" true
else
  assert "Workflow uploads pre-flight report as artifact" false
fi
if grep -q 'name: Upload import results' "$WORKFLOW"; then
  assert "Workflow uploads import results as artifact" true
else
  assert "Workflow uploads import results as artifact" false
fi
if grep -q 'actions/upload-artifact@v5' "$WORKFLOW"; then
  assert "Workflow uses upload-artifact@v5 (Node 24 native, not v4)" true
else
  assert "Workflow uses upload-artifact@v5 (Node 24 native, not v4)" false
fi

echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
echo "========================================"

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
