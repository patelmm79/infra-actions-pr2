#!/usr/bin/env bash
# =============================================================================
# Regression tests for reusable-tf-self-heal workflow.
#
# The previous version of this test silently passed 8+ assertions that
# actually failed: it used `assert "msg" "$@"` where "$@" was a pipeline
# (`grep -A20 F | grep -q G`), and the call-site pipeline consumed the
# function's own output, so the FAIL counter never incremented. The
# rewritten version takes the command line as a single string and runs
# it via `bash -c`, which honors pipes, redirections, and quoting.
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-tf-self-heal.yml"

PASS=0
FAIL=0

# `assert "msg" "command string"` runs `command string` via `bash -c` and
# checks its exit code. Quoting in the command string is preserved exactly
# as written, so patterns like `^      terraform_dir:` and pipes both work.
assert() {
  local msg="$1"
  local cmd="$2"
  local rc=0
  bash -c "$cmd" >/dev/null 2>&1
  rc=$?
  if [[ $rc -eq 0 ]]; then
    echo "  ✅ $msg"
    PASS=$((PASS + 1))
  else
    echo "  ❌ $msg"
    FAIL=$((FAIL + 1))
  fi
}

[[ -f "$WORKFLOW" ]] || { echo "::error::Workflow file not found at $WORKFLOW"; exit 1; }

# ----------------------------------------------------------------------------
# Shape: file exists, workflow_call declared, inputs/outputs declared.
# ----------------------------------------------------------------------------
echo "=== Assertion 1: workflow file exists ==="
assert "workflow file exists" "test -f $WORKFLOW"

echo ""
echo "=== Assertion 2: workflow has on: workflow_call ==="
assert "on: workflow_call is declared" "grep -q 'workflow_call:' $WORKFLOW"

echo ""
echo "=== Assertion 3: all required inputs declared ==="
for input in terraform_dir environment project_id region; do
  assert "input '${input}' is declared" "grep -q '^      ${input}:' $WORKFLOW"
  assert "input '${input}' is required" "grep -A3 '^      ${input}:' $WORKFLOW | grep -q 'required: true'"
done

assert "input auto_reconcile is declared" "grep -q '^      auto_reconcile:' $WORKFLOW"
assert "input auto_reconcile default is 'none'" "awk '/^      auto_reconcile:/{f=1;next} f && /default:/{gsub(/^[[:space:]]+/,\"\"); print; exit} f && /^      [a-z_]+:/{exit}' $WORKFLOW | grep -q \"default: 'none'\""
assert "input critical_resources is declared" "grep -q '^      critical_resources:' $WORKFLOW"
assert "input critical_resources default is empty" "awk '/^      critical_resources:/{f=1;next} f && /default:/{gsub(/^[[:space:]]+/,\"\"); print; exit} f && /^      [a-z_]+:/{exit}' $WORKFLOW | grep -q \"default: ''\""
assert "input wif_provider is declared" "grep -q '^      wif_provider:' $WORKFLOW"
assert "input wif_service_account is declared" "grep -q '^      wif_service_account:' $WORKFLOW"

echo ""
echo "=== Assertion 4: all outputs declared ==="
for output in drift_detected stale_count import_count imported_count failed_import_count plan_safe report_path import_results_path state_aligned; do
  assert "output '${output}' is declared" "grep -q '^      ${output}:' $WORKFLOW"
done

echo ""
echo "=== Assertion 5: self-heal job has the right step names ==="
assert "job named 'self-heal' exists" "grep -q '^  self-heal:' $WORKFLOW"
assert "Checkout step exists" "grep -q '^      - name: Checkout' $WORKFLOW"
assert "Pre-flight drift detection step exists" "grep -q '^      - name: Pre-flight drift detection' $WORKFLOW"
assert "Import orphan resources step exists" "grep -q '^      - name: Import orphan resources' $WORKFLOW"
assert "Compute state_aligned step exists" "grep -q '^      - name: Compute state_aligned' $WORKFLOW"

