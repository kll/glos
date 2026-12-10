#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

PROBE_DIR=""
DIGEST_DIR=""
LOGGED_IN=0

cleanup() {
    local rc=$?
    if [[ -n "${PROBE_DIR}" && -d "${PROBE_DIR}" ]]; then
        fusermount3 -u "${PROBE_DIR}/merged" >/dev/null 2>&1 || umount "${PROBE_DIR}/merged" >/dev/null 2>&1 || true
        rm -rf "${PROBE_DIR}" >/dev/null 2>&1 || true
    fi
    if [[ -n "${DIGEST_DIR}" && -d "${DIGEST_DIR}" ]]; then
        rm -rf "${DIGEST_DIR}" >/dev/null 2>&1 || true
    fi
    if [[ "${LOGGED_IN}" -eq 1 && -n "${IMAGE_REGISTRY:-}" ]]; then
        podman logout "${IMAGE_REGISTRY}" >/dev/null 2>&1 || true
    fi
    return "${rc}"
}
trap cleanup EXIT

FLAVOR="${1:-${FLAVOR:-work}}"
case "${FLAVOR}" in
    work|gaming|gaming-nvidia) ;;
    *)
        echo "ERROR: unknown flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
        exit 1
        ;;
esac

if [[ -z "${PUBLISH_MODE:-}" ]]; then
    if [[ "${PUBLISH:-0}" == "1" ]]; then
        PUBLISH_MODE="release"
    else
        PUBLISH_MODE="none"
    fi
fi
case "${PUBLISH_MODE}" in
    none|release|prerelease) ;;
    *)
        echo "ERROR: unknown PUBLISH_MODE '${PUBLISH_MODE}' (expected none, release, or prerelease)" >&2
        exit 1
        ;;
esac

PRERELEASE_SLUG="${PRERELEASE_SLUG:-}"
if [[ "${PUBLISH_MODE}" == "prerelease" ]]; then
    if [[ ! "${PRERELEASE_SLUG}" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]]; then
        echo "ERROR: invalid or missing PRERELEASE_SLUG='${PRERELEASE_SLUG}' for PUBLISH_MODE=prerelease" >&2
        exit 1
    fi
fi

echo "Runner diagnostics:"
uname -r || true
nproc || true
if command -v free >/dev/null 2>&1; then
    free -h
else
    head -n 3 /proc/meminfo
fi
df -h || true
podman --version

# Auto-detect the best working Podman storage driver in CI containers without modifying local dev hosts.
if [[ -z "${STORAGE_DRIVER:-}" ]] && { [[ "${CI_CONFIGURE_STORAGE:-0}" == "1" ]] || { [[ -n "${GITHUB_ACTIONS:-}" ]] && [[ "$(id -u)" -eq 0 ]]; }; }; then
    mkdir -p /var/lib/containers /etc/containers
    fs_type="$(stat -f -c '%T' /var/lib/containers 2>/dev/null || echo unknown)"
    chosen_driver=""

    probe_mount_overlay() {
        PROBE_DIR="$(mktemp -d /var/lib/containers/.probe.XXXXXX)"
        mkdir -p "${PROBE_DIR}/lower" "${PROBE_DIR}/upper" "${PROBE_DIR}/work" "${PROBE_DIR}/merged" "${PROBE_DIR}/root" "${PROBE_DIR}/run"
        if mount -t overlay overlay \
            -o "lowerdir=${PROBE_DIR}/lower,upperdir=${PROBE_DIR}/upper,workdir=${PROBE_DIR}/work" \
            "${PROBE_DIR}/merged" >/dev/null 2>&1; then
            umount "${PROBE_DIR}/merged" >/dev/null 2>&1 || true
            if podman --root "${PROBE_DIR}/root" --runroot "${PROBE_DIR}/run" --storage-driver=overlay info >/dev/null 2>&1; then
                chosen_driver="overlay"
            fi
        fi
        rm -rf "${PROBE_DIR}"
        PROBE_DIR=""
        [[ "${chosen_driver}" == "overlay" ]]
    }

    probe_mount_fuse_overlayfs() {
        local fuse_bin
        fuse_bin="$(command -v fuse-overlayfs || true)"
        [[ -n "${fuse_bin}" && -r /dev/fuse && -w /dev/fuse ]] || return 1
        PROBE_DIR="$(mktemp -d /var/lib/containers/.probe.XXXXXX)"
        mkdir -p "${PROBE_DIR}/lower" "${PROBE_DIR}/upper" "${PROBE_DIR}/work" "${PROBE_DIR}/merged" "${PROBE_DIR}/root" "${PROBE_DIR}/run"
        if "${fuse_bin}" \
            -o "lowerdir=${PROBE_DIR}/lower,upperdir=${PROBE_DIR}/upper,workdir=${PROBE_DIR}/work" \
            "${PROBE_DIR}/merged" >/dev/null 2>&1; then
            fusermount3 -u "${PROBE_DIR}/merged" >/dev/null 2>&1 || umount "${PROBE_DIR}/merged" >/dev/null 2>&1 || true
            if podman --root "${PROBE_DIR}/root" --runroot "${PROBE_DIR}/run" \
                --storage-driver=overlay --storage-opt "overlay.mount_program=${fuse_bin}" info >/dev/null 2>&1; then
                chosen_driver="fuse-overlayfs"
            fi
        fi
        rm -rf "${PROBE_DIR}"
        PROBE_DIR=""
        [[ "${chosen_driver}" == "fuse-overlayfs" ]]
    }

    if [[ "${fs_type}" != "overlayfs" ]] && probe_mount_overlay; then
        cat > /etc/containers/storage.conf <<'EOF'
