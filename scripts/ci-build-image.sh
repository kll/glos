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

FLAVORS=()
if [[ $# -gt 0 ]]; then
    FLAVORS=("$@")
else
    FLAVORS=("${FLAVOR:-work}")
fi

declare -A seen_flavors=()
for flavor in "${FLAVORS[@]}"; do
    case "${flavor}" in
        work|gaming|gaming-nvidia) ;;
        *)
            echo "ERROR: unknown flavor '${flavor}' (expected work, gaming, or gaming-nvidia)" >&2
            exit 1
            ;;
    esac
    if [[ -n "${seen_flavors[${flavor}]:-}" ]]; then
        echo "ERROR: duplicate flavor '${flavor}' requested" >&2
        exit 1
    fi
    seen_flavors["${flavor}"]=1
done

if [[ ${#FLAVORS[@]} -gt 1 && -n "${IMAGE_REPO:-}" ]]; then
    echo "ERROR: custom IMAGE_REPO cannot be set when building multiple flavors (${FLAVORS[*]})" >&2
    exit 1
fi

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
        # quay.io/podman/stable ships /etc/containers/storage.*.conf.d/20-image_build.conf, which
        # forces fuse-overlayfs even after rewriting storage.conf and slows every commit ~2m+.
        rm -f /etc/containers/storage.rootful.conf.d/20-image_build.conf \
              /etc/containers/storage.rootless.conf.d/20-image_build.conf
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
    podman info --format 'Podman storage active: driver={{.Store.GraphDriverName}}, backing={{.Store.GraphStatus.BackingFilesystem}}, native_diff={{.Store.GraphStatus.NativeOverlayDiff}}, mount_program={{index .Store.GraphStatus "Mount Program"}}' 2>/dev/null || true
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

CUSTOM_IMAGE_REPO="${IMAGE_REPO:-}"
IMAGE_REGISTRY="${IMAGE_REGISTRY:-ghcr.io}"
IMAGE_NAMESPACE="${IMAGE_NAMESPACE:-kll/glos}"
IMAGE_REGISTRY_USER="${IMAGE_REGISTRY_USER:-${GITHUB_ACTOR:-}}"
IMAGE_REGISTRY_PASSWORD="${IMAGE_REGISTRY_PASSWORD:-${GITHUB_TOKEN:-}}"
CI_OUT_DIR="${CI_OUT_DIR:-${REPO_ROOT}}"
mkdir -p "${CI_OUT_DIR}"

gh_group_start() {
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        echo "::group::$1"
    else
        echo "=== $1 ==="
    fi
}

gh_group_end() {
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        echo "::endgroup::"
    fi
}

# Build and contract-test all requested flavors before pushing or pruning so shared
# intermediate stages (`base`, `gaming-base`) stay warm in Podman storage and
# publishing is all-or-nothing.
STAGE_CACHE_PULL="${STAGE_CACHE_PULL:-0}"
STAGE_CACHE_PUSH="${STAGE_CACHE_PUSH:-0}"
STAGE_CACHE_REPO="${STAGE_CACHE_REPO:-${IMAGE_REGISTRY}/${IMAGE_NAMESPACE}/build-cache}"

need_login=0
if [[ "${PUBLISH_MODE}" != "none" || "${STAGE_CACHE_PUSH}" == "1" ]]; then
    need_login=1
fi
if [[ "${need_login}" -eq 1 ]]; then
    : "${IMAGE_REGISTRY:?IMAGE_REGISTRY must be set when publishing or pushing stage cache}"
    : "${IMAGE_REGISTRY_USER:?IMAGE_REGISTRY_USER must be set when publishing or pushing stage cache}"
    : "${IMAGE_REGISTRY_PASSWORD:?IMAGE_REGISTRY_PASSWORD must be set when publishing or pushing stage cache}"
    printf '%s' "${IMAGE_REGISTRY_PASSWORD}" | podman login "${IMAGE_REGISTRY}" -u "${IMAGE_REGISTRY_USER}" --password-stdin
    LOGGED_IN=1
fi

# Normalize permissions before hashing system_files/ so hashes match build-image.sh.
chmod -R go-w system_files

BASE_STAGE_REF=""
GAMING_BASE_STAGE_REF=""
need_gaming_base=0
for flavor in "${FLAVORS[@]}"; do
    if [[ "${flavor}" == "gaming" || "${flavor}" == "gaming-nvidia" ]]; then
        need_gaming_base=1
    fi
done

ensure_cached_stage() {
    local stage="$1"
    local dep_ctx_name="${2:-}"
    local dep_ctx_ref="${3:-}"
    local hash stage_ref

    hash="$(python3 ./scripts/ci-stage-cache-hash.py --stage "${stage}")"
    stage_ref="${STAGE_CACHE_REPO}:${stage}-${hash}"

    if [[ "${STAGE_CACHE_PULL}" == "1" ]]; then
        gh_group_start "Stage cache lookup (${stage})"
        if podman manifest inspect "${stage_ref}" >/dev/null 2>&1; then
            echo "Stage cache HIT: ${stage_ref}; pulling..."
            if podman pull "${stage_ref}"; then
                gh_group_end
                printf '%s\n' "${stage_ref}" > "${CI_OUT_DIR}/.${stage}.ref"
                return 0
            fi
            echo "WARNING: failed to pull ${stage_ref}; rebuilding stage." >&2
        else
            echo "Stage cache MISS: ${stage_ref}"
        fi
        gh_group_end
    fi

    if [[ "${STAGE_CACHE_PUSH}" == "1" ]]; then
        gh_group_start "Build & cache stage (${stage})"
        local args=(--target "${stage}" --tag "${stage_ref}" --file Containerfile)
        if [[ -n "${dep_ctx_name}" && -n "${dep_ctx_ref}" ]]; then
            args+=(--build-context "${dep_ctx_name}=container-image://${dep_ctx_ref}")
        fi
        podman build "${args[@]}" .
        podman push "${stage_ref}"
        echo "Published stage cache: ${stage_ref}"
        gh_group_end
        printf '%s\n' "${stage_ref}" > "${CI_OUT_DIR}/.${stage}.ref"
    fi
}

if [[ "${STAGE_CACHE_PULL}" == "1" || "${STAGE_CACHE_PUSH}" == "1" ]]; then
    ensure_cached_stage base
    if [[ -s "${CI_OUT_DIR}/.base.ref" ]]; then
        BASE_STAGE_REF="$(tr -d '[:space:]' < "${CI_OUT_DIR}/.base.ref")"
        rm -f "${CI_OUT_DIR}/.base.ref"
    fi
    if [[ "${need_gaming_base}" -eq 1 ]]; then
        ensure_cached_stage gaming-base base "${BASE_STAGE_REF}"
        if [[ -s "${CI_OUT_DIR}/.gaming-base.ref" ]]; then
            GAMING_BASE_STAGE_REF="$(tr -d '[:space:]' < "${CI_OUT_DIR}/.gaming-base.ref")"
            rm -f "${CI_OUT_DIR}/.gaming-base.ref"
        fi
    fi
fi

declare -A flavor_repo flavor_primary_ref flavor_primary_tag flavor_extra_tags

for flavor in "${FLAVORS[@]}"; do
    image_repo="${CUSTOM_IMAGE_REPO:-${IMAGE_REGISTRY}/${IMAGE_NAMESPACE}/${flavor}}"
    extra_tags=()
    case "${PUBLISH_MODE}" in
        none)
            image_name="localhost/gelatinous-${flavor}"
            image_tag="sha-${SHORT_SHA}"
            version="${flavor}-${BUILD_DATE}-${SHORT_SHA}"
            ;;
        release)
            image_name="${image_repo}"
            image_tag="sha-${SHORT_SHA}"
            version="${flavor}-${BUILD_DATE}-${SHORT_SHA}"
            extra_tags=("${BUILD_DATE}" "latest")
            ;;
        prerelease)
            image_name="${image_repo}"
            image_tag="test-${PRERELEASE_SLUG}-sha-${SHORT_SHA}"
            version="${flavor}-test-${PRERELEASE_SLUG}-${SHORT_SHA}"
            extra_tags=("test-${PRERELEASE_SLUG}")
            ;;
    esac
    primary_ref="${image_name}:${image_tag}"

    flavor_repo["${flavor}"]="${image_repo}"
    flavor_primary_ref["${flavor}"]="${primary_ref}"
    flavor_primary_tag["${flavor}"]="${image_tag}"
    flavor_extra_tags["${flavor}"]="${extra_tags[*]:-}"

    gh_group_start "Build ${flavor} (${primary_ref})"
    ENABLE_SSHD=0 \
    IMAGE_NAME="${image_name}" \
    IMAGE_TAG="${image_tag}" \
    VERSION="${version}" \
    SHA_HEAD="${SHA_HEAD}" \
    BASE_STAGE_REF="${BASE_STAGE_REF}" \
    GAMING_BASE_STAGE_REF="${GAMING_BASE_STAGE_REF}" \
        ./scripts/build-image.sh "${flavor}"
    df -h /var/lib/containers || true
    gh_group_end

    gh_group_start "Contract tests (${flavor})"
    ./scripts/test-image-contract.sh "${flavor}" "${primary_ref}"
    gh_group_end

    if [[ "${PUBLISH_MODE}" == "none" ]]; then
        out_file="${CI_OUT_DIR}/${flavor}-image.env"
        : > "${out_file}"
        chmod 0644 "${out_file}"
        echo "Validation-only CI build completed for ${primary_ref} (PUBLISH_MODE=${PUBLISH_MODE}; push skipped)."
    fi
