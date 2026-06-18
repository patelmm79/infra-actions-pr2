#!/usr/bin/env bash
# ensure.sh — Idempotently ensure a GCS bucket exists.
#
# Exits 0 if the bucket exists (created or pre-existing). Exits non-zero
# on any other gsutil error. The `created` output is "true" if this call
# created the bucket, "false" if it was already there.
#
# Race-safety: if two callers race to create the same bucket, the
# second `gsutil mb` fails with `BucketAlreadyExists`; we treat that as
# `created=false` (success). This matches the standard idempotent-
# create idiom used elsewhere in this repo (see ensure-artifact-registry).
#
# Inputs (env vars):
#   BUCKET        — required, bucket name (no gs:// prefix)
#   REGION        — required, GCP region (informational; bucket location
#                   is set via LOCATION)
#   PROJECT_ID    — optional, GCP project. If empty, uses the default
#                   project from the currently authenticated credentials.
#                   If non-empty, sets the active gcloud project.
#   LOCATION      — optional, default us
#   STORAGE_CLASS — optional, default STANDARD
#
# Outputs (written to $GITHUB_OUTPUT if set, also echoed to stdout):
#   created    (true|false)
#   bucket_url (gs://<bucket>)

set -euo pipefail

BUCKET="${BUCKET:-}"
REGION="${REGION:-}"
PROJECT_ID="${PROJECT_ID:-}"
LOCATION="${LOCATION:-us}"
STORAGE_CLASS="${STORAGE_CLASS:-STANDARD}"

if [[ -z "${BUCKET}" ]]; then
  echo "::error::BUCKET is required" >&2
  exit 1
fi
if [[ -z "${REGION}" ]]; then
  echo "::error::REGION is required" >&2
  exit 1
fi

OUTPUT_FILE="${GITHUB_OUTPUT:-}"
write_output() {
  if [[ -n "${OUTPUT_FILE}" ]]; then
    echo "$1" >> "${OUTPUT_FILE}"
  fi
  echo "$1"
}

# If PROJECT_ID was provided, set it as the active gcloud project. The
# `setup-gcloud` step in action.yml already does this when project_id
# is non-empty, but doing it again here makes the script work standalone
# (e.g. when called outside the action).
if [[ -n "${PROJECT_ID}" ]]; then
  gcloud config set project "${PROJECT_ID}" >/dev/null
fi

BUCKET_URL="gs://${BUCKET}"

# --- Check existence ---
# `gsutil ls -b` exits non-zero when the bucket doesn't exist. With
# `set -e` this would abort the script on the not-found path, so we
# suppress errexit locally for this command and check the rc manually.
if gsutil ls -b "${BUCKET_URL}" >/dev/null 2>&1; then
  echo "::notice::Bucket already exists: ${BUCKET_URL}"
  write_output "created=false"
  write_output "bucket_url=${BUCKET_URL}"
  exit 0
fi

# Bucket does not exist. Create it. Capture output so we can detect the
# race-loss case (BucketAlreadyExists).
CREATE_OUTPUT_FILE="$(mktemp)"
CREATE_EXIT=0
gsutil mb \
  -b on \
  -l "${LOCATION}" \
  -c "${STORAGE_CLASS}" \
  "${BUCKET_URL}" \
  >"${CREATE_OUTPUT_FILE}" 2>&1 || CREATE_EXIT=$?

if [[ ${CREATE_EXIT} -eq 0 ]]; then
  echo "::notice::Created GCS bucket: ${BUCKET_URL}"
  write_output "created=true"
  write_output "bucket_url=${BUCKET_URL}"
  rm -f "${CREATE_OUTPUT_FILE}"
  exit 0
fi

# Non-zero exit from `gsutil mb`. The only success-after-failure we
# accept is the race-loss case where another process created the
# bucket between our `ls` and our `mb`.
if grep -qiE "BucketAlreadyExists|already exists" "${CREATE_OUTPUT_FILE}"; then
  echo "::notice::Bucket already exists (race detected): ${BUCKET_URL}"
  write_output "created=false"
  write_output "bucket_url=${BUCKET_URL}"
  rm -f "${CREATE_OUTPUT_FILE}"
  exit 0
fi

# Real failure — surface the gsutil error verbatim and exit non-zero.
echo "::error::Failed to create GCS bucket ${BUCKET} in ${LOCATION} (exit ${CREATE_EXIT}):" >&2
cat "${CREATE_OUTPUT_FILE}" >&2
rm -f "${CREATE_OUTPUT_FILE}"
exit ${CREATE_EXIT}
