#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

./scripts/check-pins.sh
# CI runners can check out repositories with permissive umasks (e.g., 0777/0666) and Fedora user umask is 0002;
# strip group/world write bits before COPY system_files/ so RPM-owned dirs and systemd units stay clean.
chmod -R go-w system_files

FLAVOR="${1:-${FLAVOR:-work}}"
case "${FLAVOR}" in
    work|gaming|gaming-nvidia) ;;
    *)
        echo "ERROR: unknown flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
        exit 1
        ;;
esac

IMAGE_NAME="${IMAGE_NAME:-localhost/gelatinous-${FLAVOR}}"
IMAGE_TAG="${IMAGE_TAG:-dev}"
ENABLE_SSHD="${ENABLE_SSHD:-0}"
VERSION="${VERSION:-${FLAVOR}-${IMAGE_TAG}-$(date -u +%Y%m%d)}"
SHA_HEAD="${SHA_HEAD:-$(git describe --always --dirty --abbrev=40 2>/dev/null || echo unknown)}"
IMAGE_CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
REF="${IMAGE_NAME}:${IMAGE_TAG}"

build_args=(
    --target "${FLAVOR}"
    --build-arg "ENABLE_SSHD=${ENABLE_SSHD}"
    --build-arg "VERSION=${VERSION}"
    --build-arg "SHA_HEAD=${SHA_HEAD}"
    --build-arg "IMAGE_CREATED=${IMAGE_CREATED}"
)

if [[ "${FLAVOR}" == "gaming" || "${FLAVOR}" == "gaming-nvidia" ]]; then
    if [[ -z "${KERNEL_CACHE_IMAGE:-}" ]]; then
        cache_tag="$(./scripts/kernel-cache-tag.sh)"
        KERNEL_CACHE_IMAGE="localhost/gelatinous-kernel-cache:${cache_tag}"
    fi
    if ! podman image exists "${KERNEL_CACHE_IMAGE}"; then
        echo "ERROR: kernel cache image '${KERNEL_CACHE_IMAGE}' not found; run ./scripts/build-kernel-cache.sh first" >&2
        exit 1
    fi
    build_args+=(--build-arg "KERNEL_CACHE_IMAGE=${KERNEL_CACHE_IMAGE}")
    echo "Building ${REF} (FLAVOR=${FLAVOR}, KERNEL_CACHE=${KERNEL_CACHE_IMAGE}, ENABLE_SSHD=${ENABLE_SSHD}, VERSION=${VERSION}, SHA=${SHA_HEAD:0:12})..."
else
    echo "Building ${REF} (FLAVOR=${FLAVOR}, ENABLE_SSHD=${ENABLE_SSHD}, VERSION=${VERSION}, SHA=${SHA_HEAD:0:12})..."
fi

podman build \
    "${build_args[@]}" \
    --tag "${REF}" \
    --file Containerfile .

bootc_label="$(podman inspect "${REF}" --format '{{ index .Config.Labels "containers.bootc" }}')"
if [[ "${bootc_label}" != "1" ]]; then
    echo "ERROR: ${REF} missing containers.bootc=1 label (got '${bootc_label}')" >&2
    exit 1
fi
flavor_label="$(podman inspect "${REF}" --format '{{ index .Config.Labels "io.gelatinous.flavor" }}')"
if [[ "${flavor_label}" != "${FLAVOR}" ]]; then
    echo "ERROR: ${REF} missing io.gelatinous.flavor=${FLAVOR} label (got '${flavor_label}')" >&2
    exit 1
fi

echo "Image built and linted successfully: ${REF}"
