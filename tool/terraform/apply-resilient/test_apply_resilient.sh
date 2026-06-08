#!/usr/bin/env bash
# test_apply_resilient.sh — Unit tests for apply-resilient.sh.
#
# Mocks the `terraform` binary and runs the script with various input
# combinations. Verifies:
#   - happy path (no retry, no lock, no phase 1)
#   - retry succeeds on transient error
#   - retry exhausted → failure
#   - non-retryable error → failure
#   - state lock detected, no auto-release → failure
#   - state lock detected, auto-release → success
#   - phase 1 + phase 2 both succeed → success
#   - phase 2 fails, auto-rollback → rolled_back=true
#
# Run with: bash test_apply_resilient.sh
set -uo pipefail

# Locate script under test
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/apply-resilient.sh"

# Build a PATH where the first dir contains a mock `terraform`
TMP_ROOT="$(mktemp -d)"
MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p "${MOCK_BIN}"
mkdir -p "${TMP_ROOT}/work"
export PATH="${MOCK_BIN}:${PATH}"

# Mock state — each test writes its own script to terraform and the runner
# will pick it up. Cleanup at end.
MOCK_TERRAFORM="${MOCK_BIN}/terraform"

# Default mock behavior — most tests will overwrite this file before running.
# Mock response file naming:
#   <scenario>.<signature>.<call>.body — body to print
#   <scenario>.<signature>.<call>.rc   — exit code
#   <scenario>.default.rc             — fallback exit code
# Signature is determined by command content:
#   -target=<addr>  → that -target value
#   force-unlock    → "force-unlock"
#   destroy         → "destroy"
#   everything else → "default"
write_mock() {
  cat >"${MOCK_TERRAFORM}" <<'MOCKEOF'
#!/usr/bin/env bash
set -u
SCENARIO="${MOCK_SCENARIO_FILE:-}"
if [[ -z "${SCENARIO}" ]]; then
  echo "MOCK: no MOCK_SCENARIO_FILE set"
  exit 99
fi

FULL="$*"

# Determine signature from the command
# Order matters: check destroy/force-unlock BEFORE -target= because both
# also include -target= as part of their command line.
SIGNATURE="default"
if [[ "${FULL}" == *"destroy"* ]]; then
  SIGNATURE="destroy"
elif [[ "${FULL}" == *"force-unlock"* ]]; then
  SIGNATURE="force-unlock"
elif [[ "${FULL}" == *"-target="* ]]; then
  SIGNATURE=$(echo "${FULL}" | grep -oE -- '-target=[^ ]+' | tail -1)
fi

counter_dir="${MOCK_COUNTER_DIR:-/tmp/mock-counters}"
mkdir -p "${counter_dir}"
# Counter is keyed by (signature, call-counter). The signature differentiates
# most cases. For finer control (e.g. plan-with-lock vs plan-without-lock),
# the test can use different scenarios.
count_file="${counter_dir}/$(echo "${SIGNATURE}" | tr -c 'A-Za-z0-9_=' '_')"
count=$(cat "${count_file}" 2>/dev/null || echo 0)
count=$((count + 1))
echo "${count}" > "${count_file}"

response_file="${SCENARIO}.${SIGNATURE}.${count}.body"
rc_file="${SCENARIO}.${SIGNATURE}.${count}.rc"
fallback_rc="${SCENARIO}.default.rc"

if [[ -f "${response_file}" ]]; then
  cat "${response_file}"
  if [[ -f "${rc_file}" ]]; then
    exit $(cat "${rc_file}")
  fi
  exit 0
fi

if [[ -f "${fallback_rc}" ]]; then
  exit $(cat "${fallback_rc}")
fi
echo "MOCK: no scenario: ${FULL} (sig=${SIGNATURE}, n=${count})" >&2
exit 99
MOCKEOF
  chmod +x "${MOCK_TERRAFORM}"
}

# Setup isolated counter dir per test
reset_counters() {
  rm -rf /tmp/mock-counters
  mkdir -p /tmp/mock-counters
}

# Helper: run the script with a given env, capture rc + outputs
# Usage: run_script <tf_dir> <scenario_path> [KEY=VAL ...]
run_script() {
  local tf_dir="$1"
  local scenario_path="$2"
  shift 2
  local out_file="${TMP_ROOT}/output"
  rm -f "${out_file}"
  local log_file="${TMP_ROOT}/last-run.log"
  ( cd "${tf_dir}" && \
    GITHUB_OUTPUT="${out_file}" \
    MOCK_SCENARIO_FILE="${scenario_path}" \
    env "$@" "${SCRIPT}" 2>&1 ) >"${log_file}"
  local rc=$?
  cat "${log_file}"
  return ${rc}
}

# Assertion helpers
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
  if ! grep -qE "${pattern}" "${file}"; then
    echo "FAIL: ${desc}: '${pattern}' not found in ${file}"
    cat "${file}"
    return 1
  fi
  echo "PASS: ${desc}"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 1: Happy path — single-phase apply succeeds
