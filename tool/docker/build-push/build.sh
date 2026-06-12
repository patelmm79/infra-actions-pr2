#!/usr/bin/env bash
# build.sh — Build and push a Docker image to GCP Artifact Registry.
#
# This is the bash extracted from build-push/action.yml so it can be unit
# tested without the GitHub Actions runtime. The action's composite steps
# call into this script via `run: bash $GITHUB_ACTION_PATH/build.sh`.
#
# Required env (set by the action's `env:` mapping from ${{ inputs.* }}):
#   INPUT_PROJECT_ID, INPUT_REGION, INPUT_IMAGE_NAME,
#   INPUT_DOCKERFILE_PATH, INPUT_TAG, INPUT_BUILD_ARGS,
#   INPUT_CACHE_FROM, INPUT_CACHE_TAG
# Required env (set by the GitHub Actions runtime):
#   GITHUB_OUTPUT — file to append image_url / digest outputs
set -euo pipefail

PROJECT_ID="${INPUT_PROJECT_ID}"
REGION="${INPUT_REGION}"
IMAGE_NAME="${INPUT_IMAGE_NAME}"
DOCKERFILE_PATH="${INPUT_DOCKERFILE_PATH}"
TAG="${INPUT_TAG}"
BUILD_ARGS="${INPUT_BUILD_ARGS:-}"
CACHE_FROM="${INPUT_CACHE_FROM:-}"
CACHE_TAG="${INPUT_CACHE_TAG:-}"

# Configure Docker auth for Artifact Registry
gcloud auth configure-docker \
  "${REGION}-docker.pkg.dev" \
  --quiet

# Set image metadata
IMAGE_URL="${REGION}-docker.pkg.dev/${PROJECT_ID}/${IMAGE_NAME}:${TAG}"
echo "image_url=${IMAGE_URL}" >> "${GITHUB_OUTPUT}"
echo "Image URL: ${IMAGE_URL}"

# Build image — thread --cache-from if cache_from is set
CACHE_FROM_ARGS=()
if [[ -n "${CACHE_FROM}" ]]; then
  CACHE_FROM_ARGS=(--cache-from="${CACHE_FROM}")
fi
# shellcheck disable=SC2086
docker build \
  -f "${DOCKERFILE_PATH}" \
  -t "${IMAGE_URL}" \
  ${BUILD_ARGS} \
  "${CACHE_FROM_ARGS[@]}" \
  .

# Push image
docker push "${IMAGE_URL}"
FULL_DIGEST=$(docker inspect --format='{{index .RepoDigests 0}}' "${IMAGE_URL}")
# Extract sha256:hex portion only
DIGEST="${FULL_DIGEST#*@}"
echo "digest=${DIGEST}" >> "${GITHUB_OUTPUT}"
echo "Pushed image digest: ${DIGEST}"

# Push cache tag if set — this is what the next run will pull as
# --cache-from. Tag the same image manifest at an extra ref so the
# layer reuse works without re-pushing all the bytes.
if [[ -n "${CACHE_TAG}" ]]; then
  CACHE_IMAGE_URL="${REGION}-docker.pkg.dev/${PROJECT_ID}/${IMAGE_NAME}:${CACHE_TAG}"
  echo "::notice::Pushing cache tag image: ${CACHE_IMAGE_URL}"
  docker push "${CACHE_IMAGE_URL}"
fi