done

if [[ "${PUBLISH_MODE}" != "none" ]]; then
    DIGEST_DIR="$(mktemp -d)"

    for flavor in "${FLAVORS[@]}"; do
        image_repo="${flavor_repo[${flavor}]}"
        primary_ref="${flavor_primary_ref[${flavor}]}"
        image_tag="${flavor_primary_tag[${flavor}]}"
        out_file="${CI_OUT_DIR}/${flavor}-image.env"
        extra_tags=()
        if [[ -n "${flavor_extra_tags[${flavor}]}" ]]; then
            read -r -a extra_tags <<<"${flavor_extra_tags[${flavor}]}"
        fi

        primary_digest_file="${DIGEST_DIR}/${flavor}-primary.digest"

        gh_group_start "Push ${flavor} (${image_repo})"
        podman push --digestfile="${primary_digest_file}" "${primary_ref}"
        sha_digest="$(tr -d '[:space:]' < "${primary_digest_file}")"
        if [[ ! "${sha_digest}" =~ ^sha256:[a-f0-9]{64}$ ]]; then
            echo "ERROR: unexpected pushed digest '${sha_digest}' for ${primary_ref}" >&2
            exit 1
        fi

        published_tags=("${image_tag}")
        for tag in "${extra_tags[@]}"; do
            tag_ref="${image_repo}:${tag}"
            tag_digest_file="${DIGEST_DIR}/${flavor}-${tag}.digest"
            podman tag "${primary_ref}" "${tag_ref}"
            podman push --digestfile="${tag_digest_file}" "${tag_ref}"
            tag_digest="$(tr -d '[:space:]' < "${tag_digest_file}")"
            if [[ "${tag_digest}" != "${sha_digest}" ]]; then
                echo "ERROR: digest mismatch pushing ${tag_ref}: got '${tag_digest}', expected '${sha_digest}'" >&2
                exit 1
            fi
            published_tags+=("${tag}")
        done

        tags_csv="$(IFS=,; echo "${published_tags[*]}")"
        cat > "${out_file}" <<EOF
IMAGE_FLAVOR=${flavor}
IMAGE_REPO=${image_repo}
IMAGE_DIGEST=${sha_digest}
IMAGE_REF=${image_repo}@${sha_digest}
IMAGE_PRIMARY_TAG=${image_tag}
IMAGE_TAGS=${tags_csv}
PUBLISH_MODE=${PUBLISH_MODE}
EOF
        chmod 0644 "${out_file}"
        echo "Published ${image_repo} tags (${tags_csv}) -> ${sha_digest} (mode=${PUBLISH_MODE})"
        gh_group_end
    done
fi
