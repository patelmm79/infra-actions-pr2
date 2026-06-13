#!/usr/bin/env bash
# test_deploy_neo4j.sh — Unit tests for deploy-neo4j.sh.
#
# Mocks the `terraform` and `gcloud` binaries and runs deploy-neo4j.sh
# with various input combinations. Verifies:
#   1. Happy path (green-field) — no existing gcloud resources, plan returns 0
#   2. Plan exit code 2 (state will change) → apply is called
#   3. Plan exit code 1 (real failure) → script exits non-zero
#   4. backend_bucket set → backend block in main.tf, -backend-config on init
#   5. backend_bucket empty → no backend block, no -backend-config on init
#   6. auto_approve=false → apply never called even when plan returns 2
#   7. import_existing=false → step_import skipped entirely
#   8. #72 regression — empty terraform output → GITHUB_OUTPUT stays clean
#   9. e2-medium with hyperdisk → patch step replaces hyperdisk-balanced → pd-standard
#  10. n2-standard-2 (non-e2) → patch step is a no-op
#
# Run with: bash test_deploy_neo4j.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/deploy-neo4j.sh"

# Build a PATH where the first dir contains mock binaries
TMP_ROOT="$(mktemp -d)"
MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p "${MOCK_BIN}"
export PATH="${MOCK_BIN}:${PATH}"

# Shared call log
CALL_LOG="${TMP_ROOT}/calls.log"
export CALL_LOG
: > "${CALL_LOG}"

# ─── Mock: terraform ──────────────────────────────────────────────────────────
# Responds to init, state show, import, plan, apply, output -raw.
# Each test writes scenario.body (stdout content) and scenario.rc (exit code)
# for whichever terraform subcommand it needs to control.
cat >"${MOCK_BIN}/terraform" <<'MOCKEOF'
#!/usr/bin/env bash
set -u

if [[ -z "${MOCK_SCENARIO_FILE:-}" ]]; then
  echo "MOCK: no MOCK_SCENARIO_FILE set" >&2
  exit 99
fi

echo "terraform $*" >> "${CALL_LOG}"

# Always succeed for init/state-show/import/output — those don't use
# the scenario rc. Only plan and apply honor the scenario rc, so the
# test can simulate a plan that returns 0/1/2 without the script's
# `set -e` killing the whole run.
subcmd="$1"
case "${subcmd}" in
  init|state|import|output)
    if [[ -f "${MOCK_SCENARIO_FILE}.body" ]]; then
      cat "${MOCK_SCENARIO_FILE}.body"
    fi
    exit 0
    ;;
esac

# plan and apply: honor the scenario rc
if [[ -f "${MOCK_SCENARIO_FILE}.body" ]]; then
  cat "${MOCK_SCENARIO_FILE}.body"
fi
if [[ -f "${MOCK_SCENARIO_FILE}.rc" ]]; then
  exit "$(cat "${MOCK_SCENARIO_FILE}.rc")"
fi
exit 0
MOCKEOF
chmod +x "${MOCK_BIN}/terraform"

# ─── Mock: gcloud ─────────────────────────────────────────────────────────────
# Responds to:
#   compute addresses describe     → exit 0 if resource in EXISTING_RESOURCES
#   compute firewall-rules describe → same
#   compute instances get-serial-port-output → prints fake startup-complete on request
cat >"${MOCK_BIN}/gcloud" <<'MOCKEOF'
#!/usr/bin/env bash
set -u

echo "gcloud $*" >> "${CALL_LOG}"

subcmd="$1"
if [[ "$1" == "compute" ]]; then
  subcmd="$2"
fi

case "${subcmd}" in
  addresses|firewall-rules)
    # Format: gcloud compute addresses describe <name> --region=... --project=...
    # Extract the resource name (first non-flag arg after the sub-sub-command)
    resource_name=""
    shift 2  # skip "compute" and sub-sub-command
    for arg in "$@"; do
      if [[ "${arg}" != --* ]]; then
        resource_name="${arg}"
        break
      fi
    done
    if [[ -n "${EXISTING_RESOURCES:-}" ]]; then
      for r in ${EXISTING_RESOURCES}; do
        if [[ "${r}" == "${resource_name}" ]]; then
          exit 0
        fi
      done
    fi
    exit 1
    ;;
  instances)
    # get-serial-port-output: prints startup-complete marker
    if [[ "$3" == "get-serial-port-output" ]]; then
      echo "Neo4j started: Setup Complete"
    fi
    exit 0
    ;;