# ─────────────────────────────────────────────────────────────────────────────
test_happy_path() {
  local tf_dir="${TMP_ROOT}/t1"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t1.scenario"
  echo "0" > "${scenario}.default.rc"
  # Pre-create plan.tfplan
  : # already done

  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        AUTO_APPROVE="true" \
        LOCK="false" \
        RETRY_ON="" \
        MAX_RETRIES="0" \
        CHECK_STATE_LOCK="false" \
        PHASE_1_TARGETS="" \
    >"${TMP_ROOT}/t1.log"
  local rc=$?

  assert_eq "happy path exit" "0" "${rc}"
  assert_file_contains "happy path status" "${TMP_ROOT}/output" "^apply_status=success$"
  assert_file_contains "happy path attempt count" "${TMP_ROOT}/output" "^attempt_count=1$"
  assert_file_contains "happy path no rollback" "${TMP_ROOT}/output" "^rolled_back=false$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 2: Retry succeeds on transient error
# ─────────────────────────────────────────────────────────────────────────────
test_retry_succeeds() {
  local tf_dir="${TMP_ROOT}/t2"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t2.scenario"
  # Signature is "default" when no -target= in the command
  # First apply: failure with retryable error
  echo "subnet not found" > "${scenario}.default.1.body"
  echo "1" > "${scenario}.default.1.rc"
  # Second apply: success
  echo "ok" > "${scenario}.default.2.body"
  echo "0" > "${scenario}.default.2.rc"

  # Use BACKOFF=0 to keep the test fast
  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        AUTO_APPROVE="true" \
        LOCK="false" \
        RETRY_ON="subnet not found" \
        MAX_RETRIES="3" \
        BACKOFF_BASE_SECONDS="0" \
        CHECK_STATE_LOCK="false" \
        PHASE_1_TARGETS="" \
    >"${TMP_ROOT}/t2.log"
  local rc=$?

  assert_eq "retry success exit" "0" "${rc}"
  assert_file_contains "retry status partial" "${TMP_ROOT}/output" "^apply_status=partial_success$"
  assert_file_contains "retry attempt count = 2" "${TMP_ROOT}/output" "^attempt_count=2$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 3: Retry exhausted → failure
# ─────────────────────────────────────────────────────────────────────────────
test_retry_exhausted() {
  local tf_dir="${TMP_ROOT}/t3"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t3.scenario"
  # All attempts fail with retryable error
  for i in 1 2 3 4; do
    echo "subnet not found" > "${scenario}.default.${i}.body"
    echo "1" > "${scenario}.default.${i}.rc"
  done

  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        LOCK="false" \
        RETRY_ON="subnet not found" \
        MAX_RETRIES="3" \
        BACKOFF_BASE_SECONDS="0" \
        CHECK_STATE_LOCK="false" \
    >"${TMP_ROOT}/t3.log"
  local rc=$?

  assert_eq "retry exhausted exit" "1" "${rc}"
  assert_file_contains "retry exhausted status" "${TMP_ROOT}/output" "^apply_status=failure$"
  assert_file_contains "retry exhausted attempt count = 4" "${TMP_ROOT}/output" "^attempt_count=4$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 4: Non-retryable error → failure with no retry
# ─────────────────────────────────────────────────────────────────────────────
test_non_retryable_error() {
  local tf_dir="${TMP_ROOT}/t4"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t4.scenario"
  # Failure: error message doesn't match retry pattern
  echo "Error: configuration is invalid" > "${scenario}.default.1.body"
  echo "1" > "${scenario}.default.1.rc"

  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        LOCK="false" \
        RETRY_ON="subnet not found" \
        MAX_RETRIES="3" \
        BACKOFF_BASE_SECONDS="0" \
        CHECK_STATE_LOCK="false" \
    >"${TMP_ROOT}/t4.log"
  local rc=$?

  assert_eq "non-retryable exit" "1" "${rc}"
  assert_file_contains "non-retryable status" "${TMP_ROOT}/output" "^apply_status=failure$"
  assert_file_contains "non-retryable attempt count = 1" "${TMP_ROOT}/output" "^attempt_count=1$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 5: State lock held, no auto-release → failure
# ─────────────────────────────────────────────────────────────────────────────
test_lock_no_autorelease() {
  local tf_dir="${TMP_ROOT}/t5"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t5.scenario"
  # plan -lock=true → error mentioning lock
  echo "Error acquiring the state lock" > "${scenario}.default.1.body"
  echo "1" > "${scenario}.default.1.rc"

  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        LOCK="false" \
        CHECK_STATE_LOCK="true" \
        AUTO_RELEASE_STALE_LOCK="false" \
    >"${TMP_ROOT}/t5.log"
  local rc=$?

  assert_eq "lock held exit" "1" "${rc}"
  assert_file_contains "lock held status" "${TMP_ROOT}/output" "^apply_status=failure$"
  assert_file_contains "lock held not released" "${TMP_ROOT}/output" "^lock_released=false$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 6: State lock held, auto-release succeeds
# ─────────────────────────────────────────────────────────────────────────────
test_lock_autorelease_succeeds() {
  local tf_dir="${TMP_ROOT}/t6"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t6.scenario"
  # Order of terraform calls in this scenario:
  #   1. plan -lock=true -detailed-exitcode <plan>   → default.1 (lock error)
  #   2. force-unlock -force <id>                    → force-unlock.1
  #   3. plan -lock=true -detailed-exitcode <plan>   → default.2 (no changes)
  #   4. apply -no-color -lock=false -auto-approve <plan> → default.3 (success)

  # Call 1: plan with lock → error mentioning lock with a UUID
  cat > "${scenario}.default.1.body" <<EOF
Error acquiring the state lock
Lock Info:
  ID:        a1b2c3d4-e5f6-a7b8-c9d0-e1f2a3b4c5d6
  Operation: OperationTypeApply
EOF
  echo "1" > "${scenario}.default.1.rc"

  # Call 2: force-unlock
  echo "ok" > "${scenario}.force-unlock.1.body"
  echo "0" > "${scenario}.force-unlock.1.rc"

  # Call 3: plan again after unlock — no changes
  echo "No changes." > "${scenario}.default.2.body"
  echo "0" > "${scenario}.default.2.rc"

  # Call 4: apply succeeds
  echo "ok" > "${scenario}.default.3.body"
  echo "0" > "${scenario}.default.3.rc"

  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        LOCK="false" \
        CHECK_STATE_LOCK="true" \
        AUTO_RELEASE_STALE_LOCK="true" \
    >"${TMP_ROOT}/t6.log"
  local rc=$?

  assert_eq "lock autorelease exit" "0" "${rc}"
  assert_file_contains "lock released true" "${TMP_ROOT}/output" "^lock_released=true$"
  assert_file_contains "lock autorelease success status" "${TMP_ROOT}/output" "^apply_status=success$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 7: Two-phase apply — both succeed
# ─────────────────────────────────────────────────────────────────────────────
test_two_phase_success() {
  local tf_dir="${TMP_ROOT}/t7"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t7.scenario"
  # Phase 1: targeted apply — signature "-target=module.vpc"
  echo "phase 1 ok" > "${scenario}.-target=module.vpc.1.body"
  echo "0" > "${scenario}.-target=module.vpc.1.rc"
  # Phase 2: full apply — default signature
  echo "phase 2 ok" > "${scenario}.default.1.body"
  echo "0" > "${scenario}.default.1.rc"

  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        LOCK="false" \
        CHECK_STATE_LOCK="false" \
        PHASE_1_TARGETS="module.vpc" \
    >"${TMP_ROOT}/t7.log"
  local rc=$?

  assert_eq "two-phase success exit" "0" "${rc}"
  assert_file_contains "two-phase success status" "${TMP_ROOT}/output" "^apply_status=success$"
  assert_file_contains "two-phase attempt count = 2" "${TMP_ROOT}/output" "^attempt_count=2$"
  assert_file_contains "two-phase no rollback" "${TMP_ROOT}/output" "^rolled_back=false$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 8: Phase 2 fails, auto-rollback succeeds
# ─────────────────────────────────────────────────────────────────────────────
test_two_phase_rollback() {
  local tf_dir="${TMP_ROOT}/t8"
  mkdir -p "${tf_dir}"
  touch "${tf_dir}/plan.tfplan"

  write_mock
  reset_counters
  local scenario="${TMP_ROOT}/t8.scenario"
  # Phase 1: targeted apply succeeds
  echo "phase 1 ok" > "${scenario}.-target=module.vpc.1.body"
  echo "0" > "${scenario}.-target=module.vpc.1.rc"
  # Phase 2: full apply fails (default signature)
  echo "phase 2 failed" > "${scenario}.default.1.body"
  echo "1" > "${scenario}.default.1.rc"
  # Rollback: destroy target succeeds (signature = "destroy")
  echo "rollback ok" > "${scenario}.destroy.1.body"
  echo "0" > "${scenario}.destroy.1.rc"

  run_script "${tf_dir}" "${scenario}" \
    env TERRAFORM_DIR="${tf_dir}" \
        PLAN_FILE="plan.tfplan" \
        LOCK="false" \
        CHECK_STATE_LOCK="false" \
        PHASE_1_TARGETS="module.vpc" \
        AUTO_ROLLBACK="true" \
    >"${TMP_ROOT}/t8.log"
  local rc=$?

  assert_eq "rollback exit" "1" "${rc}"
  assert_file_contains "rollback status failure" "${TMP_ROOT}/output" "^apply_status=failure$"
  assert_file_contains "rollback flag set" "${TMP_ROOT}/output" "^rolled_back=true$"
}

# ─────────────────────────────────────────────────────────────────────────────
# Runner
# ─────────────────────────────────────────────────────────────────────────────
PASS=0
FAIL=0
for t in \
  test_happy_path \
  test_retry_succeeds \
  test_retry_exhausted \
  test_non_retryable_error \
  test_lock_no_autorelease \
  test_lock_autorelease_succeeds \
  test_two_phase_success \
  test_two_phase_rollback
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

# Cleanup
rm -rf "${TMP_ROOT}"

exit ${FAIL}
