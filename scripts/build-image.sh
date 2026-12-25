#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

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

if [[ "${MOK_SIGNED:-0}" == 1 ]]; then
    digest=$(sha256sum signing/payload/SHA256SUMS)
    MOK_PAYLOAD=${digest%% *}
fi
build_args=(
    --build-arg "MOK_PAYLOAD=${MOK_PAYLOAD:-}"
    --target "${FLAVOR}"
    --build-arg "ENABLE_SSHD=${ENABLE_SSHD}"
    --build-arg "VERSION=${VERSION}"
    --build-arg "SHA_HEAD=${SHA_HEAD}"
    --build-arg "IMAGE_CREATED=${IMAGE_CREATED}"
)
if [[ "${FLAVOR}" == "gaming-nvidia" && -n "${NVIDIA_CACHE_DIR:-}" && -d "${NVIDIA_CACHE_DIR}" ]]; then
    build_args+=(--build-context "nvidia-cache=${NVIDIA_CACHE_DIR}")
fi
if [[ -n "${BASE_STAGE_REF:-}" ]]; then
    build_args+=(--build-context "base=container-image://${BASE_STAGE_REF}")
fi
if [[ -n "${GAMING_BASE_STAGE_REF:-}" ]]; then
    build_args+=(--build-context "gaming-base=container-image://${GAMING_BASE_STAGE_REF}")
fi

echo "Building ${REF} (FLAVOR=${FLAVOR}, ENABLE_SSHD=${ENABLE_SSHD}, VERSION=${VERSION}, SHA=${SHA_HEAD:0:12})..."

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
