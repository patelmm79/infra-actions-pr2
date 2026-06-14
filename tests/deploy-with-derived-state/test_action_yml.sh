#!/usr/bin/env bash
# =============================================================================
# Smoke test for platform/gcp/deploy-with-derived-state/action.yml
# =============================================================================
# Asserts the action declares the documented inputs and outputs, references
# the v1.9.0 versions of deploy-cloud-run and v1.17.1 of deploy-neo4j, and contains the
# five required internal steps.
#
# This is a structural test only — it does not exercise the action against
# a real GCP project. End-to-end tests are a follow-up (see README).
#
# Run from the infra-actions repo root:
#   bash tests/deploy-with-derived-state/test_action_yml.sh
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ACTION="${REPO_ROOT}/platform/gcp/deploy-with-derived-state/action.yml"
README="${REPO_ROOT}/platform/gcp/deploy-with-derived-state/README.md"

fail() { echo "::error::$1"; exit 1; }

[[ -f "$ACTION" ]] || fail "action.yml not found at $ACTION"
[[ -f "$README" ]] || fail "README.md not found at $README"

# --- 1. Required inputs declared -------------------------------------------
for input in \
  project_id region service_name image env_vars \
  allow_unauthenticated no_traffic \
  derived_env_vars \
  neo4j_zone neo4j_deployment_name neo4j_password \
  neo4j_network_id neo4j_subnet_id neo4j_subnet_cidr; do
  grep -qE "^  ${input}:" "$ACTION" \
    || fail "action.yml is missing required input: ${input}"
done

# --- 2. Required outputs declared ------------------------------------------
for output in service_url neo4j_bolt_url neo4j_state_changed; do
  grep -qE "^  ${output}:" "$ACTION" \
    || fail "action.yml is missing required output: ${output}"
done

# --- 3. Internal steps exist ------------------------------------------------
for step in \
  "Validate derived_env_vars" \
  "Deploy to Cloud Run" \
  "Resolve neo4j derived state" \
  "Write back derived env vars" \
  "Verify derived env vars"; do
  grep -qE "name: ${step}" "$ACTION" \
    || fail "action.yml is missing internal step: ${step}"
done

# --- 4. Pin to known-good versions of sub-actions -------------------------
# deploy-cloud-run: v1.9.0 (the first release with the safe_output fix
# from commit 85daba2; also the first release that exposes
# `service_url` reliably).
# deploy-neo4j: v1.17.1 (the release that fixes the `-instance` suffix
# in the VM import ID and wait-step VM_NAME, per #92).
grep -qE "DarojaAI/infra-actions/platform/gcp/deploy-cloud-run@v1\.9\.0" "$ACTION" \
  || fail "action.yml does not pin deploy-cloud-run to @v1.9.0"
grep -qE "DarojaAI/infra-actions/platform/gcp/deploy-neo4j@v1\.19\.8" "$ACTION" \
  || fail "action.yml does not pin deploy-neo4j to @v1.19.8 (the pre-flight pin bump from #104; the env-drift convergence was in v1.19.4, the name-lookup fix was in v1.19.6, the pre-flight pin bump is in v1.19.8)"

# --- 5. Schema validation: rejects unknown source -------------------------
# The validate step must error on a non-neo4j source.
grep -qE "Unsupported derived source" "$ACTION" \
  || fail "action.yml does not reject unknown derived sources"

# --- 6. Verify step rejects loopback --------------------------------------
grep -qE 'localhost' "$ACTION" || fail "action.yml verify step does not check for loopback addresses"
grep -qE '127\.0\.0\.1' "$ACTION" || fail "action.yml verify step does not check for 127.0.0.1"

# --- 7. Idempotency guard: skip writeback on no-op apply -------------------
grep -qE 'state_changed' "$ACTION" \
  || fail "action.yml does not preserve the state_changed idempotency guard"

# --- 8. README cross-checks -----------------------------------------------
grep -qE 'v1 supports .source: .neo4j.' "$README" \
  || fail "README.md does not document the v1 supported source"
grep -qE "Extension point" "$README" \
  || fail "README.md is missing the extension-point section"

echo "✅ deploy-with-derived-state/action.yml passes the structural smoke test."
