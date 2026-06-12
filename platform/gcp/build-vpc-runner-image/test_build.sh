#!/usr/bin/env bash
# test_build.sh — Unit tests for build-vpc-runner-image/build.sh.
#
# Mocks the `docker` and `gcloud` binaries and runs build.sh with various
# input combinations. Verifies:
#   - no cache inputs → normal build, no --cache-from, 1 push
#   - cache_from set → --cache-from in docker build
#   - cache_from + cache_tag → --cache-from in build + 2 pushes
#   - cache_tag-only → no --cache-from, 2 pushes
#   - registry=gcr → gcr.io URL prefix
#   - Dockerfile missing → non-zero exit
#   - unknown registry → non-zero exit
#   - GITHUB_OUTPUT written correctly
#
# Run with: bash test_build.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${SCRIPT_DIR}/build.sh"

# Build a PATH where the first dir contains mock binaries
TMP_ROOT="$(mktemp -d)"
MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p "${MOCK_BIN}"
export PATH="${MOCK_BIN}:${PATH}"

CALL_LOG="${TMP_ROOT}/calls.log"
export CALL_LOG
: > "${CALL_LOG}"

# ─── Mock binaries ───────────────────────────────────────────────────────────

cat >"${MOCK_BIN}/docker" <<'MOCKEOF'
#!/usr/bin/env bash
echo "docker $*" >> "${CALL_LOG}"
if [[ "$1" == "push" ]]; then
  exit 0
fi
exit 0
MOCKEOF
chmod +x "${MOCK_BIN}/docker"

cat >"${MOCK_BIN}/gcloud" <<'MOCKEOF'
#!/usr/bin/env bash
echo "gcloud $*" >> "${CALL_LOG}"
exit 0
MOCKEOF
chmod +x "${MOCK_BIN}/gcloud"

reset_log() {
  rm -f "${CALL_LOG}"
  : > "${CALL_LOG}"
}

