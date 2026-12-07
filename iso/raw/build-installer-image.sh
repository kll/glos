#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPO_ROOT}"

FLAVOR="${1:-${FLAVOR:-work}}"
TAG="${2:-${IMAGE_TAG:-dev}}"
SOURCE_IMAGE="${SOURCE_IMAGE:-localhost/gelatinous-${FLAVOR}:${TAG}}"
OUT_IMAGE="${OUT_IMAGE:-localhost/gelatinous-${FLAVOR}-installer:${TAG}}"

case "${FLAVOR}" in
    work|gaming|gaming-nvidia) ;;
    *)
        echo "ERROR: unknown flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
        exit 1
        ;;
esac

if ! podman image exists "${SOURCE_IMAGE}"; then
    echo "ERROR: source OS image '${SOURCE_IMAGE}' not found in local podman storage" >&2
    exit 1
fi

chmod -R go-w iso/raw/src
chmod 0755 \
    iso/raw/src/usr/libexec/gelatinous-live-definitions \
    iso/raw/src/usr/libexec/gelatinous-live-iso \
    iso/raw/src/usr/libexec/gelatinous-live-setup \
    iso/raw/src/usr/libexec/gelatinous-sysinstall-post

echo "Building ADR-0001 live installer image ${OUT_IMAGE} from ${SOURCE_IMAGE}..."
podman build \
    --build-arg "SOURCE_IMAGE=${SOURCE_IMAGE}" \
    --tag "${OUT_IMAGE}" \
    --file iso/raw/Containerfile .

bootc_label="$(podman inspect "${OUT_IMAGE}" --format '{{ index .Config.Labels "containers.bootc" }}')"
flavor_label="$(podman inspect "${OUT_IMAGE}" --format '{{ index .Config.Labels "io.gelatinous.flavor" }}')"
installer_label="$(podman inspect "${OUT_IMAGE}" --format '{{ index .Config.Labels "io.gelatinous.installer" }}')"

if [[ "${bootc_label}" != "1" || "${flavor_label}" != "${FLAVOR}" || "${installer_label}" != "1" ]]; then
    echo "ERROR: unexpected labels on ${OUT_IMAGE} (bootc=${bootc_label}, flavor=${flavor_label}, installer=${installer_label})" >&2
    exit 1
fi

echo "ADR-0001 live installer image ready: ${OUT_IMAGE}"
