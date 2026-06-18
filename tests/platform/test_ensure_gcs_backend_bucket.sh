#!/usr/bin/env bash
# test_ensure_gcs_backend_bucket.sh — Unit tests for ensure.sh in
# platform/gcp/ensure-gcs-backend-bucket.
#
# Mocks the `gsutil` and `gcloud` binaries and runs ensure.sh against
# various scenarios. Verifies:
#   - bucket already exists: created=false, no `gsutil mb` call
#   - bucket doesn't exist: created=true, `gsutil mb` called with the
#     right flags
#   - on `gsutil mb` failure (not BucketAlreadyExists): non-zero exit,
#     no `created=true` written to GITHUB_OUTPUT
#   - race-loss path: `gsutil mb` returns BucketAlreadyExists → created=false
#   - missing required input (BUCKET) → non-zero exit, no gsutil calls
#   - PROJECT_ID passthrough: when set, `gcloud config set project` is called
#
# Run from the infra-actions repo root:
#   bash tests/platform/test_ensure_gcs_backend_bucket.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/../../platform/gcp/ensure-gcs-backend-bucket/ensure.sh"

[[ -f "${SCRIPT}" ]] || { echo "::error::ensure.sh not found at ${SCRIPT}"; exit 1; }

# Build a PATH where the first dir contains mock `gsutil` and `gcloud`
TMP_ROOT="$(mktemp -d)"
MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p "${MOCK_BIN}"
export PATH="${MOCK_BIN}:${PATH}"

MOCK_GSUTIL="${MOCK_BIN}/gsutil"
MOCK_GCLOUD="${MOCK_BIN}/gcloud"
CALL_LOG="${TMP_ROOT}/calls.log"
: > "${CALL_LOG}"

# Each test sets MOCK_SCENARIO_FILE. Mock binaries read
#   ${SCENARIO}.body (printed to stdout/stderr)
#   ${SCENARIO}.rc   (exit code)
# and record their argv to ${CALL_LOG}.
#
# Note: we use an UNQUOTED heredoc delimiter (MOCKEOF, not 'MOCKEOF')
# so that ${CALL_LOG} in the mock script body is interpolated at heredoc
# write time with the absolute path from this test script. The mock
# subprocess can't see this script's local variables; it needs the
# absolute path baked in.
write_mock_gsutil() {
  cat >"${MOCK_GSUTIL}" <<MOCKEOF
#!/usr/bin/env bash
SCENARIO="\${MOCK_SCENARIO_FILE:-}"
if [[ -z "\${SCENARIO}" ]]; then
  echo "MOCK GSUTIL: no MOCK_SCENARIO_FILE set" >&2
  exit 99
fi
echo "gsutil \$*" >> "${CALL_LOG}"
if [[ -f "\${SCENARIO}.body" ]]; then
  cat "\${SCENARIO}.body" >&1
fi
if [[ -f "\${SCENARIO}.rc" ]]; then
  exit "\$(cat "\${SCENARIO}.rc")"
fi
exit 0
MOCKEOF
  chmod +x "${MOCK_GSUTIL}"
}

write_mock_gcloud() {
  cat >"${MOCK_GCLOUD}" <<MOCKEOF
#!/usr/bin/env bash
echo "gcloud \$*" >> "${CALL_LOG}"
exit 0
MOCKEOF
  chmod +x "${MOCK_GCLOUD}"
}

