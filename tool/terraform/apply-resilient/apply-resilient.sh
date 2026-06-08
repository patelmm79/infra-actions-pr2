#!/usr/bin/env bash
# apply-resilient.sh — Resilient terraform apply.
#
# Wraps `terraform apply` with three opt-in resilience mechanisms:
#   1. Retry with exponential backoff for known transient errors.
#   2. State lock detection and optional auto-release.
#   3. Optional two-phase apply (targets first, full apply second) with
#      best-effort rollback of Phase 1 if Phase 2 fails.
#
# All input comes from environment variables (set by action.yml).
# Writes the following GITHUB_OUTPUT lines:
#   apply_status    success | partial_success | failure
#   attempt_count   N (number of apply attempts)
#   lock_released   true | false
#   rolled_back     true | false
set -uo pipefail

: "${TERRAFORM_DIR:=.}"
: "${PLAN_FILE:=plan.tfplan}"
: "${AUTO_APPROVE:=true}"
: "${LOCK:=true}"
: "${RETRY_ON:=}"
: "${MAX_RETRIES:=3}"
: "${BACKOFF_BASE_SECONDS:=5}"
: "${CHECK_STATE_LOCK:=true}"
: "${AUTO_RELEASE_STALE_LOCK:=false}"
: "${STALE_LOCK_THRESHOLD_MINUTES:=30}"
: "${LOCK_ID:=}"
: "${PHASE_1_TARGETS:=}"
: "${AUTO_ROLLBACK:=false}"

cd "${TERRAFORM_DIR}" || { echo "::error::terraform_dir not found: ${TERRAFORM_DIR}"; exit 1; }
if [[ ! -f "${PLAN_FILE}" ]] && [[ ! -f "${TERRAFORM_DIR}/${PLAN_FILE}" ]]; then
  echo "::error::plan_file not found: ${PLAN_FILE}"
  exit 1
fi

# ── Build common terraform args ─────────────────────────────────────────────
auto_approve_arg=""
if [[ "${AUTO_APPROVE}" == "true" ]]; then
  auto_approve_arg="-auto-approve"
fi

lock_arg="-lock=false"
if [[ "${LOCK}" == "true" ]]; then
  lock_arg="-lock=true"
fi

# ── State lock detection ───────────────────────────────────────────────────
lock_released="false"
attempt_count=0
apply_attempts=0
apply_status="failure"
final_rc=1
if [[ "${CHECK_STATE_LOCK}" == "true" ]]; then
  echo "Checking for active state lock…"
  lock_log="lock_check.log"
  set +e
  terraform plan -lock=true -detailed-exitcode "${PLAN_FILE}" >"${lock_log}" 2>&1
  lock_rc=$?
  set -e

  # If exit code is 2 (changes pending) or 0 (no changes) the lock is
  # working. If terraform couldn't acquire the lock, error will mention it.
  if grep -qiE "lock.*(held|timeout)|Error acquiring the state lock|Lock Info:" "${lock_log}"; then
    echo "::warning::Detected a state lock issue:"
    grep -iE "lock|Lock" "${lock_log}" | head -10

    if [[ "${AUTO_RELEASE_STALE_LOCK}" == "true" ]]; then
      target_lock_id="${LOCK_ID}"
      if [[ -z "${target_lock_id}" ]]; then
        # Try to extract the lock ID from the lock info output
        target_lock_id=$(grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "${lock_log}" | head -1 || true)
      fi
      if [[ -n "${target_lock_id}" ]]; then
        # Check lock age if we can
        echo "Attempting to force-unlock lock ${target_lock_id}…"
        if terraform force-unlock -force "${target_lock_id}" 2>>"${lock_log}"; then
          echo "Released lock ${target_lock_id}."
          lock_released="true"
        else
          echo "::error::Failed to force-unlock ${target_lock_id}."
          cat "${lock_log}" | tail -20
          final_rc=1
          apply_status="failure"
          {
            echo "apply_status=${apply_status}"
            echo "attempt_count=${attempt_count}"
            echo "lock_released=${lock_released}"
            echo "rolled_back=${rolled_back}"
          } >>"${GITHUB_OUTPUT:-/dev/null}"
          exit 1
        fi
      else
        echo "::error::Lock detected but no lock ID could be determined. Set inputs.lock_id or disable auto-release."
        final_rc=1
        apply_status="failure"
        {
          echo "apply_status=${apply_status}"
          echo "attempt_count=${attempt_count}"
          echo "lock_released=${lock_released}"
          echo "rolled_back=${rolled_back}"
        } >>"${GITHUB_OUTPUT:-/dev/null}"
        exit 1
      fi
    else
      echo "::error::State lock held. Set inputs.auto_release_stale_lock=true to release (use with care)."
      final_rc=1
      apply_status="failure"
      # Jump to output writing
      write_outputs_and_exit() {
        {
          echo "apply_status=${apply_status}"
          echo "attempt_count=${attempt_count}"
          echo "lock_released=${lock_released}"
          echo "rolled_back=${rolled_back}"
        } >>"${GITHUB_OUTPUT:-/dev/null}"
        exit ${final_rc}
      }
      write_outputs_and_exit
    fi
  else
    echo "No state lock detected."
  fi
fi