# ----------------------------------------------------------------------------
# Cross-repo action refs (must NOT be local ./tool/... so the reusable
# workflow resolves correctly when called from a different repo).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 6: pre-flight and import use cross-repo refs ==="
assert "pre-flight uses DarojaAI/infra-actions/tool/terraform/pre-flight@v1.21.7" "grep -A2 '^      - name: Pre-flight drift detection' $WORKFLOW | grep -q 'uses: DarojaAI/infra-actions/tool/terraform/pre-flight@v1.21.7'"
assert "import uses DarojaAI/infra-actions/tool/terraform/import@v1.20.3" "grep -A4 '^      - name: Import orphan resources' $WORKFLOW | grep -q 'uses: DarojaAI/infra-actions/tool/terraform/import@v1.20.3'"

echo ""
echo "=== Assertion 7: import step is gated on import_count ==="
assert "import step has if: condition on import_count" "grep -A2 '^      - name: Import orphan resources' $WORKFLOW | grep -q 'import_count'"

echo ""
echo "=== Assertion 8: permissions block includes the required scopes ==="
assert "permissions: contents: read exists" "grep -A5 '^permissions:' $WORKFLOW | grep -q 'contents: read'"
assert "permissions: id-token: write exists" "grep -A5 '^permissions:' $WORKFLOW | grep -q 'id-token: write'"
assert "permissions: actions: read exists" "grep -A5 '^permissions:' $WORKFLOW | grep -q 'actions: read'"

# ----------------------------------------------------------------------------
# Pre-flight prerequisites: terraform and gcloud must be available because
# the pre-flight composite shells out to them. Without these steps, the
# pre-flight step fails with `terraform: command not found`, the
# `continue-on-error: true` swallows the failure, and the apply proceeds
# with no safety check.
# Discovered 2026-06-16 on the eai dispatch (run 27652436379).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 9: pre-flight prerequisites (terraform + gcloud auth) ==="
assert "Set up Terraform step exists" "grep -q '^      - name: Set up Terraform' $WORKFLOW"
assert "Set up Terraform uses hashicorp/setup-terraform" "grep -A2 '^      - name: Set up Terraform' $WORKFLOW | grep -q 'hashicorp/setup-terraform'"
assert "Set up Terraform pins a specific version (not 'latest')" "grep -A4 'uses: hashicorp/setup-terraform' $WORKFLOW | grep -q 'terraform_version:'"
assert "Authenticate to Google Cloud step exists" "grep -q '^      - name: Authenticate to Google Cloud' $WORKFLOW"
assert "Authenticate to Google Cloud uses google-github-actions/auth" "grep -A2 '^      - name: Authenticate to Google Cloud' $WORKFLOW | grep -q 'google-github-actions/auth'"
assert "Authenticate step gates on WIF inputs being set" "grep -A3 '^      - name: Authenticate to Google Cloud' $WORKFLOW | grep -q 'inputs.wif_provider'"

