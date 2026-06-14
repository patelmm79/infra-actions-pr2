#!/usr/bin/env bash
# =============================================================================
# Smoke test for platform/gcp/deploy-neo4j/action.yml
# =============================================================================
# Asserts the action declares the documented inputs and outputs and that
# the import step uses the correct resource-name suffix (`-instance`).
#
# Regression test for DarojaAI/infra-actions#92: the VM import ID used
# `${deployment_name}` (no suffix), which didn't match the actual
# `google_compute_instance.neo4j` resource in
# google-cloud-terraform-neo4j-1/ce (named
# `${var.goog_cm_deployment_name}-instance`). Caused the import to be
# "skipped (not found)" and the apply to fail with
# `Error 409: The resource ... already exists`.
#
# Run from the infra-actions repo root:
#   bash tests/deploy-neo4j/test_action_yml.sh
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ACTION="${REPO_ROOT}/platform/gcp/deploy-neo4j/action.yml"

fail() { echo "::error::$1"; exit 1; }

[[ -f "$ACTION" ]] || fail "action.yml not found at $ACTION"

# --- 1. Required inputs declared -------------------------------------------
for input in \
  project_id region zone deployment_name password \
  network_id subnet_id subnet_cidr; do
  grep -qE "^  ${input}:" "$ACTION" \
    || fail "action.yml is missing required input: ${input}"
done

# --- 2. Required outputs declared ------------------------------------------
for output in \
  neo4j_vm_name neo4j_internal_ip neo4j_external_ip \
  neo4j_bolt_url neo4j_http_url state_changed; do
  grep -qE "^  ${output}:" "$ACTION" \
    || fail "action.yml is missing required output: ${output}"
done

# --- 3. VM import ID uses the `-instance` suffix ---------------------------
# Regression guard for #92. The import line must read
#   "projects/${PROJECT_ID}/zones/${ZONE}/instances/${NAME}-instance"
# not
#   "projects/${PROJECT_ID}/zones/${ZONE}/instances/${NAME}"
# (the latter is the bug — the actual resource is named
# `${var.goog_cm_deployment_name}-instance` in the upstream module).
if ! grep -qE 'instances/\$\{NAME\}-instance' "$ACTION"; then
  fail "VM import ID does not include the '-instance' suffix. Regression of #92."
fi
# Negative check: the suffix-free form should not appear as the
# VM import ID. The action.yml has the import ID on a line
# following `import_if_exists "...google_compute_instance.neo4j" \`
# (multi-line call). The `import_if_exists` line itself contains
# the resource name; the import ID is on the next non-comment line.
# We check the next 3 lines for the actual import ID, ignoring
# lines that are pure comments. The python source is in a separate
# file to avoid heredoc/escape gymnastics with `${NAME}`.
"$(dirname "$0")/check_vm_import_id.py" "$ACTION" \
  || fail "VM import ID still uses \${NAME} without the '-instance' suffix. Regression of #92."

# --- 4. Wait for Neo4j startup uses the `-instance` suffix -----------------
# Same regression guard for the wait step (which uses `VM_NAME`).
if ! grep -qE 'VM_NAME: \$\{\{ inputs\.deployment_name \}\}-instance' "$ACTION"; then
  fail "VM_NAME env var does not include the '-instance' suffix. Regression of #92."
fi

# --- 5. Cross-reference: the action's outputs section exposes -------------
# `neo4j_vm_name`, which is the actual GCP instance name. The
# import step can't use the output (chicken-and-egg on first apply),
# but the wait step could — it runs *after* the apply. This test
# doesn't enforce the refactor, just notes the available output.
grep -qE "^  neo4j_vm_name:" "$ACTION" \
  || fail "action.yml does not declare neo4j_vm_name output (needed for the future refactor that reads the actual VM name from the module output instead of recomputing it from deployment_name)"

# --- 6. Pre-flight state reconciliation is wired in -----------------------
# Regression guard for the eai env-drift issue (2026-06-14): the
# pre-flight step must run between plan and apply, must default
# to enabled, must declare the neo4j VM and disk as critical
# resources, and the apply step must gate on its `plan_safe` output.
grep -qE "name: Pre-flight state reconciliation" "$ACTION" \
  || fail "action.yml is missing the pre-flight reconciliation step. Regression of the eai env-drift protection."

# The pre-flight step must gate the apply on plan_safe.
grep -qE "steps.preflight.outputs.plan_safe == 'true'" "$ACTION" \
  || fail "action.yml's apply step does not gate on preflight.outputs.plan_safe. Regression of the eai env-drift protection."

# The pre-flight must be enabled by default (opt-out, not opt-in).
grep -qE "    default: \"true\"" "$ACTION" \
  || fail "action.yml's pre_flight_enabled input does not default to true (should be opt-out, not opt-in)."

# The default critical_resources must include the neo4j VM and disk.
grep -qE "module.neo4j.google_compute_instance.neo4j" "$ACTION" \
  || fail "action.yml's default critical_resources does not include the neo4j VM."
grep -qE "module.neo4j.google_compute_disk.neo4j_data" "$ACTION" \
  || fail "action.yml's default critical_resources does not include the neo4j data disk."

# --- 7. Internal sub-action pins are specific tags, not major floats -----
# Regression guard for the `@v1` unreachable-float bug (2026-06-14).
# infra-actions does not publish a `v1` major-version tag; only
# specific v1.x.x tags. GHA errored with
# `Unable to resolve action darojaai/infra-actions@v1`. The
# pre-flight pin must be a specific tag (e.g. `@v1.19.1`).
if grep -qE "pre-flight@v1\"$|pre-flight@v1\\s*$" "$ACTION"; then
  fail "pre-flight pin uses the unreachable @v1 major-version float. Regression of the 2026-06-14 GHA resolution failure."
fi
if ! grep -qE "pre-flight@v1\\.[0-9]+\\.[0-9]+" "$ACTION"; then
  fail "pre-flight pin is not a specific versioned tag. Should be @vX.Y.Z, not @v1."
fi

# Regression guard: the pre-flight pin must be >= v1.19.6 (the
# release that fixed the resource-name lookup bug, PR #102).
# The prior pin v1.19.1 produced false-positive stale entries.
PIN=$(grep -oE "pre-flight@v1\\.[0-9]+\\.[0-9]+" "$ACTION" | head -1)
PIN_VER=${PIN#pre-flight@v}
# Compare versions: PIN_VER must be >= 1.19.6
SMALLER=$(printf "%s\n%s\n" "1.19.6" "$PIN_VER" | sort -V | head -1)
if [ "$SMALLER" = "$PIN_VER" ] && [ "$PIN_VER" != "1.19.6" ]; then
  fail "pre-flight pin $PIN_VER is older than v1.19.6 (the name-lookup fix from #102). Bump the pin."
fi

echo "✅ deploy-neo4j/action.yml passes the structural smoke test."
