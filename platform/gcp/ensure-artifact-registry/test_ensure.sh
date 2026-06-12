#!/usr/bin/env bash
# test_ensure.sh — Unit tests for ensure.sh (ensure-artifact-registry).
#
# Mocks the `gcloud` binary and runs ensure.sh with various scenarios.
# Verifies:
#   - happy path: gcloud create succeeds → created=true
#   - repo already exists: gcloud create returns ALREADY_EXISTS → created=false
#   - real failure: gcloud create returns permission denied → non-zero exit, no output
#   - missing required input (PROJECT_ID) → non-zero exit, error message
#   - description passthrough: when DESCRIPTION is set, --description flag is passed
#
# Run with: bash test_ensure.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/ensure.sh"

# Build a PATH where the first dir contains a mock `gcloud`
TMP_ROOT="$(mktemp -d)"
MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p "${MOCK_BIN}"
export PATH="${MOCK_BIN}:${PATH}"

MOCK_GCLOUD="${MOCK_BIN}/gcloud"

# Each test sets a different SCENARIO env var. The mock prints whatever
# is in <scenario>.body and exits with whatever is in <scenario>.rc. The
# mock also records every invocation to <call_log> for assertions.
CALL_LOG="${TMP_ROOT}/calls.log"
: > "${CALL_LOG}"

write_mock() {
  cat >"${MOCK_GCLOUD}" <<MOCKEOF
#!/usr/bin/env bash
set -u
SCENARIO="\${MOCK_SCENARIO_FILE:-}"
if [[ -z "\${SCENARIO}" ]]; then
  echo "MOCK: no MOCK_SCENARIO_FILE set" >&2
  exit 99
fi
# Record this invocation. The script-under-test calls the mock as "gcloud …"
# so we record argv0 explicitly; bash's "\$*" skips argv0. The recording
# format is one line per invocation, "gcloud <rest of argv joined>".
echo "gcloud \$*" >> "${CALL_LOG}"
# If a body file exists, print it to stdout. If an rc file exists, exit with it.
if [[ -f "\${SCENARIO}.body" ]]; then
  cat "\${SCENARIO}.body"
fi
if [[ -f "\${SCENARIO}.rc" ]]; then
  exit \$(cat "\${SCENARIO}.rc")
fi
exit 0
MOCKEOF
  chmod +x "${MOCK_GCLOUD}"
}

