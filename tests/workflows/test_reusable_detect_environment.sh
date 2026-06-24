#!/usr/bin/env bash
# =============================================================================
# Regression tests for reusable-detect-environment.yml.
#
# The change being guarded against (v1.25.0, MINOR):
#   - Added 8 new workflow_call inputs: environment_override, gcp_project_id,
#     gcp_region, phase, machine_type, disk_size, max_connections,
#     create_vpc, vpc_tag.
#   - Added 11 new workflow_call outputs: project_id, region, phase,
#     repo_prefix, state_bucket, machine_type, disk_size, max_connections,
#     create_vpc, vpc_image, vpc_tag.
#   - The `environment_override` input, when non-empty, takes precedence
#     over the existing branch-pattern detection. This unblocks downstream
#     consumers (notably rag_research_tool/terraform-apply-v2.yml) that use
#     workflow_dispatch with an explicit `environment` input.
#
# The original 5 inputs and 5 outputs MUST stay (backward compat).
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/reusable-detect-environment.yml"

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
# Shape: file exists, workflow_call declared.
# ----------------------------------------------------------------------------
echo "=== Assertion 1: workflow file exists ==="
assert "workflow file exists" "test -f $WORKFLOW"

echo ""
echo "=== Assertion 2: workflow has on: workflow_call ==="
assert "on: workflow_call is declared" "grep -q 'workflow_call:' $WORKFLOW"

# ----------------------------------------------------------------------------
# Original 2 inputs preserved (backward compat).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 3: original inputs (v1.24.x) are preserved ==="
for input in branch-pattern repo-prefix; do
  assert "original input '${input}' is declared" "grep -qE '^      ${input}:' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# 9 new inputs added in v1.25.0.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 4: new inputs (v1.25.0) are declared ==="
for input in environment_override gcp_project_id gcp_region phase machine_type disk_size max_connections create_vpc vpc_tag; do
  assert "new input '${input}' is declared" "grep -qE '^      ${input}:' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# All 5 original outputs preserved.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 5: original outputs (v1.24.x) are preserved ==="
for output in environment environment-lower vpc-name vpc-connector instance-name; do
  assert "original output '${output}' is declared" "grep -qE '^      ${output}:' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# All 11 new outputs declared.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 6: new outputs (v1.25.0) are declared ==="
for output in project_id region phase repo_prefix state_bucket machine_type disk_size max_connections create_vpc vpc_image vpc_tag; do
  assert "new output '${output}' is declared" "grep -qE '^      ${output}:' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# The job's outputs block must also include all 16 (5 original + 11 new).
# This guards against the case where workflow_call outputs exist but the
# job's outputs block is missing a key.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 7: job 'detect' emits all 16 outputs ==="
# Anchor: every job-output line sits at exactly 6 spaces of indent.
for key in environment environment_lower vpc_name vpc_connector instance_name project_id region phase repo_prefix state_bucket machine_type disk_size max_connections create_vpc vpc_image vpc_tag; do
  assert "job 'detect' has output '${key}'" "grep -qE '^      ${key}: ' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# The extract step must write all 16 keys to $GITHUB_OUTPUT.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 8: extract step writes all 16 keys to GITHUB_OUTPUT ==="
for key in environment environment_lower vpc_name vpc_connector instance_name project_id region phase repo_prefix state_bucket machine_type disk_size max_connections create_vpc vpc_image vpc_tag; do
  assert "extract step echoes '${key}='" "grep -qE 'echo \"${key}=' $WORKFLOW"
done

# ----------------------------------------------------------------------------
# environment_override must take precedence over branch-pattern detection.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 9: environment_override short-circuits branch detection ==="
assert "OVERRIDE variable is set from input" "grep -q 'OVERRIDE=' $WORKFLOW && grep -q 'inputs.environment_override' $WORKFLOW"
assert "Override check uses -n on the variable" "grep -qE 'if \[ -n \"\\\$OVERRIDE\" \]' $WORKFLOW"
assert "Override branch sets ENV from OVERRIDE" "grep -qE 'ENV=\"\\\$OVERRIDE\"' $WORKFLOW"
assert "Branch-pattern detection preserved as fallback" "grep -qE '\[\[ \\\$BRANCH =~ \\\$\\{PATTERN\\}' $WORKFLOW"
assert "github.env_name fallback preserved" "grep -q 'github.env_name' $WORKFLOW"
assert "Diagnostic message mentions environment_override" "grep -q 'inputs.environment_override' $WORKFLOW"

# ----------------------------------------------------------------------------
# Derived output: state_bucket pattern matches rag_research_tool.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 10: state_bucket derives from prefix + env_lower + -tfstate ==="
assert "STATE_BUCKET variable is built from DERIVED_PREFIX and ENV_LOWER" "grep -qE 'STATE_BUCKET=\"\\$\\{DERIVED_PREFIX\\}-\\$\\{ENV_LOWER\\}-tfstate\"' $WORKFLOW"
assert "state_bucket is echoed to GITHUB_OUTPUT" "grep -qE 'echo \"state_bucket=\\$\\{STATE_BUCKET\\}\"' $WORKFLOW"

# ----------------------------------------------------------------------------
# Derived output: vpc_image pattern matches rag_research_tool.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 11: vpc_image derives from prefix + env_lower + -vpc-runner:latest ==="
assert "VPC_IMAGE variable is built correctly" "grep -qE 'VPC_IMAGE=\"\\$\\{DERIVED_PREFIX\\}-\\$\\{ENV_LOWER\\}-vpc-runner:latest\"' $WORKFLOW"
assert "vpc_image is echoed to GITHUB_OUTPUT" "grep -qE 'echo \"vpc_image=\\$\\{VPC_IMAGE\\}\"' $WORKFLOW"

