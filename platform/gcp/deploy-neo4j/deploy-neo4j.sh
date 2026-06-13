#!/usr/bin/env bash
# deploy-neo4j.sh — Deploy Neo4j Community Edition on GCP via Terraform.
#
# This is the bash extracted from deploy-neo4j/action.yml so it can be
# unit tested without the GitHub Actions runtime. The action's composite
# step calls this script via:
#   run: bash $GITHUB_ACTION_PATH/deploy-neo4j.sh
#
# Required env (set by the action's `env:` mapping from ${{ inputs.* }}):
#   INPUT_PROJECT_ID, INPUT_REGION, INPUT_ZONE, INPUT_DEPLOYMENT_NAME,
#   INPUT_PASSWORD, INPUT_NETWORK_ID, INPUT_SUBNET_ID, INPUT_SUBNET_CIDR,
#   INPUT_MACHINE_TYPE, INPUT_DISK_SIZE_GB, INPUT_ASSIGN_EXTERNAL_IP,
#   INPUT_SOURCE_IMAGE, INPUT_LABELS, INPUT_TERRAFORM_VERSION,
#   INPUT_BACKEND_BUCKET, INPUT_BACKEND_PREFIX, INPUT_IMPORT_EXISTING,
#   INPUT_AUTO_APPROVE, INPUT_TIMEOUT_MINUTES
# Required env (set by the GitHub Actions runtime):
#   GITHUB_OUTPUT — file to append config_dir, state_changed, and the
#                   5 neo4j_* outputs to
#   RUNNER_TEMP   — used to derive the config dir under .neo4j-tf
#                   (defaults to /tmp if unset, e.g. in tests)
set -euo pipefail

# ─── Inputs ──────────────────────────────────────────────────────────────────
PROJECT_ID="${INPUT_PROJECT_ID}"
REGION="${INPUT_REGION}"
ZONE="${INPUT_ZONE}"
DEPLOYMENT_NAME="${INPUT_DEPLOYMENT_NAME}"
PASSWORD="${INPUT_PASSWORD}"
NETWORK_ID="${INPUT_NETWORK_ID}"
SUBNET_ID="${INPUT_SUBNET_ID}"
SUBNET_CIDR="${INPUT_SUBNET_CIDR}"
MACHINE_TYPE="${INPUT_MACHINE_TYPE:-e2-medium}"
DISK_SIZE_GB="${INPUT_DISK_SIZE_GB:-100}"
ASSIGN_EXTERNAL_IP="${INPUT_ASSIGN_EXTERNAL_IP:-true}"
SOURCE_IMAGE="${INPUT_SOURCE_IMAGE:-rocky-linux-cloud/rocky-linux-9}"
LABELS="${INPUT_LABELS:-{\}}"
BACKEND_BUCKET="${INPUT_BACKEND_BUCKET:-}"
BACKEND_PREFIX="${INPUT_BACKEND_PREFIX:-}"
IMPORT_EXISTING="${INPUT_IMPORT_EXISTING:-true}"
AUTO_APPROVE="${INPUT_AUTO_APPROVE:-true}"
TIMEOUT_MINUTES="${INPUT_TIMEOUT_MINUTES:-15}"

