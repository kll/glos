#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

IMAGE_NAME="${IMAGE_NAME:-localhost/gelatinous-cosmic}"
IMAGE_TAG="${IMAGE_TAG:-dev}"
ENABLE_SSHD="${ENABLE_SSHD:-0}"
VERSION="${VERSION:-${IMAGE_TAG}-$(date -u +%Y%m%d)}"
SHA_HEAD="$(git describe --always --dirty --abbrev=40 2>/dev/null || echo unknown)"
IMAGE_CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
REF="${IMAGE_NAME}:${IMAGE_TAG}"

echo "Building ${REF} (ENABLE_SSHD=${ENABLE_SSHD}, VERSION=${VERSION}, SHA=${SHA_HEAD:0:12})..."

podman build \
    --build-arg "ENABLE_SSHD=${ENABLE_SSHD}" \
    --build-arg "VERSION=${VERSION}" \
    --build-arg "SHA_HEAD=${SHA_HEAD}" \
    --build-arg "IMAGE_CREATED=${IMAGE_CREATED}" \
    --tag "${REF}" \
    --file Containerfile .

bootc_label="$(podman inspect "${REF}" --format '{{ index .Config.Labels "containers.bootc" }}')"
if [[ "${bootc_label}" != "1" ]]; then
    echo "ERROR: ${REF} missing containers.bootc=1 label (got '${bootc_label}')" >&2
    exit 1
fi

echo "Image built and linted successfully: ${REF}"