# ----------------------------------------------------------------------------
# repo_prefix is lowercased from repo-prefix input.
# FIX 2026-06-24: the tr args must use [:upper:]/[:lower:] classes
# (not a-z/A-Z, which shellcheck SC2018/SC2019 flags for missing
# accent support, AND not a-z-/a-z_, which had a positional-translation
# bug that mapped hyphens to underscores, mangling inputs like
# 'rag-research' into 'rag_research'). The state_bucket / vpc_image
# outputs previously inherited that corruption.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 12: repo_prefix is lowercased ==="
assert "REPO_PREFIX_LOWER uses tr with character classes (not literal a-z/A-Z)" "grep -qE 'REPO_PREFIX_LOWER=.*tr .*upper.*lower.*' $WORKFLOW"
assert "repo_prefix is echoed from REPO_PREFIX_LOWER" "grep -qE 'echo \"repo_prefix=\\$\\{REPO_PREFIX_LOWER\\}\"' $WORKFLOW"

# ----------------------------------------------------------------------------
# Defaults: assert each input's default value to prevent silent changes.
# Use python for YAML parse so quoting doesn't trip us up.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 13: input defaults match the v1.25.0 spec ==="
HELPER="$(dirname "$0")/_detect_env_helpers.py"
WORKFLOW="$WORKFLOW" python3 "$HELPER" defaults > /tmp/.detect_env_defaults_$$
DEFAULTS_FILE=/tmp/.detect_env_defaults_$$
assert "branch-pattern default is 'env/'" "grep -q '^branch-pattern=env/\$' $DEFAULTS_FILE"
assert "gcp_region default is us-central1" "grep -q '^gcp_region=us-central1\$' $DEFAULTS_FILE"
assert "phase default is apply" "grep -q '^phase=apply\$' $DEFAULTS_FILE"
assert "machine_type default is e2-standard-4" "grep -q '^machine_type=e2-standard-4\$' $DEFAULTS_FILE"
assert "disk_size default is 200" "grep -q '^disk_size=200\$' $DEFAULTS_FILE"
assert "max_connections default is 300" "grep -q '^max_connections=300\$' $DEFAULTS_FILE"
assert "create_vpc default is false" "grep -q '^create_vpc=false\$' $DEFAULTS_FILE"
# NOTE: DEFAULTS_FILE kept for Assertion 15, cleaned up after Assertion 18.

# ----------------------------------------------------------------------------
# No new top-level jobs / steps added (MINOR change, surface only).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 14: no new jobs or steps added ==="
assert "exactly one job declared" "[ \$(grep -cE '^  [a-z-]+:$' $WORKFLOW) -eq 1 ]"
assert "exactly one step declared" "[ \$(grep -cE '^      - name:' $WORKFLOW) -eq 1 ]"

# ----------------------------------------------------------------------------
# create_vpc must stay a string end-to-end (not be coerced to a bool).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 15: create_vpc is a string pass-through, not a boolean ==="
WORKFLOW="$WORKFLOW" python3 "$HELPER" create_vpc_type > /tmp/.detect_env_create_vpc_type_$$
CREATE_VPC_TYPE_FILE=/tmp/.detect_env_create_vpc_type_$$
assert "create_vpc input type is string" "grep -q '^type=string\$' $CREATE_VPC_TYPE_FILE"
assert "create_vpc input default is the string 'false'" "grep -q '^create_vpc=false\$' $DEFAULTS_FILE"
assert "extract step echoes create_vpc as a string" "grep -qE 'echo \"create_vpc=\\\$\\{\\{ inputs.create_vpc \\}\\}' $WORKFLOW"
rm -f "$CREATE_VPC_TYPE_FILE"

# ----------------------------------------------------------------------------
# Reusable still has workflow_call guard on the job (callers-only).
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 16: job is gated on workflow_call (not direct triggers) ==="
assert "job has 'if: github.event_name == 'workflow_call''" "grep -qE \"if: github\\.event_name == 'workflow_call'\" $WORKFLOW"

# ----------------------------------------------------------------------------
# Top-of-file version comment exists and references v1.25.0.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 17: top-of-file version comment exists ==="
assert "version comment references v1.25.0" "head -20 $WORKFLOW | grep -q 'v1.25.0'"
assert "version comment says MINOR" "head -20 $WORKFLOW | grep -q 'MINOR'"
assert "version comment notes new outputs" "head -20 $WORKFLOW | grep -q '11 new'"
assert "version comment notes new inputs" "head -20 $WORKFLOW | grep -q '8 new'"

# ----------------------------------------------------------------------------
# Output count cross-check: 5 original + 11 new = 16.
# ----------------------------------------------------------------------------
echo ""
echo "=== Assertion 18: output count is exactly 16 ==="
WORKFLOW="$WORKFLOW" python3 "$HELPER" counts > /tmp/.detect_env_counts_$$
COUNTS_FILE=/tmp/.detect_env_counts_$$
export COUNTS_FILE
OUTPUT_COUNT=$(grep '^output_count=' $COUNTS_FILE | cut -d= -f2)
INPUT_COUNT=$(grep '^input_count=' $COUNTS_FILE | cut -d= -f2)
export OUTPUT_COUNT INPUT_COUNT
assert "workflow_call has exactly 16 outputs" "test \"\$OUTPUT_COUNT\" = '16'"
assert "workflow_call has exactly 11 inputs (2 original + 9 new)" "test \"\$INPUT_COUNT\" = '11'"
rm -f "$COUNTS_FILE" "$DEFAULTS_FILE"

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed"
echo "========================================"

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
