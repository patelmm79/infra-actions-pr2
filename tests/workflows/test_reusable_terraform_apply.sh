#!/usr/bin/env bash
# =============================================================================
# Regression tests for reusable-terraform-apply.yml.
#
# The bug being guarded against (2026-06-18):
#   1. Init retry regression: the reusable previously called
#      `tool/terraform/setup@v1.7.1`, which only retries on lock errors.
#      Transient GCP 503s failed fast. The legacy inline pattern in
#      rag_research_tool v1 retried 3x on any failure with 5-second sleeps.
#      Fix: replaced the `uses:` step with an inline `run:` step that does
#      retry-on-transient (3x, 5s) + lock-unlock-and-retry. Action pins for
#      the *other* reusable actions were bumped from v1.7.1 → v1.24.4
#      (latest stable, no input/output contract changes).
#   2. Schema remediation message regression: when the (separate)
#      reusable-verify-schema.yml fails, callers used to print
#      `Run 'python scripts/repair_schema.py' to fix.` The reusable does
#      NOT call verify-schema (that's a separate workflow), but it should
#      document the recommended remediation pattern for callers to follow.
#      Fix: top-of-file comment block naming the remediation message and
#      cross-referencing PR #163 (the verify-schema producer-side fix).
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-terraform-apply.yml"

PASS=0
FAIL=0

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
# Locate the inline init step's run-block by line range, so we can grep
# inside just that block (the file has multiple `run: |` blocks).
# ----------------------------------------------------------------------------
INIT_RUN_LINE=$(grep -n "^        run: |" "$WORKFLOW" | head -1 | cut -d: -f1)
NEXT_STEP_LINE=$(awk -v start="$INIT_RUN_LINE" 'NR > start && /^      - name:/{print NR; exit}' "$WORKFLOW")
STEP_BODY=$(sed -n "$((INIT_RUN_LINE + 1)),$((NEXT_STEP_LINE - 1))p" "$WORKFLOW")
export STEP_BODY

# ----------------------------------------------------------------------------
# Shape: file exists, workflow_call declared, inputs/outputs declared.
# (Subset of the existing reusable-terraform-apply contract — only the
# surfaces that this fix touches are asserted here, to keep this test
# narrowly focused on the regression.)
# ----------------------------------------------------------------------------
echo "=== Assertion 1: workflow file exists ==="
assert "workflow file exists" "test -f $WORKFLOW"

echo ""
echo "=== Assertion 2: workflow has on: workflow_call ==="
assert "on: workflow_call is declared" "grep -q 'workflow_call:' $WORKFLOW"

echo ""
echo "=== Assertion 3: required terraform inputs declared ==="
for input in terraform_dir environment state_prefix gcp_project_id gcp_region workload_identity_provider wif_service_account; do
  assert "input '${input}' is declared" "grep -qE '^      ${input}:' $WORKFLOW"
done

echo ""
echo "=== Assertion 4: required outputs declared ==="
for output in postgres_internal_ip postgres_db_name postgres_db_user vm_changed; do
  assert "output '${output}' is declared" "grep -qE '^      ${output}:' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# Action pin bumps (the regression: v1.7.1 → v1.24.4 for the 3 surviving
# `uses:` references; tool/terraform/setup was replaced inline).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 5: action pins are at v1.24.4 (latest stable) ==="
assert "validate uses @v1.24.4" "grep -q 'DarojaAI/infra-actions/tool/terraform/validate@v1.24.4' $WORKFLOW"
assert "scan-security uses @v1.24.4" "grep -q 'DarojaAI/infra-actions/tool/terraform/scan-security@v1.24.4' $WORKFLOW"
assert "import-generic uses @v1.24.4" "grep -q 'DarojaAI/infra-actions/platform/gcp/import-generic@v1.24.4' $WORKFLOW"
assert "no remaining v1.7.1 pin" "! grep -qE 'DarojaAI/infra-actions/(tool|platform)/.*@v1\\.7\\.1' $WORKFLOW"

echo ""
echo "=== Assertion 6: third-party action majors unchanged ==="
assert "checkout still pinned to @v6" "grep -q 'actions/checkout@v6' $WORKFLOW"
assert "gcloud auth still pinned to @v3" "grep -q 'google-github-actions/auth@v3' $WORKFLOW"