run_script() {
  local test_name="$1"
  shift
  local out_file="${TMP_ROOT}/${test_name}.output"
  rm -f "${out_file}"
  reset_log
  # Create a fake Dockerfile
  echo "FROM scratch" > "${TMP_ROOT}/Dockerfile.vpc-runner"
  INPUT_DOCKERFILE_PATH="${TMP_ROOT}/Dockerfile.vpc-runner" \
    GITHUB_OUTPUT="${out_file}" \
    env "$@" "${SCRIPT}" 2>&1
  return $?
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

count_pushes() {
  grep -cE "^docker push " "${CALL_LOG}" || echo 0
}

# ─── Test 1: no cache inputs → normal behavior, artifact-registry default ───
test_no_cache() {
  run_script "t1" \
    INPUT_PROJECT_ID="test-proj" \
    INPUT_REGION="us-central1" \
    INPUT_IMAGE_NAME="myrepo/vpc-runner" \
    INPUT_TAG="abc1234" \
    INPUT_CONTEXT_PATH="." \
    INPUT_CACHE_FROM="" \
    INPUT_CACHE_TAG="" \
    INPUT_REGISTRY="artifact-registry"
  local rc=$?
  assert_eq "no-cache exit 0" "0" "${rc}"
  assert_log_absent "no --cache-from in build" "\-\-cache-from"
  assert_log_contains "AR host in URL" "us\-central1\-docker\.pkg\.dev/test\-proj/myrepo/vpc\-runner:abc1234"
  local pushes
  pushes=$(count_pushes)
  assert_eq "exactly 1 push (no cache)" "1" "${pushes}"
}

# ─── Test 2: cache_from set → --cache-from appears ──────────────────────────
test_cache_from_only() {
  run_script "t2" \
    INPUT_PROJECT_ID="test-proj" \
    INPUT_REGION="us-central1" \
    INPUT_IMAGE_NAME="myrepo/vpc-runner" \
    INPUT_TAG="abc1234" \
    INPUT_CONTEXT_PATH="." \
    INPUT_CACHE_FROM="myrepo/vpc-runner:sha-previous" \
    INPUT_CACHE_TAG="" \
    INPUT_REGISTRY="artifact-registry"
  local rc=$?
  assert_eq "cache_from-only exit 0" "0" "${rc}"
  assert_log_contains "--cache-from in build" "\-\-cache-from=myrepo/vpc\-runner:sha\-previous"
  local pushes
  pushes=$(count_pushes)
  assert_eq "exactly 1 push with cache_from-only" "1" "${pushes}"
}

# ─── Test 3: cache_from + cache_tag → --cache-from + 2 pushes ───────────────
test_cache_from_and_cache_tag() {
  run_script "t3" \
    INPUT_PROJECT_ID="test-proj" \
    INPUT_REGION="us-central1" \
    INPUT_IMAGE_NAME="myrepo/vpc-runner" \
    INPUT_TAG="abc1234" \
    INPUT_CONTEXT_PATH="." \
    INPUT_CACHE_FROM="myrepo/vpc-runner:sha-previous" \
    INPUT_CACHE_TAG="cache-latest" \
    INPUT_REGISTRY="artifact-registry"
  local rc=$?
  assert_eq "cache_from+cache_tag exit 0" "0" "${rc}"
  assert_log_contains "--cache-from in build" "\-\-cache-from=myrepo/vpc\-runner:sha\-previous"
  local pushes
  pushes=$(count_pushes)
  assert_eq "2 pushes (main + cache-tag)" "2" "${pushes}"
  assert_log_contains "cache-tag push" "docker push .*cache-latest"
}

# ─── Test 4: cache_tag-only → no --cache-from, 2 pushes ──────────────────────
test_cache_tag_only() {
  run_script "t4" \
    INPUT_PROJECT_ID="test-proj" \
    INPUT_REGION="us-central1" \
    INPUT_IMAGE_NAME="myrepo/vpc-runner" \
    INPUT_TAG="abc1234" \
    INPUT_CONTEXT_PATH="." \
    INPUT_CACHE_FROM="" \
    INPUT_CACHE_TAG="cache-latest" \
    INPUT_REGISTRY="artifact-registry"
  local rc=$?
  assert_eq "cache_tag-only exit 0" "0" "${rc}"
  assert_log_absent "no --cache-from when cache_tag-only" "\-\-cache-from"
  local pushes
  pushes=$(count_pushes)
  assert_eq "2 pushes when cache_tag-only" "2" "${pushes}"
  assert_log_contains "main push" "docker push .*:abc1234"
  assert_log_contains "cache-tag push" "docker push .*cache-latest"
}

# ─── Test 5: registry=gcr → gcr.io URL prefix ───────────────────────────────
test_gcr_registry() {
  run_script "t5" \
    INPUT_PROJECT_ID="test-proj" \
    INPUT_REGION="us-central1" \
    INPUT_IMAGE_NAME="myrepo/vpc-runner" \
    INPUT_TAG="abc1234" \
    INPUT_CONTEXT_PATH="." \
    INPUT_CACHE_FROM="" \
    INPUT_CACHE_TAG="cache-latest" \
    INPUT_REGISTRY="gcr"
  local rc=$?
  assert_eq "gcr exit 0" "0" "${rc}"
  assert_log_contains "gcr.io in URL" "gcr\.io/test\-proj/myrepo/vpc\-runner:abc1234"
  assert_log_contains "gcr.io cache-tag push" "gcr\.io/test\-proj/myrepo/vpc\-runner:cache\-latest"
  assert_log_contains "gcr auth config" "gcloud auth configure\-docker gcr\.io"
}

# ─── Test 6: Dockerfile missing → non-zero exit ─────────────────────────────
test_missing_dockerfile() {
  local out_file="${TMP_ROOT}/t6.output"
  rm -f "${out_file}"
  reset_log
  INPUT_PROJECT_ID="test-proj" \
  INPUT_REGION="us-central1" \
  INPUT_IMAGE_NAME="myrepo/vpc-runner" \
  INPUT_TAG="abc1234" \
  INPUT_CONTEXT_PATH="." \
  INPUT_DOCKERFILE_PATH="/no/such/Dockerfile" \
  INPUT_CACHE_FROM="" \
  INPUT_CACHE_TAG="" \
  INPUT_REGISTRY="artifact-registry" \
  GITHUB_OUTPUT="${out_file}" \
    "${SCRIPT}" 2>&1
  local rc=$?
  assert_eq "missing Dockerfile exit 1" "1" "${rc}"
}

# ─── Test 7: unknown registry → non-zero exit ───────────────────────────────
test_unknown_registry() {
  local out_file="${TMP_ROOT}/t7.output"
  rm -f "${out_file}"
  reset_log
  INPUT_PROJECT_ID="test-proj" \
  INPUT_REGION="us-central1" \
  INPUT_IMAGE_NAME="myrepo/vpc-runner" \
  INPUT_TAG="abc1234" \
  INPUT_CONTEXT_PATH="." \
  INPUT_DOCKERFILE_PATH="${TMP_ROOT}/Dockerfile.vpc-runner" \
  INPUT_CACHE_FROM="" \
  INPUT_CACHE_TAG="" \
  INPUT_REGISTRY="ecr" \
  GITHUB_OUTPUT="${out_file}" \
    "${SCRIPT}" 2>&1
  local rc=$?
  assert_eq "unknown registry exit 1" "1" "${rc}"
}

# ─── Test 8: GITHUB_OUTPUT written correctly ────────────────────────────────
test_github_output() {
  run_script "t8" \
    INPUT_PROJECT_ID="test-proj" \
    INPUT_REGION="us-central1" \
    INPUT_IMAGE_NAME="myrepo/vpc-runner" \
    INPUT_TAG="abc1234" \
    INPUT_CONTEXT_PATH="." \
    INPUT_CACHE_FROM="" \
    INPUT_CACHE_TAG="" \
    INPUT_REGISTRY="artifact-registry"
  local out_file="${TMP_ROOT}/t8.output"
  grep -q "image_url=" "${out_file}" || { echo "FAIL: image_url not in GITHUB_OUTPUT"; return 1; }
  echo "PASS: image_url written to GITHUB_OUTPUT"
}

# ─── Runner ──────────────────────────────────────────────────────────────────
PASS=0
FAIL=0
for t in \
  test_no_cache \
  test_cache_from_only \
  test_cache_from_and_cache_tag \
  test_cache_tag_only \
  test_gcr_registry \
  test_missing_dockerfile \
  test_unknown_registry \
  test_github_output
do
  echo ""
  echo "═══ $t ═══"
  if "$t"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAILED: $t"
  fi
done

echo ""
echo "═══════════════════════════════════════════"
echo "  Passed: $PASS"
echo "  Failed: $FAIL"
echo "═══════════════════════════════════════════"

rm -rf "${TMP_ROOT}"
exit ${FAIL}