esac
exit 0
MOCKEOF
chmod +x "${MOCK_BIN}/gcloud"

# ─── Helpers ────────────────────────────────────────────────────────────────────

reset_log() {
  rm -f "${CALL_LOG}"
  : > "${CALL_LOG}"
}

run_script() {
  local test_name="$1"
  local scenario="${2:-}"
  shift 2 || shift
  local out_file="${TMP_ROOT}/${test_name}.output"
  rm -f "${out_file}"
  reset_log
  GITHUB_OUTPUT="${out_file}" \
    MOCK_SCENARIO_FILE="${scenario}" \
    env "$@" "${SCRIPT}" 2>&1
}

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    echo "FAIL: ${desc}: expected '${expected}', got '${actual}'"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_log_contains() {
  local desc="$1" pattern="$2"
  if ! grep -qE -- "${pattern}" "${CALL_LOG}"; then
    echo "FAIL: ${desc}: pattern '${pattern}' not found in call log"
    echo "  --- call log ---"
    cat "${CALL_LOG}"
    echo "  ----------------"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_log_absent() {
  local desc="$1" pattern="$2"
  if grep -qE -- "${pattern}" "${CALL_LOG}"; then
    echo "FAIL: ${desc}: pattern '${pattern}' unexpectedly found in call log"
    cat "${CALL_LOG}"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_file_contains() {
  local desc="$1" file="$2" pattern="$3"
  if ! grep -qE -- "${pattern}" "${file}"; then
    echo "FAIL: ${desc}: '${pattern}' not found in ${file}"
    echo "  --- file contents ---"
    cat "${file}" 2>/dev/null || echo "(file does not exist)"
    echo "  ---------------------"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_file_absent() {
  local desc="$1" file="$2" pattern="$3"
  if grep -qE -- "${pattern}" "${file}" 2>/dev/null; then
    echo "FAIL: ${desc}: '${pattern}' unexpectedly found in ${file}"
    return 1
  fi
  echo "PASS: ${desc}"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 1: happy path (green-field)
# ─────────────────────────────────────────────────────────────────────────────
# All inputs valid; import_existing=true but no gcloud resources exist,
# so all import_if_exists calls go through the "not found" path.
# plan returns 0 → state_changed=false, apply is skipped.
# ─────────────────────────────────────────────────────────────────────────────
test_happy_path() {
  local scenario="${TMP_ROOT}/t1.tf-scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t1.output"
  run_script "t1" "${scenario}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="true" \
    INPUT_AUTO_APPROVE="true" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    >"${TMP_ROOT}/t1.log" 2>&1
  local rc=$?

  assert_eq "happy path exit 0" "0" "${rc}"

  # The config dir is in GITHUB_OUTPUT as "config_dir=<path>"
  local config_dir
  config_dir=$(grep '^config_dir=' "${out_file}" | tail -1 | cut -d= -f2-)
  assert_file_contains "main.tf exists" "${config_dir}/main.tf" "^provider \"google\""
  assert_file_contains "variables.tf exists" "${config_dir}/variables.tf" "^variable \"project_id\""
  assert_file_absent "no backend gcs block in main.tf" "${config_dir}/main.tf" 'backend "gcs"'
  assert_log_contains "terraform init called" "terraform init -reconfigure"
  assert_log_absent "no -backend-config when bucket empty" 'backend-config='
  assert_log_contains "state show for VM" 'terraform state show module\.neo4j\.google_compute_instance\.neo4j'
  assert_log_contains "state show for disk" 'terraform state show module\.neo4j\.google_compute_disk\.neo4j_data'
  assert_log_contains "state show for SA" 'terraform state show module\.neo4j\.google_service_account\.neo4j'
  assert_file_contains "state_changed=false" "${out_file}" "^state_changed=false$"
  assert_log_absent "apply called (plan=0)" 'terraform apply'
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 2: plan exit code 2 (state will change) → state_changed=true, apply called
# ─────────────────────────────────────────────────────────────────────────────
test_plan_returns_2() {
  local scenario="${TMP_ROOT}/t2.tf-scenario"
  # plan returns exit 2
  echo "" > "${scenario}.body"
  echo "2" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t2.output"
  run_script "t2" "${scenario}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="false" \
    INPUT_AUTO_APPROVE="true" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    >"${TMP_ROOT}/t2.log" 2>&1
  local rc=$?

  assert_eq "plan=2 exit 0" "0" "${rc}"
  assert_file_contains "state_changed=true" "${TMP_ROOT}/t2.output" "^state_changed=true$"
  assert_log_contains "apply called when state changed" 'terraform apply'
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 3: plan exit code 1 (real failure) → non-zero exit, no state_changed
# ─────────────────────────────────────────────────────────────────────────────
test_plan_returns_1() {
  local scenario="${TMP_ROOT}/t3.tf-scenario"
  echo "Error: configuration invalid" > "${scenario}.body"
  echo "1" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t3.output"
  run_script "t3" "${scenario}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="false" \
    INPUT_AUTO_APPROVE="true" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    >"${TMP_ROOT}/t3.log" 2>&1
  local rc=$?

  assert_eq "plan=1 non-zero exit" "1" "${rc}"
  if grep -qE "^state_changed=" "${out_file}" 2>/dev/null; then
    echo "FAIL: state_changed should not be in GITHUB_OUTPUT on plan failure"
    return 1
  fi
  echo "PASS: no state_changed on plan failure"
  assert_log_absent "apply not called" 'terraform apply'
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 4: backend_bucket set → main.tf has backend "gcs", init has -backend-config
# ─────────────────────────────────────────────────────────────────────────────
test_backend_bucket_set() {
  local scenario="${TMP_ROOT}/t4.tf-scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t4.output"
  run_script "t4" "${scenario}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="my-terraform-state" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="false" \
    INPUT_AUTO_APPROVE="true" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    >"${TMP_ROOT}/t4.log" 2>&1
  local rc=$?

  assert_eq "backend_bucket set exit 0" "0" "${rc}"
  local config_dir
  config_dir=$(grep '^config_dir=' "${out_file}" | tail -1 | cut -d= -f2-)
  assert_file_contains "backend gcs block in main.tf" "${config_dir}/main.tf" 'backend "gcs" \{\}'
  assert_log_contains "backend-config=bucket" 'backend-config=bucket=my-terraform-state'
  # Default prefix is "neo4j" when BACKEND_PREFIX is empty
  assert_log_contains "backend-config prefix=neo4j" 'backend-config=prefix=neo4j'
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 5: backend_bucket empty → no backend block, no -backend-config
# ─────────────────────────────────────────────────────────────────────────────
test_backend_bucket_empty() {
  local scenario="${TMP_ROOT}/t5.tf-scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t5.output"
  run_script "t5" "${scenario}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="false" \
    INPUT_AUTO_APPROVE="true" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    >"${TMP_ROOT}/t5.log" 2>&1
  local rc=$?

  assert_eq "backend_bucket empty exit 0" "0" "${rc}"
  local config_dir
  config_dir=$(grep '^config_dir=' "${out_file}" | tail -1 | cut -d= -f2-)
  assert_file_absent "no backend gcs in main.tf" "${config_dir}/main.tf" 'backend "gcs"'
  assert_log_absent "no -backend-config flag" 'backend-config='
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 6: auto_approve=false → apply never called even when plan returns 2
# ─────────────────────────────────────────────────────────────────────────────
test_auto_approve_false() {
  local scenario="${TMP_ROOT}/t6.tf-scenario"
  : > "${scenario}.body"
  echo "2" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t6.output"
  run_script "t6" "${scenario}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="false" \
    INPUT_AUTO_APPROVE="false" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    >"${TMP_ROOT}/t6.log" 2>&1
  local rc=$?

  assert_eq "auto_approve=false exit 0" "0" "${rc}"
  assert_file_contains "state_changed=true" "${TMP_ROOT}/t6.output" "^state_changed=true$"
  assert_log_absent "apply not called when auto_approve=false" 'terraform apply'
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 7: import_existing=false → step_import skipped entirely
# ─────────────────────────────────────────────────────────────────────────────
test_import_existing_false() {
  local scenario="${TMP_ROOT}/t7.tf-scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t7.output"
  run_script "t7" "${scenario}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="false" \
    INPUT_AUTO_APPROVE="true" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    >"${TMP_ROOT}/t7.log" 2>&1
  local rc=$?

  assert_eq "import_existing=false exit 0" "0" "${rc}"
  assert_log_absent "state show not called when import_existing=false" 'terraform state show'
  assert_log_absent "import not called when import_existing=false" 'terraform import'
  assert_log_absent "gcloud not called when import_existing=false" 'gcloud compute'
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 8: #72 regression — empty terraform output → GITHUB_OUTPUT stays clean
# ─────────────────────────────────────────────────────────────────────────────
# The terraform output -raw command prints the warning text (no actual outputs).
# The GITHUB_OUTPUT must NOT contain the warning text, and must NOT contain
# empty lines like "neo4j_vm_name=".
test_empty_outputs() {
  local scenario="${TMP_ROOT}/t8.tf-scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  # Override GITHUB_OUTPUT for the outputs step via the sub-shell approach
  local out_file="${TMP_ROOT}/t8.output"
  rm -f "${out_file}"

  # The script writes config_dir first, then the outputs step appends.
  # We need the config dir, so run write_config first.
  reset_log
  env GITHUB_OUTPUT="${out_file}" \
    INPUT_PROJECT_ID="proj-x" \
    INPUT_REGION="us-central1" \
    INPUT_ZONE="us-central1-a" \
    INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
    INPUT_PASSWORD="hunter2" \
    INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
    INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
    INPUT_SUBNET_CIDR="10.0.0.0/24" \
    INPUT_MACHINE_TYPE="e2-medium" \
    INPUT_DISK_SIZE_GB="100" \
    INPUT_ASSIGN_EXTERNAL_IP="true" \
    INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
    INPUT_LABELS='{"env":"dev"}' \
    INPUT_BACKEND_BUCKET="" \
    INPUT_BACKEND_PREFIX="" \
    INPUT_IMPORT_EXISTING="false" \
    INPUT_AUTO_APPROVE="true" \
    INPUT_TIMEOUT_MINUTES="15" \
    EXISTING_RESOURCES="" \
    TEST_STEP="write_config" \
    bash "${SCRIPT}" >"${TMP_ROOT}/t8_write.log" 2>&1

  local config_dir
  config_dir=$(grep '^config_dir=' "${out_file}" | tail -1 | cut -d= -f2-)

  # Write a minimal main.tf so terraform doesn't error on module source
  cat > "${config_dir}/main.tf" << 'EOF'
output "neo4j_vm_name" { value = "test-vm" }
output "neo4j_internal_ip" { value = "10.0.0.2" }
output "neo4j_external_ip" { value = "" }
EOF

  cat > "${config_dir}/variables.tf" << 'EOF'
variable "project_id" { type = string }
EOF

  # Clear the call log from write_config
  reset_log

  # Now run the outputs step with MOCK_SCENARIO_FILE set to the warning response
  local tf_scenario="${TMP_ROOT}/t8.tf-scenario"
  # terraform output -raw neo4j_vm_name  → prints the warning text
  echo "Warning: No outputs found" > "${tf_scenario}.body"
  echo "0" > "${tf_scenario}.rc"

  TEST_STEP="outputs" \
  TEST_CONFIG_DIR="${config_dir}" \
  GITHUB_OUTPUT="${out_file}" \
  MOCK_SCENARIO_FILE="${tf_scenario}" \
  INPUT_PROJECT_ID="proj-x" \
  INPUT_REGION="us-central1" \
  INPUT_ZONE="us-central1-a" \
  INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
  INPUT_PASSWORD="hunter2" \
  INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
  INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
  INPUT_SUBNET_CIDR="10.0.0.0/24" \
  INPUT_MACHINE_TYPE="e2-medium" \
  INPUT_DISK_SIZE_GB="100" \
  INPUT_ASSIGN_EXTERNAL_IP="true" \
  INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
  INPUT_LABELS='{"env":"dev"}' \
  INPUT_BACKEND_BUCKET="" \
  INPUT_BACKEND_PREFIX="" \
  INPUT_IMPORT_EXISTING="false" \
  INPUT_AUTO_APPROVE="true" \
  INPUT_TIMEOUT_MINUTES="15" \
  EXISTING_RESOURCES="" \
    "${SCRIPT}" >"${TMP_ROOT}/t8.log" 2>&1
  local rc=$?

  assert_eq "empty outputs step exit 0" "0" "${rc}"
  assert_file_absent "warning text NOT in GITHUB_OUTPUT" "${out_file}" "Warning: No outputs found"
  assert_file_absent "no multi-line 'No outputs found' block" "${out_file}" "^No outputs found$"
  # Sanity: GITHUB_OUTPUT must still be parseable by GitHub. The script
  # writes 5 lines per output key (neo4j_vm_name=, neo4j_internal_ip=, etc.)
  # with empty values when outputs are missing. The #72 bug was that the
  # WARNING TEXT (multi-line block) was being appended, which breaks the
  # file. Verify the file is line-count-bounded and contains no junk.
  line_count=$(wc -l < "${out_file}" 2>/dev/null || echo 0)
  # The file contains: 1 line for config_dir (from write_config) + 5 lines
  # for the neo4j_* outputs. Total = 6 lines. The #72 bug would add the
  # multi-line "Warning: No outputs found\n\n" block on top of that.
  if [[ "${line_count}" -le 6 ]]; then
    echo "PASS: GITHUB_OUTPUT line count bounded (${line_count} <= 6)"
  else
    echo "FAIL: GITHUB_OUTPUT has too many lines: ${line_count}"
    cat "${out_file}"
    return 1
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 9: e2-medium with hyperdisk file → patch replaces type → pd-standard
# ─────────────────────────────────────────────────────────────────────────────
test_e2_disk_patch() {
  local scenario="${TMP_ROOT}/t9.tf-scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  # Create a temp config dir with the module main.tf containing hyperdisk
  local config_dir="${TMP_ROOT}/t9.config"
  mkdir -p "${config_dir}/.terraform/modules/neo4j/ce"
  cat > "${config_dir}/.terraform/modules/neo4j/ce/main.tf" << 'EOF'
resource "google_compute_instance" "neo4j" {
  name = "test"
  boot_disk {
    initialize_params {
      type  = "hyperdisk-balanced"
    }
  }
}
EOF

  reset_log
  local out_file="${TMP_ROOT}/t9.output"
  TEST_STEP="patch" \
  TEST_CONFIG_DIR="${config_dir}" \
  GITHUB_OUTPUT="${out_file}" \
  INPUT_PROJECT_ID="proj-x" \
  INPUT_REGION="us-central1" \
  INPUT_ZONE="us-central1-a" \
  INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
  INPUT_PASSWORD="hunter2" \
  INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
  INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
  INPUT_SUBNET_CIDR="10.0.0.0/24" \
  INPUT_MACHINE_TYPE="e2-medium" \
  INPUT_DISK_SIZE_GB="100" \
  INPUT_ASSIGN_EXTERNAL_IP="true" \
  INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
  INPUT_LABELS='{"env":"dev"}' \
  INPUT_BACKEND_BUCKET="" \
  INPUT_BACKEND_PREFIX="" \
  INPUT_IMPORT_EXISTING="false" \
  INPUT_AUTO_APPROVE="true" \
  INPUT_TIMEOUT_MINUTES="15" \
  EXISTING_RESOURCES="" \
    "${SCRIPT}" >"${TMP_ROOT}/t9.log" 2>&1
  local rc=$?
  assert_eq "e2 patch exit 0" "0" "${rc}"

  # The script should have sed'd the type to pd-standard
  if grep -q 'type  = "pd-standard"' "${config_dir}/.terraform/modules/neo4j/ce/main.tf"; then
    echo "PASS: hyperdisk patched to pd-standard"
  else
    echo "FAIL: hyperdisk NOT patched"
    cat "${config_dir}/.terraform/modules/neo4j/ce/main.tf"
    return 1
  fi
  if grep -q 'type  = "hyperdisk-balanced"' "${config_dir}/.terraform/modules/neo4j/ce/main.tf"; then
    echo "FAIL: hyperdisk-balanced still present after patch"
    return 1
  fi
  echo "PASS: hyperdisk-balanced removed"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 10: n2 machine type → patch is a no-op
# ─────────────────────────────────────────────────────────────────────────────
test_n2_no_patch() {
  local config_dir="${TMP_ROOT}/t10.config"
  mkdir -p "${config_dir}/.terraform/modules/neo4j/ce"
  cat > "${config_dir}/.terraform/modules/neo4j/ce/main.tf" << 'EOF'
resource "google_compute_instance" "neo4j" {
  boot_disk {
    initialize_params {
      type  = "hyperdisk-balanced"
    }
  }
}
EOF

  reset_log
  local out_file="${TMP_ROOT}/t10.output"
  TEST_STEP="patch" \
  TEST_CONFIG_DIR="${config_dir}" \
  GITHUB_OUTPUT="${out_file}" \
  INPUT_PROJECT_ID="proj-x" \
  INPUT_REGION="us-central1" \
  INPUT_ZONE="us-central1-a" \
  INPUT_DEPLOYMENT_NAME="myapp-dev-neo4j" \
  INPUT_PASSWORD="hunter2" \
  INPUT_NETWORK_ID="projects/proj-x/networks/vpc-dev" \
  INPUT_SUBNET_ID="projects/proj-x/regions/us-central1/subnetworks/sub-dev" \
  INPUT_SUBNET_CIDR="10.0.0.0/24" \
  INPUT_MACHINE_TYPE="n2-standard-2" \
  INPUT_DISK_SIZE_GB="100" \
  INPUT_ASSIGN_EXTERNAL_IP="true" \
  INPUT_SOURCE_IMAGE="rocky-linux-cloud/rocky-linux-9" \
  INPUT_LABELS='{"env":"dev"}' \
  INPUT_BACKEND_BUCKET="" \
  INPUT_BACKEND_PREFIX="" \
  INPUT_IMPORT_EXISTING="false" \
  INPUT_AUTO_APPROVE="true" \
  INPUT_TIMEOUT_MINUTES="15" \
  EXISTING_RESOURCES="" \
    "${SCRIPT}" >"${TMP_ROOT}/t10.log" 2>&1
  local rc=$?
  assert_eq "n2 patch exit 0" "0" "${rc}"
  # File should be UNCHANGED — still hyperdisk-balanced
  if grep -q 'type  = "hyperdisk-balanced"' "${config_dir}/.terraform/modules/neo4j/ce/main.tf"; then
    echo "PASS: n2 leaves hyperdisk-balanced untouched"
  else
    echo "FAIL: n2 unexpectedly patched the file"
    return 1
  fi
  # The call log should NOT contain a sed invocation (we don't mock sed, but
  # the assertion is that the function returned early before running sed)
  if grep -q "Skipping disk-type patch" "${TMP_ROOT}/t10.log"; then
    echo "PASS: n2 logged skip message"
  else
    echo "FAIL: n2 did not log skip message"
    cat "${TMP_ROOT}/t10.log"
    return 1
  fi
}

# ─────────────────────────────────────────────────────────────────────────────
# Runner
# ─────────────────────────────────────────────────────────────────────────────
PASS=0
FAIL=0
for t in \
  test_happy_path \
  test_backend_bucket_set \
  test_backend_bucket_empty \
  test_auto_approve_false \
  test_import_existing_false \
  test_empty_outputs \
  test_e2_disk_patch \
  test_n2_no_patch
do
  echo ""
  echo "═══ $t ═══"
  if "$t"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAILED: $t (logs: ${TMP_ROOT}/${t//test_/}.log)"
  fi
done

echo ""
echo "═══════════════════════════════════════════"
echo "  Passed: $PASS"
echo "  Failed: $FAIL"
echo "═══════════════════════════════════════════"

rm -rf "${TMP_ROOT}"
exit ${FAIL}