[storage]
driver = "overlay"

[storage.options.overlay]
mountopt = "nodev"
EOF
    elif probe_mount_fuse_overlayfs; then
        fuse_bin="$(command -v fuse-overlayfs)"
        cat > /etc/containers/storage.conf <<EOF
[storage]
driver = "overlay"

[storage.options.overlay]
mount_program = "${fuse_bin}"
EOF
    else
        chosen_driver="vfs"
        cat > /etc/containers/storage.conf <<'EOF'
[storage]
driver = "vfs"
EOF
        # Disable Buildah intermediate layer commits under vfs so large layers are not duplicated per step on SaaS runner disks.
        export BUILDAH_LAYERS=false
    fi

    echo "Podman storage configured: driver=${chosen_driver}, /var/lib/containers fs=${fs_type}, BUILDAH_LAYERS=${BUILDAH_LAYERS:-true}"
fi

BUILD_DATE="$(date -u +%Y%m%d)"
SHA_HEAD="${COMMIT_SHA:-${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || echo unknown)}}"
if [[ -n "${COMMIT_SHORT_SHA:-}" ]]; then
    SHORT_SHA="${COMMIT_SHORT_SHA}"
elif [[ -n "${SHA_HEAD}" && "${SHA_HEAD}" != "unknown" && ${#SHA_HEAD} -ge 8 ]]; then
    SHORT_SHA="${SHA_HEAD:0:8}"
else
    SHORT_SHA="$(git rev-parse --short=8 HEAD 2>/dev/null || echo dev)"
fi

IMAGE_REGISTRY="${IMAGE_REGISTRY:-ghcr.io}"
IMAGE_NAMESPACE="${IMAGE_NAMESPACE:-kll/glos}"
IMAGE_REGISTRY_USER="${IMAGE_REGISTRY_USER:-${GITHUB_ACTOR:-}}"
IMAGE_REGISTRY_PASSWORD="${IMAGE_REGISTRY_PASSWORD:-${GITHUB_TOKEN:-}}"
IMAGE_REPO="${IMAGE_REPO:-${IMAGE_REGISTRY}/${IMAGE_NAMESPACE}/${FLAVOR}}"
CI_OUT_DIR="${CI_OUT_DIR:-${REPO_ROOT}}"
mkdir -p "${CI_OUT_DIR}"
OUT_FILE="${CI_OUT_DIR}/${FLAVOR}-image.env"

extra_tags=()
case "${PUBLISH_MODE}" in
    none)
        IMAGE_NAME="localhost/gelatinous-${FLAVOR}"
        IMAGE_TAG="sha-${SHORT_SHA}"
        VERSION="${FLAVOR}-${BUILD_DATE}-${SHORT_SHA}"
        ;;
    release)
        IMAGE_NAME="${IMAGE_REPO}"
        IMAGE_TAG="sha-${SHORT_SHA}"
        VERSION="${FLAVOR}-${BUILD_DATE}-${SHORT_SHA}"
        extra_tags=("${BUILD_DATE}" "latest")
        ;;
    prerelease)
        IMAGE_NAME="${IMAGE_REPO}"
        IMAGE_TAG="test-${PRERELEASE_SLUG}-sha-${SHORT_SHA}"
        VERSION="${FLAVOR}-test-${PRERELEASE_SLUG}-${SHORT_SHA}"
        extra_tags=("test-${PRERELEASE_SLUG}")
        ;;