# Helper: run ensure.sh with the given env, capture rc + output file contents.
# Writes the script's GITHUB_OUTPUT to <out_file> so the test can read it.
run_script() {
  local out_file="$1"
  local scenario_path="$2"
  shift 2
  rm -f "${out_file}"
  rm -f "${CALL_LOG}"
  (
    MOCK_SCENARIO_FILE="${scenario_path}" \
    GITHUB_OUTPUT="${out_file}" \
    env "$@" "${SCRIPT}" 2>&1
  )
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
# Test 1: happy path — gcloud create succeeds → created=true
# ─────────────────────────────────────────────────────────────────────────────
test_happy_path() {
  write_mock
  local scenario="${TMP_ROOT}/t1.scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t1.out"
  run_script "${out_file}" "${scenario}" \
    env PROJECT_ID="proj-x" \
        REPO_ID="repo-y" \
        LOCATION="us-central1" \
        >"${TMP_ROOT}/t1.log" 2>&1
  local rc=$?

  assert_eq "happy path exit" "0" "${rc}"
  assert_file_contains "happy path created=true" "${out_file}" "^created=true$"
  assert_file_contains "happy path repository_url" "${out_file}" "^repository_url=us-central1-docker\\.pkg\\.dev/proj-x/repo-y$"
  assert_file_contains "happy path called gcloud create" "${CALL_LOG}" "^gcloud artifacts repositories create repo-y"
  assert_file_contains "happy path passed project" "${CALL_LOG}" "--project=proj-x"
  assert_file_contains "happy path passed location" "${CALL_LOG}" "--location=us-central1"
  assert_file_absent "happy path no --description" "${CALL_LOG}" --description
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 2: repo already exists — gcloud returns ALREADY_EXISTS → created=false
# ─────────────────────────────────────────────────────────────────────────────
test_already_exists() {
  write_mock
  local scenario="${TMP_ROOT}/t2.scenario"
  cat > "${scenario}.body" <<'EOF'
ERROR: (gcloud.artifacts.repositories.create) ALREADY_EXISTS: the repository already exists and ready to use.
EOF
  echo "1" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t2.out"
  run_script "${out_file}" "${scenario}" \
    env PROJECT_ID="proj-x" \
        REPO_ID="repo-y" \
    >"${TMP_ROOT}/t2.log" 2>&1
  local rc=$?

  assert_eq "already-exists exit" "0" "${rc}"
  assert_file_contains "already-exists created=false" "${out_file}" "^created=false$"
  assert_file_contains "already-exists repository_url" "${out_file}" "^repository_url=us-central1-docker\\.pkg\\.dev/proj-x/repo-y$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 3: real failure (permission denied) → non-zero exit, no GITHUB_OUTPUT writes
# ─────────────────────────────────────────────────────────────────────────────
test_real_failure() {
  write_mock
  local scenario="${TMP_ROOT}/t3.scenario"
  cat > "${scenario}.body" <<'EOF'
ERROR: (gcloud.artifacts.repositories.create) Permission denied.
EOF
  echo "1" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t3.out"
  run_script "${out_file}" "${scenario}" \
    env PROJECT_ID="proj-x" \
        REPO_ID="repo-y" \
    >"${TMP_ROOT}/t3.log" 2>&1
  local rc=$?

  assert_eq "real failure non-zero exit" "1" "${rc}"
  # When the script fails, it should not have written created=true|false to
  # the GITHUB_OUTPUT. The output file may not exist at all, or if it does,
  # it shouldn't contain the success lines.
  if [[ -f "${out_file}" ]]; then
    assert_file_absent "real failure no created=" "${out_file}" "^created="
    assert_file_absent "real failure no repository_url=" "${out_file}" "^repository_url="
  fi
  assert_file_contains "real failure logs error" "${TMP_ROOT}/t3.log" "::error::Failed to create"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 4: missing required input (PROJECT_ID) → non-zero exit, helpful error
# ─────────────────────────────────────────────────────────────────────────────
test_missing_project_id() {
  write_mock
  local scenario="${TMP_ROOT}/t4.scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t4.out"
  run_script "${out_file}" "${scenario}" \
    env REPO_ID="repo-y" \
    >"${TMP_ROOT}/t4.log" 2>&1
  local rc=$?

  assert_eq "missing PROJECT_ID exit" "1" "${rc}"
  assert_file_contains "missing PROJECT_ID error msg" "${TMP_ROOT}/t4.log" "PROJECT_ID is required"
  # Mock gcloud should not have been called
  if [[ -f "${CALL_LOG}" ]] && [[ -s "${CALL_LOG}" ]]; then
    echo "FAIL: gcloud should not have been called when PROJECT_ID is missing"
    cat "${CALL_LOG}"
    return 1
  fi
  echo "PASS: gcloud not called when PROJECT_ID missing"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 5: description passthrough — DESCRIPTION is appended as --description
# ─────────────────────────────────────────────────────────────────────────────
test_description_passthrough() {
  write_mock
  local scenario="${TMP_ROOT}/t5.scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t5.out"
  run_script "${out_file}" "${scenario}" \
    env PROJECT_ID="proj-x" \
        REPO_ID="repo-y" \
        DESCRIPTION="my cool repo" \
    >"${TMP_ROOT}/t5.log" 2>&1
  local rc=$?

  assert_eq "description passthrough exit" "0" "${rc}"
  assert_file_contains "description flag present" "${CALL_LOG}" --description=my\ cool\ repo
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 6: default LOCATION when not provided
# ─────────────────────────────────────────────────────────────────────────────
test_default_location() {
  write_mock
  local scenario="${TMP_ROOT}/t6.scenario"
  : > "${scenario}.body"
  echo "0" > "${scenario}.rc"

  local out_file="${TMP_ROOT}/t6.out"
  run_script "${out_file}" "${scenario}" \
    env PROJECT_ID="proj-x" \
        REPO_ID="repo-y" \
    >"${TMP_ROOT}/t6.log" 2>&1
  local rc=$?

  assert_eq "default location exit" "0" "${rc}"
  assert_file_contains "default location us-central1" "${out_file}" "^repository_url=us-central1-docker\\.pkg\\.dev/proj-x/repo-y$"
  assert_file_contains "default location in gcloud call" "${CALL_LOG}" --location=us-central1
}

# ─────────────────────────────────────────────────────────────────────────────
# Runner
# ─────────────────────────────────────────────────────────────────────────────
PASS=0
FAIL=0
for t in \
  test_happy_path \
  test_already_exists \
  test_real_failure \
  test_missing_project_id \
  test_description_passthrough \
  test_default_location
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