# ─── Helpers ─────────────────────────────────────────────────────────────────
TF_STATE=0
step_write_config() {
  local config_root="${RUNNER_TEMP:-/tmp}/.neo4j-tf"
  mkdir -p "${config_root}"
  cd "${config_root}"

  cat > main.tf << 'TFTPL'
provider "google" {
  project = var.project_id
  region  = var.region
}

module "neo4j" {
  # NOTE: Terraform does not allow variable interpolation in a module
  # `source` argument — it must be a literal at parse time. The ref
  # is pinned to a specific SHA. Bump by editing this line (and the
  # caller can verify the new SHA exists at the remote before merge).
  source = "git::https://github.com/DarojaAI/google-cloud-terraform-neo4j-1.git//ce?ref=4850457faff54978f20a5563f7c1a05fdbe5ff52"

  project_id              = var.project_id
  zone                    = var.zone
  goog_cm_deployment_name = var.deployment_name
  password                = var.password
  machine_type            = var.machine_type
  disk_size               = var.disk_size
  source_image            = var.source_image
  enable_vpc              = true
  subnet_id               = var.subnet_id
  network_id              = var.network_id
  subnet_cidr             = var.subnet_cidr
  assign_external_ip      = var.assign_external_ip
  labels                  = var.labels
}

output "neo4j_vm_name" {
  value = module.neo4j.instance_name
}

output "neo4j_internal_ip" {
  value = module.neo4j.internal_ip
}

output "neo4j_external_ip" {
  value = module.neo4j.external_ip
}
TFTPL

  if [[ -n "${BACKEND_BUCKET}" ]]; then
    cat >> main.tf << 'BACKEND_TPL'

terraform {
  backend "gcs" {}
}
BACKEND_TPL
  fi

  cat > variables.tf << 'TFTPL'
variable "project_id" { type = string }
variable "region" { type = string }
variable "zone" { type = string }
variable "deployment_name" { type = string }
variable "password" {
  type      = string
  sensitive = true
}
variable "machine_type" {
  type    = string
  default = "e2-medium"
}
variable "disk_size" {
  type    = number
  default = 100
}
variable "source_image" {
  type    = string
  default = "rocky-linux-cloud/rocky-linux-9"
}
variable "subnet_id" { type = string }
variable "network_id" { type = string }
variable "subnet_cidr" { type = string }
variable "assign_external_ip" {
  type    = bool
  default = true
}
variable "labels" {
  type    = map(string)
  default = {}
}
TFTPL

  echo "config_dir=${PWD}" >> "${GITHUB_OUTPUT}"
}

step_init() {
  local config_dir="$1"
  cd "${config_dir}"
  if [[ -n "${BACKEND_BUCKET}" ]]; then
    terraform init -reconfigure \
      -backend-config="bucket=${BACKEND_BUCKET}" \
      -backend-config="prefix=${BACKEND_PREFIX:-neo4j}"
  else
    terraform init -reconfigure
  fi
}

step_patch_disk_type() {
  # The pinned module SHA hardcodes boot disk type "hyperdisk-balanced"
  # which is incompatible with e2-* machine types. Patch to pd-standard
  # (compatible with every machine type) when running on e2.
  if [[ "${MACHINE_TYPE}" != e2-* ]]; then
    echo "Skipping disk-type patch: machine_type=${MACHINE_TYPE} supports hyperdisk"
    return 0
  fi
  # When run in isolation via TEST_STEP, cd into TEST_CONFIG_DIR so the
  # relative path resolves correctly. In the main pipeline, init() has
  # already cd'd into the config dir.
  if [[ -n "${TEST_CONFIG_DIR:-}" ]]; then
    cd "${TEST_CONFIG_DIR}"
  fi
  local module_main=".terraform/modules/neo4j/ce/main.tf"
  if [[ -f "${module_main}" ]] && grep -q 'type  = "hyperdisk-balanced"' "${module_main}"; then
    sed -i 's|type  = "hyperdisk-balanced"|type  = "pd-standard"|' "${module_main}"
    echo "Patched e2-mode boot disk type hyperdisk-balanced -> pd-standard"
  else
    echo "No patch needed (file missing or already patched)"
  fi
}