esac
PRIMARY_REF="${IMAGE_NAME}:${IMAGE_TAG}"

ENABLE_SSHD=0 \
IMAGE_NAME="${IMAGE_NAME}" \
IMAGE_TAG="${IMAGE_TAG}" \
VERSION="${VERSION}" \
SHA_HEAD="${SHA_HEAD}" \
    ./scripts/build-image.sh "${FLAVOR}"

podman builder prune -f || true
podman image prune -f || true
df -h /var/lib/containers || true

./scripts/test-image-contract.sh "${FLAVOR}" "${PRIMARY_REF}"

if [[ "${PUBLISH_MODE}" != "none" ]]; then
    : "${IMAGE_REGISTRY:?IMAGE_REGISTRY must be set when publishing}"
    : "${IMAGE_REGISTRY_USER:?IMAGE_REGISTRY_USER must be set when publishing}"
    : "${IMAGE_REGISTRY_PASSWORD:?IMAGE_REGISTRY_PASSWORD must be set when publishing}"
    : "${IMAGE_REPO:?IMAGE_REPO must be set when publishing}"

    DIGEST_DIR="$(mktemp -d)"
    primary_digest_file="${DIGEST_DIR}/primary.digest"

    printf '%s' "${IMAGE_REGISTRY_PASSWORD}" | podman login "${IMAGE_REGISTRY}" -u "${IMAGE_REGISTRY_USER}" --password-stdin
    LOGGED_IN=1

    podman push --digestfile="${primary_digest_file}" "${PRIMARY_REF}"
    sha_digest="$(tr -d '[:space:]' < "${primary_digest_file}")"
    if [[ ! "${sha_digest}" =~ ^sha256:[a-f0-9]{64}$ ]]; then
        echo "ERROR: unexpected pushed digest '${sha_digest}' for ${PRIMARY_REF}" >&2
        exit 1
    fi

    published_tags=("${IMAGE_TAG}")
    for tag in "${extra_tags[@]}"; do
        tag_ref="${IMAGE_REPO}:${tag}"
        tag_digest_file="${DIGEST_DIR}/${tag}.digest"
        podman tag "${PRIMARY_REF}" "${tag_ref}"
        podman push --digestfile="${tag_digest_file}" "${tag_ref}"
        tag_digest="$(tr -d '[:space:]' < "${tag_digest_file}")"
        if [[ "${tag_digest}" != "${sha_digest}" ]]; then
            echo "ERROR: digest mismatch pushing ${tag_ref}: got '${tag_digest}', expected '${sha_digest}'" >&2
            exit 1
        fi
        published_tags+=("${tag}")
    done

    tags_csv="$(IFS=,; echo "${published_tags[*]}")"
    cat > "${OUT_FILE}" <<EOF
IMAGE_FLAVOR=${FLAVOR}
IMAGE_REPO=${IMAGE_REPO}
IMAGE_DIGEST=${sha_digest}
IMAGE_REF=${IMAGE_REPO}@${sha_digest}
IMAGE_PRIMARY_TAG=${IMAGE_TAG}
IMAGE_TAGS=${tags_csv}
PUBLISH_MODE=${PUBLISH_MODE}
EOF
    chmod 0644 "${OUT_FILE}"
    echo "Published ${IMAGE_REPO} tags (${tags_csv}) -> ${sha_digest} (mode=${PUBLISH_MODE})"
else
    : > "${OUT_FILE}"
    chmod 0644 "${OUT_FILE}"
    echo "Validation-only CI build completed for ${PRIMARY_REF} (PUBLISH_MODE=${PUBLISH_MODE}; push skipped)."
fi
