#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

patches=(packages/kernel-patches/*.patch)
if [[ ${#patches[@]} -eq 0 ]]; then
    echo "ERROR: no kernel patches found under packages/kernel-patches/" >&2
    exit 1
fi
mapfile -t sorted_patches < <(printf '%s\n' "${patches[@]}" | LC_ALL=C sort)

sha256sum \
    Containerfile.kernel \
    scripts/build-ogc-kernel.sh \
    scripts/build-nvidia-modules.sh \
    "${sorted_patches[@]}" \
    packages/fedora-44.repo \
    packages/RPM-GPG-KEY-fedora-44-primary \
    | sha256sum | cut -c1-16