# ── Build retry predicate ──────────────────────────────────────────────────
# RETRY_ON is a comma-separated list of regex patterns. We OR them with -E.
# Spaces inside patterns are preserved (only leading/trailing whitespace
# and the comma separator are stripped).
retry_pattern=""
if [[ -n "${RETRY_ON}" ]]; then
  IFS=',' read -ra parts <<<"${RETRY_ON}"
  for i in "${!parts[@]}"; do
    p="${parts[$i]}"
    # Strip leading/trailing whitespace only
    p="${p#"${p%%[![:space:]]*}"}"
    p="${p%"${p##*[![:space:]]}"}"
    if [[ -n "${p}" ]]; then
      if [[ $i -gt 0 ]]; then
        retry_pattern+="|"
      fi
      retry_pattern+="${p}"
    fi
  done
fi

attempt_count=0
apply_attempts=0
apply_log="apply.log"

# ── Run a single apply attempt with optional retry loop ───────────────────
run_apply() {
  local plan_to_use="$1"
  local attempt=1
  local max_attempts=$((MAX_RETRIES + 1))
  apply_attempts=0

  while [[ ${attempt} -le ${max_attempts} ]]; do
    echo ""
    echo "═══ apply attempt ${attempt}/${max_attempts} ═══"
    attempt_count=$((attempt_count + 1))
    apply_attempts=$((apply_attempts + 1))

    set +e
    terraform apply -no-color ${lock_arg} ${auto_approve_arg} "${plan_to_use}" >"${apply_log}" 2>&1
    local rc=$?
    set -e

    if [[ ${rc} -eq 0 ]]; then
      echo "apply succeeded on attempt ${attempt}."
      return 0
    fi

    cat "${apply_log}"

    if [[ ${attempt} -ge ${max_attempts} ]]; then
      echo "::error::apply failed after ${max_attempts} attempt(s)."
      return 1
    fi

    if [[ -z "${retry_pattern}" ]]; then
      echo "::error::apply failed and no retry patterns configured (inputs.retry_on is empty)."
      return 1
    fi

    if ! grep -qiE "${retry_pattern}" "${apply_log}"; then
      echo "::error::apply failed with a non-retryable error (no pattern from inputs.retry_on matched)."
      return 1
    fi

    # Backoff: 0 means no sleep; otherwise sleep base*2^(attempt-1)
    if [[ "${BACKOFF_BASE_SECONDS}" != "0" ]]; then
      local sleep_for=$((BACKOFF_BASE_SECONDS << (attempt - 1)))
      echo "Retryable error detected. Backing off for ${sleep_for}s before retry ${attempt}/${max_attempts}…"
      sleep "${sleep_for}"
    else
      echo "Retryable error detected. Retrying immediately (backoff disabled)."
    fi

    attempt=$((attempt + 1))
  done

  return 1
}

# ── Optional Phase 1: apply targets first ─────────────────────────────────
phase_1_rc=0
if [[ -n "${PHASE_1_TARGETS}" ]]; then
  echo ""
  echo "═══ Phase 1: apply targets ${PHASE_1_TARGETS} ═══"
  phase1_log="phase1.log"
  # Build the -target args
  phase1_args=""
  IFS=',' read -ra targets <<<"${PHASE_1_TARGETS}"
  for t in "${targets[@]}"; do
    t="${t// /}"
    [[ -z "${t}" ]] && continue
    phase1_args+=" -target=${t}"
  done

  set +e
  terraform apply -no-color ${lock_arg} ${auto_approve_arg} ${phase1_args} >"${phase1_log}" 2>&1
  phase_1_rc=$?
  set -e
  attempt_count=$((attempt_count + 1))
  if [[ ${phase_1_rc} -ne 0 ]]; then
    echo "::error::Phase 1 (targeted apply) failed:"
    cat "${phase1_log}"
    final_rc=${phase_1_rc}
    apply_status="failure"
  else
    echo "Phase 1 succeeded."
  fi
fi

# ── Phase 2 (or single-phase) apply ──────────────────────────────────────
if [[ ${phase_1_rc} -eq 0 ]]; then
  if run_apply "${PLAN_FILE}"; then
    final_rc=0
    # If we did any retries inside run_apply, mark partial_success.
    # The counter was reset to 0 at the start of run_apply, so a value > 1
    # there means at least one retry happened.
    if [[ ${apply_attempts} -gt 1 ]]; then
      apply_status="partial_success"
    else
      apply_status="success"
    fi
  else
    final_rc=1
    apply_status="failure"
  fi
fi

# ── Optional rollback of Phase 1 ──────────────────────────────────────────
rolled_back="false"
if [[ "${AUTO_ROLLBACK}" == "true" ]] && [[ -n "${PHASE_1_TARGETS}" ]] && [[ ${final_rc} -ne 0 ]]; then
  echo ""
  echo "═══ Rolling back Phase 1 targets ═══"
  rollback_log="rollback.log"
  rollback_args=""
  IFS=',' read -ra targets <<<"${PHASE_1_TARGETS}"
  for t in "${targets[@]}"; do
    t="${t// /}"
    [[ -z "${t}" ]] && continue
    rollback_args+=" -target=${t}"
  done
  set +e
  terraform destroy -no-color ${lock_arg} -auto-approve ${rollback_args} >"${rollback_log}" 2>&1
  rollback_rc=$?
  set -e
  if [[ ${rollback_rc} -eq 0 ]]; then
    rolled_back="true"
    echo "Rollback completed."
  else
    echo "::warning::Rollback failed (this is best-effort). Inspect ${rollback_log}."
    cat "${rollback_log}" | tail -20
  fi
fi

# ── Write outputs ─────────────────────────────────────────────────────────
{
  echo "apply_status=${apply_status}"
  echo "attempt_count=${attempt_count}"
  echo "lock_released=${lock_released}"
  echo "rolled_back=${rolled_back}"
} >>"${GITHUB_OUTPUT:-/dev/null}"

exit ${final_rc}