run_script() {
  local out_file="$1"
  local scenario_path="$2"
  shift 2
  rm -f "${out_file}"
  rm -f "${CALL_LOG}"
  (
    MOCK_SCENARIO_FILE="${scenario_path}" \
    GITHUB_OUTPUT="${out_file}" \
    env "$@" "${SCRIPT}"
  ) 2>&1
}

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    echo "FAIL: ${desc}: expected '${expected}', got '${actual}'"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_file_contains() {
  local desc="$1" file="$2" pattern="$3"
  if [[ ! -f "${file}" ]]; then
    echo "FAIL: ${desc}: file ${file} does not exist"
    return 1
  fi
  if ! grep -qE -- "${pattern}" "${file}"; then
    echo "FAIL: ${desc}: '${pattern}' not found in ${file}"
    echo "  --- file contents ---"
    cat "${file}"
    echo "  ---------------------"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_file_absent() {
  local desc="$1" file="$2" pattern="$3"
  if [[ -f "${file}" ]] && grep -qE -- "${pattern}" "${file}"; then
    echo "FAIL: ${desc}: '${pattern}' unexpectedly found in ${file}"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_log_contains() {
  local desc="$1" pattern="$2"
  if ! grep -qE -- "${pattern}" "${CALL_LOG}"; then
    echo "FAIL: ${desc}: '${pattern}' not found in call log"
    echo "  --- call log ---"
    cat "${CALL_LOG}" 2>/dev/null || echo "(empty)"
    echo "  ---------------"
    return 1
  fi
  echo "PASS: ${desc}"
}

assert_log_absent() {
  local desc="$1" pattern="$2"
  if grep -qE -- "${pattern}" "${CALL_LOG}"; then
    echo "FAIL: ${desc}: '${pattern}' unexpectedly found in call log"
    echo "  --- call log ---"
    cat "${CALL_LOG}"
    echo "  ---------------"
    return 1
  fi
  echo "PASS: ${desc}"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 1: bucket exists → created=false, no gsutil mb call
# ─────────────────────────────────────────────────────────────────────────────
test_bucket_already_exists() {
  write_mock_gsutil
  write_mock_gcloud
  local scenario="${TMP_ROOT}/t1.scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t1.out"
  local log_file="${TMP_ROOT}/t1.log"
  run_script "${out_file}" "${scenario}" \
    env BUCKET="my-tf-state-prod" \
        REGION="us-central1" \
    >"${log_file}" 2>&1
  local rc=$?

  assert_eq "exists: exit code" "0" "${rc}"
  assert_file_contains "exists: created=false" "${out_file}" "^created=false$"
  assert_file_contains "exists: bucket_url" "${out_file}" "^bucket_url=gs://my-tf-state-prod$"
  assert_log_contains "exists: called gsutil ls" "^gsutil ls -b gs://my-tf-state-prod"
  assert_log_absent "exists: did NOT call gsutil mb" "gsutil mb"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 2: bucket doesn't exist → created=true, gsutil mb called with right flags
# ─────────────────────────────────────────────────────────────────────────────
test_bucket_created() {
  write_mock_gcloud

  # Per-subcommand mock: gsutil ls uses ${ROOT}/ls, gsutil mb uses ${ROOT}/mb
  cat >"${MOCK_GSUTIL}" <<MOCKEOF
#!/usr/bin/env bash
SCENARIO_ROOT="\${MOCK_SCENARIO_ROOT:-}"
echo "gsutil \$*" >> "${CALL_LOG}"
if [[ "\$1" == "ls" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/ls"
  if [[ -f "\${SCENARIO}.body" ]]; then
    cat "\${SCENARIO}.body" >&1
  fi
  if [[ -f "\${SCENARIO}.rc" ]]; then
    exit \$(cat "\${SCENARIO}.rc")
  fi
  exit 0
fi
if [[ "\$1" == "mb" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/mb"
  if [[ -f "\${SCENARIO}.body" ]]; then
    cat "\${SCENARIO}.body" >&1
  fi
  if [[ -f "\${SCENARIO}.rc" ]]; then
    exit \$(cat "\${SCENARIO}.rc")
  fi
  exit 0
fi
exit 0
MOCKEOF
  chmod +x "${MOCK_GSUTIL}"

  local ls_scenario="${TMP_ROOT}/t2/ls"
  local mb_scenario="${TMP_ROOT}/t2/mb"
  mkdir -p "${TMP_ROOT}/t2"
  cat > "${ls_scenario}.body" <<'EOF'
BucketNotFoundException: gs://my-tf-state-prod
EOF
  echo "1" > "${ls_scenario}.rc"
  : > "${mb_scenario}.body"
  echo "0" > "${mb_scenario}.rc"

  local out_file="${TMP_ROOT}/t2.out"
  local log_file="${TMP_ROOT}/t2.log"
  rm -f "${out_file}" "${CALL_LOG}"
  (
    MOCK_SCENARIO_ROOT="${TMP_ROOT}/t2" \
    GITHUB_OUTPUT="${out_file}" \
    env BUCKET="my-tf-state-prod" \
            REGION="us-central1" \
            LOCATION="us" \
            STORAGE_CLASS="STANDARD" \
            "${SCRIPT}"
  ) >"${log_file}" 2>&1
  local rc=$?

  assert_eq "create: exit code" "0" "${rc}"
  assert_file_contains "create: created=true" "${out_file}" "^created=true$"
  assert_file_contains "create: bucket_url" "${out_file}" "^bucket_url=gs://my-tf-state-prod$"
  assert_log_contains "create: called gsutil mb" "^gsutil mb"
  assert_log_contains "create: passed -l us" "-l[[:space:]]us([[:space:]]|$)"
  assert_log_contains "create: passed -c STANDARD" "-c[[:space:]]STANDARD([[:space:]]|$)"
  assert_log_contains "create: passed -b on" "-b[[:space:]]on([[:space:]]|$)"
  assert_log_contains "create: passed bucket URL" "gs://my-tf-state-prod"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 3: gsutil mb fails (non-BucketAlreadyExists) → non-zero exit
# ─────────────────────────────────────────────────────────────────────────────
test_mb_real_failure() {
  write_mock_gcloud

  cat >"${MOCK_GSUTIL}" <<MOCKEOF
#!/usr/bin/env bash
SCENARIO_ROOT="\${MOCK_SCENARIO_ROOT:-}"
echo "gsutil \$*" >> "${CALL_LOG}"
if [[ "\$1" == "ls" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/ls"
  [[ -f "\${SCENARIO}.body" ]] && cat "\${SCENARIO}.body" >&1
  [[ -f "\${SCENARIO}.rc" ]] && exit \$(cat "\${SCENARIO}.rc")
  exit 0
fi
if [[ "\$1" == "mb" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/mb"
  [[ -f "\${SCENARIO}.body" ]] && cat "\${SCENARIO}.body" >&1
  [[ -f "\${SCENARIO}.rc" ]] && exit \$(cat "\${SCENARIO}.rc")
  exit 0
fi
exit 0
MOCKEOF
  chmod +x "${MOCK_GSUTIL}"

  local ls_scenario="${TMP_ROOT}/t3/ls"
  local mb_scenario="${TMP_ROOT}/t3/mb"
  mkdir -p "${TMP_ROOT}/t3"
  cat > "${ls_scenario}.body" <<'EOF'
BucketNotFoundException: gs://my-tf-state-prod
EOF
  echo "1" > "${ls_scenario}.rc"
  cat > "${mb_scenario}.body" <<'EOF'
ServiceException: 403 Caller does not have storage.buckets.create access
EOF
  echo "1" > "${mb_scenario}.rc"

  local out_file="${TMP_ROOT}/t3.out"
  local log_file="${TMP_ROOT}/t3.log"
  rm -f "${out_file}" "${CALL_LOG}"
  (
    MOCK_SCENARIO_ROOT="${TMP_ROOT}/t3" \
    GITHUB_OUTPUT="${out_file}" \
    env BUCKET="my-tf-state-prod" \
            REGION="us-central1" \
            "${SCRIPT}"
  ) >"${log_file}" 2>&1
  local rc=$?

  assert_eq "mb failure: non-zero exit" "1" "${rc}"
  # GITHUB_OUTPUT should not have written created=true or created=false on failure
  if [[ -f "${out_file}" ]]; then
    assert_file_absent "mb failure: no created=" "${out_file}" "^created="
    assert_file_absent "mb failure: no bucket_url=" "${out_file}" "^bucket_url="
  fi
  assert_file_contains "mb failure: error log" "${log_file}" "::error::Failed to create GCS bucket"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 4: race-loss path — gsutil mb returns BucketAlreadyExists → created=false
# ─────────────────────────────────────────────────────────────────────────────
test_race_loss() {
  write_mock_gcloud

  cat >"${MOCK_GSUTIL}" <<MOCKEOF
#!/usr/bin/env bash
SCENARIO_ROOT="\${MOCK_SCENARIO_ROOT:-}"
echo "gsutil \$*" >> "${CALL_LOG}"
if [[ "\$1" == "ls" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/ls"
  [[ -f "\${SCENARIO}.body" ]] && cat "\${SCENARIO}.body" >&1
  [[ -f "\${SCENARIO}.rc" ]] && exit \$(cat "\${SCENARIO}.rc")
  exit 0
fi
if [[ "\$1" == "mb" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/mb"
  [[ -f "\${SCENARIO}.body" ]] && cat "\${SCENARIO}.body" >&1
  [[ -f "\${SCENARIO}.rc" ]] && exit \$(cat "\${SCENARIO}.rc")
  exit 0
fi
exit 0
MOCKEOF
  chmod +x "${MOCK_GSUTIL}"

  local ls_scenario="${TMP_ROOT}/t4/ls"
  local mb_scenario="${TMP_ROOT}/t4/mb"
  mkdir -p "${TMP_ROOT}/t4"
  cat > "${ls_scenario}.body" <<'EOF'
BucketNotFoundException: gs://my-tf-state-prod
EOF
  echo "1" > "${ls_scenario}.rc"
  cat > "${mb_scenario}.body" <<'EOF'
ServiceException: 409 BucketAlreadyExists
EOF
  echo "1" > "${mb_scenario}.rc"

  local out_file="${TMP_ROOT}/t4.out"
  local log_file="${TMP_ROOT}/t4.log"
  rm -f "${out_file}" "${CALL_LOG}"
  (
    MOCK_SCENARIO_ROOT="${TMP_ROOT}/t4" \
    GITHUB_OUTPUT="${out_file}" \
    env BUCKET="my-tf-state-prod" \
            REGION="us-central1" \
            "${SCRIPT}"
  ) >"${log_file}" 2>&1
  local rc=$?

  assert_eq "race-loss: exit code" "0" "${rc}"
  assert_file_contains "race-loss: created=false" "${out_file}" "^created=false$"
  assert_file_contains "race-loss: bucket_url" "${out_file}" "^bucket_url=gs://my-tf-state-prod$"
  assert_file_contains "race-loss: notice log" "${log_file}" "race detected"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 5: missing BUCKET input → non-zero exit, no gsutil calls
# ─────────────────────────────────────────────────────────────────────────────
test_missing_bucket() {
  write_mock_gsutil
  write_mock_gcloud

  local out_file="${TMP_ROOT}/t5.out"
  local log_file="${TMP_ROOT}/t5.log"
  rm -f "${out_file}" "${CALL_LOG}"
  (
    MOCK_SCENARIO_FILE="/nonexistent" \
    GITHUB_OUTPUT="${out_file}" \
    env REGION="us-central1" \
            "${SCRIPT}"
  ) >"${log_file}" 2>&1
  local rc=$?

  assert_eq "missing BUCKET: exit code" "1" "${rc}"
  assert_file_contains "missing BUCKET: error msg" "${log_file}" "BUCKET is required"
  assert_log_absent "missing BUCKET: no gsutil called" "^gsutil "
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 6: missing REGION input → non-zero exit
# ─────────────────────────────────────────────────────────────────────────────
test_missing_region() {
  write_mock_gsutil
  write_mock_gcloud

  local out_file="${TMP_ROOT}/t6.out"
  local log_file="${TMP_ROOT}/t6.log"
  rm -f "${out_file}" "${CALL_LOG}"
  (
    MOCK_SCENARIO_FILE="/nonexistent" \
    GITHUB_OUTPUT="${out_file}" \
    env BUCKET="my-tf-state-prod" \
            "${SCRIPT}"
  ) >"${log_file}" 2>&1
  local rc=$?

  assert_eq "missing REGION: exit code" "1" "${rc}"
  assert_file_contains "missing REGION: error msg" "${log_file}" "REGION is required"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 7: PROJECT_ID passthrough — gcloud config set project is called
# ─────────────────────────────────────────────────────────────────────────────
test_project_id_passthrough() {
  write_mock_gsutil
  write_mock_gcloud

  local scenario="${TMP_ROOT}/t7.scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t7.out"
  local log_file="${TMP_ROOT}/t7.log"
  rm -f "${out_file}" "${CALL_LOG}"
  (
    MOCK_SCENARIO_FILE="${scenario}" \
    GITHUB_OUTPUT="${out_file}" \
    env BUCKET="my-tf-state-prod" \
            REGION="us-central1" \
            PROJECT_ID="my-gcp-project" \
            "${SCRIPT}"
  ) >"${log_file}" 2>&1
  local rc=$?

  assert_eq "PROJECT_ID: exit code" "0" "${rc}"
  assert_log_contains "PROJECT_ID: called gcloud config set project" "^gcloud config set project my-gcp-project$"
  assert_file_contains "PROJECT_ID: created=false" "${out_file}" "^created=false$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 8: default LOCATION when not provided
# ─────────────────────────────────────────────────────────────────────────────
test_default_location() {
  write_mock_gsutil
  write_mock_gcloud

  # Need a real not-found-then-create scenario for this test
  cat >"${MOCK_GSUTIL}" <<MOCKEOF
#!/usr/bin/env bash
SCENARIO_ROOT="\${MOCK_SCENARIO_ROOT:-}"
echo "gsutil \$*" >> "${CALL_LOG}"
if [[ "\$1" == "ls" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/ls"
  [[ -f "\${SCENARIO}.body" ]] && cat "\${SCENARIO}.body" >&1
  [[ -f "\${SCENARIO}.rc" ]] && exit \$(cat "\${SCENARIO}.rc")
  exit 0
fi
if [[ "\$1" == "mb" ]]; then
  SCENARIO="\${SCENARIO_ROOT}/mb"
  [[ -f "\${SCENARIO}.body" ]] && cat "\${SCENARIO}.body" >&1
  [[ -f "\${SCENARIO}.rc" ]] && exit \$(cat "\${SCENARIO}.rc")
  exit 0
fi
exit 0
MOCKEOF
  chmod +x "${MOCK_GSUTIL}"

  local ls_scenario="${TMP_ROOT}/t8/ls"
  local mb_scenario="${TMP_ROOT}/t8/mb"
  mkdir -p "${TMP_ROOT}/t8"
  cat > "${ls_scenario}.body" <<'EOF'
BucketNotFoundException: gs://my-tf-state-prod
EOF
  echo "1" > "${ls_scenario}.rc"
  : > "${mb_scenario}.body"
  echo "0" > "${mb_scenario}.rc"

  local out_file="${TMP_ROOT}/t8.out"
  local log_file="${TMP_ROOT}/t8.log"
  rm -f "${out_file}" "${CALL_LOG}"
  (
    MOCK_SCENARIO_ROOT="${TMP_ROOT}/t8" \
    GITHUB_OUTPUT="${out_file}" \
    env BUCKET="my-tf-state-prod" \
            REGION="us-central1" \
            "${SCRIPT}"
  ) >"${log_file}" 2>&1
  local rc=$?

  assert_eq "default LOCATION: exit code" "0" "${rc}"
  assert_file_contains "default LOCATION: created=true" "${out_file}" "^created=true$"
  assert_log_contains "default LOCATION: passed -l us" "-l[[:space:]]us([[:space:]]|$)"
}

# ─────────────────────────────────────────────────────────────────────────────
# Runner
# ─────────────────────────────────────────────────────────────────────────────
PASS=0
FAIL=0
for t in \
  test_bucket_already_exists \
  test_bucket_created \
  test_mb_real_failure \
  test_race_loss \
  test_missing_bucket \
  test_missing_region \
  test_project_id_passthrough \
  test_default_location
do
  echo ""
  echo "═══ $t ═══"
  if "$t"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
  fi
done

echo ""
echo "═══════════════════════════════════════════"
echo "  Passed: $PASS"
echo "  Failed: $FAIL"
echo "═══════════════════════════════════════════"

rm -rf "${TMP_ROOT}"
exit ${FAIL}
