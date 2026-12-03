#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

./scripts/check-pins.sh

KERNEL_CACHE_IMAGE="${KERNEL_CACHE_IMAGE:-localhost/gelatinous-kernel-cache}"
FORCE_REBUILD="${FORCE_REBUILD:-0}"

tag="$(./scripts/kernel-cache-tag.sh)"
ref="${KERNEL_CACHE_IMAGE}:${tag}"

if [[ "${FORCE_REBUILD}" != "1" ]] && podman image exists "${ref}"; then
    echo "Kernel cache image already exists: ${ref}"
    exit 0
fi

echo "Building kernel cache image ${ref}..."
podman build \
    --tag "${ref}" \
    --file Containerfile.kernel .

echo "Kernel cache image built successfully: ${ref}"