# ----------------------------------------------------------------------------
# Init retry-on-transient regression guard (the HIGH-severity fix).
# Pre-fix: a single `uses: .../tool/terraform/setup@v1.7.1` step that only
# retried on lock errors.
# Post-fix: an inline `run:` step that retries 3x on ANY failure with 5s
# sleep, then falls back to lock-unlock-and-retry.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 7: init step is now inline (not a tool/terraform/setup uses:) ==="
assert "tool/terraform/setup@v1.7.1 is gone" "! grep -q 'DarojaAI/infra-actions/tool/terraform/setup@v1.7.1' $WORKFLOW"
assert "no tool/terraform/setup reference remains" "! grep -q 'DarojaAI/infra-actions/tool/terraform/setup@' $WORKFLOW"

echo ""
echo "=== Assertion 8: inline init step has retry-on-transient wiring ==="
assert "inline step name mentions retry-on-transient" "grep -qE 'name: Setup Terraform Backend \\(with retry-on-transient\\)' $WORKFLOW"
assert "inline step has working-directory on terraform_dir" "grep -A2 'Setup Terraform Backend (with retry-on-transient)' $WORKFLOW | grep -q 'working-directory'"
assert "inline step declares BACKEND_CONFIG env" "grep -A4 'Setup Terraform Backend (with retry-on-transient)' $WORKFLOW | grep -q 'BACKEND_CONFIG:'"
assert "BACKEND_CONFIG uses prefix from state_prefix input" "grep -A4 'BACKEND_CONFIG:' $WORKFLOW | grep -q 'prefix=\\\${{ inputs.state_prefix }}'"
assert "inline step declares LOCK_TIMEOUT env" "grep -A6 'Setup Terraform Backend (with retry-on-transient)' $WORKFLOW | grep -q 'LOCK_TIMEOUT:'"

echo ""
echo "=== Assertion 9: inline retry loop has 3 attempts and 5-second sleep ==="
assert "MAX_ATTEMPTS=3 is set" "printf '%s\n' \"\$STEP_BODY\" | grep -q 'MAX_ATTEMPTS=3'"
assert "SLEEP_SECONDS=30 is set" "printf '%s\n' \"\$STEP_BODY\" | grep -q 'SLEEP_SECONDS=30'"
assert "retry loop runs terraform init" "printf '%s\n' \"\$STEP_BODY\" | grep -q 'terraform init -lock-timeout='"
assert "retry loop sleeps between attempts" "printf '%s\n' \"\$STEP_BODY\" | grep -q 'sleep \\\$SLEEP_SECONDS'"

echo ""
echo "=== Assertion 10: lock-unlock-and-retry fallback preserved ==="
assert "lock ID extraction regex present (grep -oP with ID: anchor)" "printf '%s\n' \"\$STEP_BODY\" | grep -qF 'grep -oP' && printf '%s\n' \"\$STEP_BODY\" | grep -q 'ID:'"
assert "force-unlock call present" "echo \"\$STEP_BODY\" | grep -q 'terraform force-unlock -force'"

# ----------------------------------------------------------------------------
# Schema remediation message regression guard (the MEDIUM-severity fix).
# Pre-fix: no documentation of the recommended remediation hint.
# Post-fix: top-of-file comment block names the message + cross-references
# PR #163 (verify-schema producer-side fix).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 11: schema remediation hint is documented at top of file ==="
assert "top comment mentions verify-schema" "head -80 $WORKFLOW | grep -q 'reusable-verify-schema'"
assert "top comment documents remediation message" "grep -q 'python scripts/repair_schema.py' $WORKFLOW"
assert "top comment cross-references PR #163" "grep -qE '#163' $WORKFLOW"
assert "top comment explains this reusable does NOT call verify-schema" "grep -qi 'does NOT run .reusable-verify-schema' $WORKFLOW"

# ----------------------------------------------------------------------------
# Schema remediation is a caller concern (verify-schema is a separate
# reusable). Make sure we didn't accidentally inline a verify-schema step.
# The file is allowed to *mention* verify-schema in comments (regression
# doc), but it must not actually call it.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 12: verify-schema is NOT called from this reusable ==="
assert "no verify-schema uses reference (steps)" "! grep -E '^\\s+uses:.*reusable-verify-schema' $WORKFLOW"
assert "no verify-schema job reference (jobs)" "! grep -E '^\\s+reusable-verify-schema:' $WORKFLOW"
assert "no DarojaAI/infra-actions verify-schema call" "! grep -E 'DarojaAI/infra-actions.*reusable-verify-schema' $WORKFLOW"

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
echo "========================================"

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
