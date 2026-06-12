#!/usr/bin/env bash
# build.sh — Build and push a dedicated VPC runner Docker image to
# Artifact Registry or GCR.
#
# This is the bash extracted from build-vpc-runner-image/action.yml so
# it can be unit tested without the GitHub Actions runtime. The action's
# composite steps call into this script via
# `run: bash $GITHUB_ACTION_PATH/build.sh`.
#
# Required env (set by the action's `env:` mapping from ${{ inputs.* }}):
#   INPUT_PROJECT_ID, INPUT_REGION, INPUT_IMAGE_NAME,
#   INPUT_DOCKERFILE_PATH, INPUT_CONTEXT_PATH, INPUT_TAG,
#   INPUT_CACHE_FROM, INPUT_CACHE_TAG, INPUT_REGISTRY
# Required env (set by the GitHub Actions runtime):
#   GITHUB_OUTPUT — file to append image_url output
set -euo pipefail

PROJECT_ID="${INPUT_PROJECT_ID}"
REGION="${INPUT_REGION}"
IMAGE_NAME="${INPUT_IMAGE_NAME}"
DOCKERFILE="${INPUT_DOCKERFILE_PATH}"
CONTEXT="${INPUT_CONTEXT_PATH:-.}"
TAG="${INPUT_TAG}"
CACHE_FROM="${INPUT_CACHE_FROM:-}"
CACHE_TAG="${INPUT_CACHE_TAG:-}"
REGISTRY="${INPUT_REGISTRY}"

# Validate Dockerfile exists
if [[ ! -f "${DOCKERFILE}" ]]; then
  echo "::error::Dockerfile not found: ${DOCKERFILE}"
  exit 1
fi

# Configure Docker auth
if [[ "${REGISTRY}" == "artifact-registry" ]]; then
  REPO_HOST="${REGION}-docker.pkg.dev"
elif [[ "${REGISTRY}" == "gcr" ]]; then
  REPO_HOST="gcr.io"
else
  echo "::error::Unknown registry type: ${REGISTRY}. Must be 'artifact-registry' or 'gcr'."
  exit 1
fi
gcloud auth configure-docker "${REPO_HOST}" --quiet

# Build the image URL for the primary tag
if [[ "${REGISTRY}" == "artifact-registry" ]]; then
  IMAGE_URL="${REGION}-docker.pkg.dev/${PROJECT_ID}/${IMAGE_NAME}:${TAG}"
else
  IMAGE_URL="gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${TAG}"
fi

echo "::notice::Building image: ${IMAGE_URL}"

# Thread --cache-from if cache_from is set
CACHE_FROM_ARGS=()
if [[ -n "${CACHE_FROM}" ]]; then
  CACHE_FROM_ARGS=(--cache-from="${CACHE_FROM}")
fi
# shellcheck disable=SC2086
docker build -f "${DOCKERFILE}" -t "${IMAGE_URL}" "${CACHE_FROM_ARGS[@]}" "${CONTEXT}"

echo "::notice::Pushing image: ${IMAGE_URL}"
docker push "${IMAGE_URL}"

# Push cache tag if set
if [[ -n "${CACHE_TAG}" ]]; then
  if [[ "${REGISTRY}" == "artifact-registry" ]]; then
    CACHE_IMAGE_URL="${REGION}-docker.pkg.dev/${PROJECT_ID}/${IMAGE_NAME}:${CACHE_TAG}"
  else
    CACHE_IMAGE_URL="gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${CACHE_TAG}"
  fi
  echo "::notice::Pushing cache tag image: ${CACHE_IMAGE_URL}"
  docker push "${CACHE_IMAGE_URL}"
fi

echo "::notice::Image pushed successfully: ${IMAGE_URL}"
echo "image_url=${IMAGE_URL}" >> "${GITHUB_OUTPUT}"
