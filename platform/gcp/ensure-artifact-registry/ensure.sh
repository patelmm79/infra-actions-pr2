#!/usr/bin/env bash
# ensure.sh — Idempotently ensure an Artifact Registry (Docker format) repo exists.
#
# Exits 0 if the repo exists (created or pre-existing). Exits non-zero on any
# other gcloud error. The `created` output is set to "true" if this call
# created the repo, "false" otherwise. The `repository_url` output is the
# full registry hostname: ${LOCATION}-docker.pkg.dev/${PROJECT_ID}/${REPO_ID}.
#
# Design note: We do *not* use the describe-then-create pattern (which is
# racy — two concurrent callers can both see "doesn't exist" and both
# attempt create; the second fails). Instead we just call `create` and
# treat ALREADY_EXISTS as success, which is the standard idempotent-create
# idiom. This is correct under arbitrary concurrency.
#
# Inputs (env vars):
#   PROJECT_ID — required, GCP project
#   REPO_ID    — required, repository name
#   LOCATION   — optional, default us-central1
#   DESCRIPTION — optional, default empty
#
# Outputs (stdout, KEY=VALUE):
#   repository_url
#   created     (true|false)
#
# Writes the same KEY=VALUE pairs to GITHUB_OUTPUT if that env var is set
# (the standard GitHub Actions step-output convention).

set -euo pipefail

PROJECT_ID="${PROJECT_ID:-}"
REPO_ID="${REPO_ID:-}"
LOCATION="${LOCATION:-us-central1}"
DESCRIPTION="${DESCRIPTION:-}"

if [[ -z "${PROJECT_ID}" ]]; then
  echo "::error::PROJECT_ID is required" >&2
  exit 1
fi
if [[ -z "${REPO_ID}" ]]; then
  echo "::error::REPO_ID is required" >&2
  exit 1
fi

REPO_URL="${LOCATION}-docker.pkg.dev/${PROJECT_ID}/${REPO_ID}"
OUTPUT_FILE="${GITHUB_OUTPUT:-/dev/null}"

write_output() {
  if [[ "${OUTPUT_FILE}" != "/dev/null" ]]; then
    echo "$1" >> "${OUTPUT_FILE}"
  fi
  echo "$1"
}

# Build the create command as an array so quoting is safe and we can
# conditionally include --description without weird concatenation.
CREATE_ARGS=(
  gcloud artifacts repositories create "${REPO_ID}"
  --repository-format=docker
  --location="${LOCATION}"
  --project="${PROJECT_ID}"
)
if [[ -n "${DESCRIPTION}" ]]; then
  CREATE_ARGS+=(--description="${DESCRIPTION}")
fi

# Run create, capture output. If it fails, inspect the error to see if
# the repo already exists (race-safe). Anything else is a real failure.
CREATE_OUTPUT_FILE="$(mktemp)"
CREATE_EXIT=0
"${CREATE_ARGS[@]}" >"${CREATE_OUTPUT_FILE}" 2>&1 || CREATE_EXIT=$?

if [[ ${CREATE_EXIT} -eq 0 ]]; then
  echo "::notice::Created Artifact Registry repository: ${REPO_URL}"
  write_output "repository_url=${REPO_URL}"
  write_output "created=true"
  rm -f "${CREATE_OUTPUT_FILE}"
  exit 0
fi

# Non-zero exit. Check the error for the ALREADY_EXISTS signature.
# gcloud prints a multi-line error; we grep the body for the canonical
# "already exists" message.
if grep -qiE "already exists|alreadyExists|ALREADY_EXISTS" "${CREATE_OUTPUT_FILE}"; then
  echo "::notice::Artifact Registry repository already exists: ${REPO_URL}"
  write_output "repository_url=${REPO_URL}"
  write_output "created=false"
  rm -f "${CREATE_OUTPUT_FILE}"
  exit 0
fi

# Real failure — surface the gcloud error verbatim and exit non-zero.
echo "::error::Failed to create Artifact Registry repository ${REPO_ID} in ${LOCATION} (exit ${CREATE_EXIT}):" >&2
cat "${CREATE_OUTPUT_FILE}" >&2
rm -f "${CREATE_OUTPUT_FILE}"
exit ${CREATE_EXIT}