step_import() {
  local config_dir="$1"
  cd "${config_dir}"

  # Export TF_VAR_* for the module's variables so terraform can use them
  export TF_VAR_project_id="${PROJECT_ID}"
  export TF_VAR_region="${REGION}"
  export TF_VAR_zone="${ZONE}"
  export TF_VAR_deployment_name="${DEPLOYMENT_NAME}"
  export TF_VAR_password="${PASSWORD}"
  export TF_VAR_machine_type="${MACHINE_TYPE}"
  export TF_VAR_disk_size="${DISK_SIZE_GB}"
  export TF_VAR_source_image="${SOURCE_IMAGE}"
  export TF_VAR_subnet_id="${SUBNET_ID}"
  export TF_VAR_network_id="${NETWORK_ID}"
  export TF_VAR_subnet_cidr="${SUBNET_CIDR}"
  export TF_VAR_assign_external_ip="${ASSIGN_EXTERNAL_IP}"
  export TF_VAR_labels="${LABELS}"

  import_if_exists() {
    local addr="$1"
    local id="$2"
    if terraform state show "${addr}" &>/dev/null; then
      echo "  -> already in state (skipping)"
      return 0
    fi
    echo "  Importing ${addr}..."
    terraform import "${addr}" "${id}" 2>/dev/null || echo "  skipped (not found or already managed)"
  }

  # VM
  import_if_exists "module.neo4j.google_compute_instance.neo4j" \
    "projects/${PROJECT_ID}/zones/${ZONE}/instances/${DEPLOYMENT_NAME}"

  # Disk
  import_if_exists "module.neo4j.google_compute_disk.neo4j_data" \
    "projects/${PROJECT_ID}/zones/${ZONE}/disks/${DEPLOYMENT_NAME}-data"

  # Service account
  import_if_exists "module.neo4j.google_service_account.neo4j" \
    "projects/${PROJECT_ID}/serviceAccounts/${DEPLOYMENT_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

  # External static IP (if exists)
  if gcloud compute addresses describe "${DEPLOYMENT_NAME}-ip" --region="${REGION}" --project="${PROJECT_ID}" &>/dev/null; then
    import_if_exists "module.neo4j.google_compute_address.neo4j_ip" \
      "projects/${PROJECT_ID}/regions/${REGION}/addresses/${DEPLOYMENT_NAME}-ip"
  fi

  # Internal static IP (if exists)
  if gcloud compute addresses describe "${DEPLOYMENT_NAME}-internal-ip" --region="${REGION}" --project="${PROJECT_ID}" &>/dev/null; then
    import_if_exists "module.neo4j.google_compute_address.neo4j_internal[0]" \
      "projects/${PROJECT_ID}/regions/${REGION}/addresses/${DEPLOYMENT_NAME}-internal-ip"
  fi

  # External firewall (if exists)
  if gcloud compute firewall-rules describe "${DEPLOYMENT_NAME}" --project="${PROJECT_ID}" &>/dev/null; then
    import_if_exists "module.neo4j.google_compute_firewall.neo4j[0]" \
      "${DEPLOYMENT_NAME}"
  fi

  # Internal firewall (if exists)
  if gcloud compute firewall-rules describe "${DEPLOYMENT_NAME}-internal" --project="${PROJECT_ID}" &>/dev/null; then
    import_if_exists "module.neo4j.google_compute_firewall.neo4j_internal[0]" \
      "${DEPLOYMENT_NAME}-internal"
  fi

  echo "Import step complete"
}

step_plan() {
  local config_dir="$1"
  cd "${config_dir}"
  set +e
  terraform plan -detailed-exitcode -out=tfplan
  local code=$?
  set -e
  if [[ "${code}" -eq 0 ]]; then
    echo "state_changed=false" >> "${GITHUB_OUTPUT}"
    TF_STATE=0
  elif [[ "${code}" -eq 2 ]]; then
    echo "state_changed=true" >> "${GITHUB_OUTPUT}"
    TF_STATE=2
  else
    echo "Terraform plan failed" >&2
    exit 1
  fi
}

step_apply() {
  local config_dir="$1"
  cd "${config_dir}"
  terraform apply -auto-approve tfplan
  echo "state_changed=true" >> "${GITHUB_OUTPUT}"
}

step_wait() {
  # Best-effort wait for Neo4j startup. The original action did not block
  # the workflow on this — the VM may still be starting after the timeout.
  local max_wait=$((TIMEOUT_MINUTES * 60))
  local interval=15
  local elapsed=0

  echo "Waiting for Neo4j VM ${DEPLOYMENT_NAME} to report startup complete..."
  while [[ ${elapsed} -lt ${max_wait} ]]; do
    local output
    output=$(gcloud compute instances get-serial-port-output "${DEPLOYMENT_NAME}" \
      --project="${PROJECT_ID}" --zone="${ZONE}" --start=0 2>&1 || true)
    if echo "${output}" | grep -qi "neo4j.*started\|Setup Complete"; then
      echo "Neo4j startup detected"
      return 0
    fi
    echo "Waiting... (${elapsed}s / ${max_wait}s)"
    sleep "${interval}"
    elapsed=$((elapsed + interval))
  done

  echo "Neo4j startup not confirmed within ${TIMEOUT_MINUTES} minutes. Check serial logs." >&2
  return 0
}