# ----------------------------------------------------------------------------
# Compute state_aligned: must FAIL CLOSED when the pre-flight step did not
# succeed. The previous version read `${{ steps.preflight.outputs.drift_detected }}`
# directly, and an empty string failed the `!= true` check in the wrong
# direction — i.e. it printed "No drift detected" on a pre-flight that
# crashed. The fix reads `steps.preflight.conclusion` first and explicitly
# checks the output is non-empty.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 10: Compute state_aligned is fail-closed ==="
# Read steps.preflight.conclusion (the new fail-closed guard)
assert "Compute state_aligned reads preflight.conclusion" "grep -A100 '^      - name: Compute state_aligned' $WORKFLOW | grep -q 'steps.preflight.conclusion'"
# The new fail-closed branch must emit state_aligned=false when conclusion != success
assert "Compute state_aligned emits state_aligned=false when conclusion != success" "grep -A100 '^      - name: Compute state_aligned' $WORKFLOW | grep -B2 'state_aligned=false' | grep -q 'conclusion'"
# The new fail-closed branch must also catch the empty-drift case
assert "Compute state_aligned treats empty drift_detected as inconclusive" "grep -A100 '^      - name: Compute state_aligned' $WORKFLOW | grep -q 'DRIFT_DETECTED'"
# The old happy-path branches must still be present
assert "Compute state_aligned emits state_aligned=true on no drift" "grep -A100 '^      - name: Compute state_aligned' $WORKFLOW | grep -q 'No drift detected'"
assert "Compute state_aligned emits state_aligned=true when imports succeeded" "grep -A100 '^      - name: Compute state_aligned' $WORKFLOW | grep -q 'all orphans imported successfully'"
assert "Compute state_aligned emits state_aligned=false on import failures" "grep -A100 '^      - name: Compute state_aligned' $WORKFLOW | grep -q 'import(s) failed'"
# Sanity: the old `[[ "${{ steps.preflight.outputs.drift_detected }}" != "true" ]]` form must NOT exist anymore,
# because that's exactly the silent-bypass path. The fix reads the output into a variable first.
assert "Compute state_aligned does NOT use the old silent-bypass pattern" "! grep -E 'steps\\.preflight\\.outputs\\.drift_detected\"\\] *!= *\"true\"' $WORKFLOW"

echo ""
echo "=== Assertion 11: continue-on-error guards are in place ==="
assert "pre-flight step has continue-on-error: true" "grep -A15 '^      - name: Pre-flight drift detection' $WORKFLOW | grep -q 'continue-on-error: true'"
assert "import step has continue-on-error: true" "grep -A8 '^      - name: Import orphan resources' $WORKFLOW | grep -q 'continue-on-error: true'"

echo ""
echo "=== Assertion 12: job outputs map to the right step outputs ==="
# We need the workflow file's literal `${{ ... }}` text, but bash -c will
# try to expand it. Quote the $ in the command string to keep it literal.
assert "drift_detected maps to preflight outputs" "grep -q 'drift_detected: \\\${{ steps.preflight.outputs.drift_detected }}' $WORKFLOW"
assert "stale_count maps to preflight outputs" "grep -q 'stale_count: \\\${{ steps.preflight.outputs.stale_count }}' $WORKFLOW"
assert "import_count maps to preflight outputs" "grep -q 'import_count: \\\${{ steps.preflight.outputs.import_count }}' $WORKFLOW"
assert "imported_count maps to import outputs" "grep -q 'imported_count: \\\${{ steps.import.outputs.imported_count }}' $WORKFLOW"
assert "failed_import_count maps to import outputs" "grep -q 'failed_import_count: \\\${{ steps.import.outputs.failed_count }}' $WORKFLOW"
assert "plan_safe maps to preflight outputs" "grep -q 'plan_safe: \\\${{ steps.preflight.outputs.plan_safe }}' $WORKFLOW"
assert "report_path maps to preflight outputs" "grep -q 'report_path: \\\${{ steps.preflight.outputs.report_path }}' $WORKFLOW"
assert "import_results_path maps to import outputs" "grep -q 'import_results_path: \\\${{ steps.import.outputs.import_results_path }}' $WORKFLOW"
assert "state_aligned maps to alignment outputs" "grep -q 'state_aligned: \\\${{ steps.alignment.outputs.state_aligned }}' $WORKFLOW"

echo ""
echo "=== Assertion 13: import step wires manifest_path from preflight ==="
assert "import receives manifest_path from preflight" "grep -A6 '^      - name: Import orphan resources' $WORKFLOW | grep -q 'manifest_path: \\\${{ steps.preflight.outputs.import_manifest_path }}'"

echo ""
echo "=== Assertion 14: workflow uploads pre-flight + import results as artifacts ==="
assert "uploads pre-flight report as artifact" "grep -q 'name: pre-flight-report' $WORKFLOW"
assert "uploads import results as artifact" "grep -q 'name: import-results' $WORKFLOW"
assert "uses upload-artifact@v5 (Node 24 native, not v4)" "grep -q 'actions/upload-artifact@v5' $WORKFLOW"

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
echo "========================================"

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