step_outputs() {
  local config_dir="$1"
  cd "${config_dir}"

  # Re-export TF_VAR_* in case step_outputs runs in isolation (no set -e spillover)
  export TF_VAR_project_id="${PROJECT_ID}"
  export TF_VAR_region="${REGION}"
  export TF_VAR_zone="${ZONE}"
  export TF_VAR_deployment_name="${DEPLOYMENT_NAME}"
  export TF_VAR_password="${PASSWORD}"
  export TF_VAR_machine_type="${MACHINE_TYPE}"
  export TF_VAR_disk_size="${DISK_SIZE_GB}"
  export TF_VAR_source_image="${SOURCE_IMAGE}"
  export TF_VAR_subnet_id="${SUBNET_ID}"
  export TF_VAR_network_id="${NETWORK_ID}"
  export TF_VAR_subnet_cidr="${SUBNET_CIDR}"
  export TF_VAR_assign_external_ip="${ASSIGN_EXTERNAL_IP}"
  export TF_VAR_labels="${LABELS}"

  safe_output() {
    local key="$1"
    local val
    # terraform output -raw returns 0 with the warning text on stdout
    # when no outputs exist. Filter that case to keep $GITHUB_OUTPUT
    # clean (regression for the #72 bug).
    if val=$(terraform output -raw "${key}" 2>/dev/null); then
      if [[ "${val}" == *"Warning: No outputs found"* ]] || \
         [[ "${val}" == *"No outputs found"* && "${val}" == *$'\n'* ]]; then
        val=""
      fi
      echo "${val}"
    else
      echo ""
    fi
  }

  local vm_name internal_ip external_ip bolt_url http_url
  vm_name=$(safe_output "neo4j_vm_name")
  internal_ip=$(safe_output "neo4j_internal_ip")
  external_ip=$(safe_output "neo4j_external_ip")

  if [[ -n "${external_ip}" ]]; then
    bolt_url="bolt://${external_ip}:7687"
    http_url="http://${external_ip}:7474"
  else
    bolt_url="bolt://${internal_ip}:7687"
    http_url="http://${internal_ip}:7474"
  fi

  {
    echo "neo4j_vm_name=${vm_name}"
    echo "neo4j_internal_ip=${internal_ip}"
    echo "neo4j_external_ip=${external_ip}"
    echo "neo4j_bolt_url=${bolt_url}"
    echo "neo4j_http_url=${http_url}"
  } >> "${GITHUB_OUTPUT}"

  echo "Neo4j outputs:"
  echo "  VM: ${vm_name}"
  echo "  Internal IP: ${internal_ip}"
  echo "  External IP: ${external_ip}"
  echo "  Bolt: ${bolt_url}"
  echo "  HTTP: ${http_url}"
}

# ─── Main driver ─────────────────────────────────────────────────────────────
# If TEST_STEP is set (by the test harness), only run that one step.
# Otherwise, run the full pipeline in the order action.yml does.
main() {
  step_write_config
  local config_dir
  config_dir=$(grep '^config_dir=' "${GITHUB_OUTPUT}" | tail -1 | cut -d= -f2-)
  step_init "${config_dir}"
  step_patch_disk_type
  if [[ "${IMPORT_EXISTING}" == "true" ]]; then
    step_import "${config_dir}"
  fi
  step_plan "${config_dir}"
  if [[ "${AUTO_APPROVE}" == "true" && "${TF_STATE}" -eq 2 ]]; then
    step_apply "${config_dir}"
    step_wait
  fi
  step_outputs "${config_dir}"
}

if [[ -n "${TEST_STEP:-}" ]]; then
  case "${TEST_STEP}" in
    write_config) step_write_config ;;
    init)         step_init "${TEST_CONFIG_DIR}" ;;
    patch)        step_patch_disk_type ;;
    import)       step_import "${TEST_CONFIG_DIR}" ;;
    plan)         step_plan "${TEST_CONFIG_DIR}" ;;
    apply)        step_apply "${TEST_CONFIG_DIR}" ;;
    wait)         step_wait ;;
    outputs)      step_outputs "${TEST_CONFIG_DIR}" ;;
    *) echo "Unknown TEST_STEP: ${TEST_STEP}" >&2; exit 2 ;;
  esac
else
  main
fi
