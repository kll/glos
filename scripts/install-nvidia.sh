#!/usr/bin/env bash
set -euo pipefail

NVIDIA_DRIVER_VERSION="${NVIDIA_DRIVER_VERSION:?NVIDIA_DRIVER_VERSION must be set}"
NVIDIA_RUN_SHA256="${NVIDIA_RUN_SHA256:?NVIDIA_RUN_SHA256 must be set}"

fetch_nvidia_run() {
    local dest_dir="$1"
    local run_name="NVIDIA-Linux-x86_64-${NVIDIA_DRIVER_VERSION}.run"
    local dest_path="${dest_dir}/${run_name}"
    local tmp_path="${dest_path}.tmp.$$"
    local url

    mkdir -p "${dest_dir}"
    if [[ -f "${dest_path}" ]] && echo "${NVIDIA_RUN_SHA256}  ${dest_path}" | sha256sum --check --status; then
        echo "Using verified cached ${run_name} from ${dest_dir}"
        return 0
    fi

    rm -f "${tmp_path}"
    for base_url in \
        "https://download.nvidia.com/XFree86/Linux-x86_64/${NVIDIA_DRIVER_VERSION}" \
        "https://us.download.nvidia.com/XFree86/Linux-x86_64/${NVIDIA_DRIVER_VERSION}"; do
        url="${base_url}/${run_name}"
        echo "Fetching ${url}..."
        if curl --retry 3 --retry-all-errors -fsSL "${url}" -o "${tmp_path}"; then
            if echo "${NVIDIA_RUN_SHA256}  ${tmp_path}" | sha256sum --check --strict; then
                chmod 0644 "${tmp_path}"
                mv -f "${tmp_path}" "${dest_path}"
                return 0
            fi
            echo "WARNING: checksum mismatch for ${url}; trying next mirror if available" >&2
        else
            echo "WARNING: failed to download ${url}; trying next mirror if available" >&2
        fi
        rm -f "${tmp_path}"
    done

    echo "ERROR: failed to download and verify ${run_name}" >&2
    return 1
}

if [[ "${1:-}" == "--fetch-only" ]]; then
    dest_dir="${2:?usage: install-nvidia.sh --fetch-only <cache-dir>}"
    fetch_nvidia_run "${dest_dir}"
    exit 0
fi

MANIFEST="${1:-/tmp/gaming-nvidia.toml}"
AKMODS_KMODS_DIR="${AKMODS_KMODS_DIR:-/tmp/akmods-kmods}"
NVIDIA_CACHE_DIR="${NVIDIA_CACHE_DIR:-/var/cache/gelatinous-nvidia}"
NVIDIA_PREFETCH_DIR="${NVIDIA_PREFETCH_DIR:-/tmp/nvidia-cache}"

if [[ ! -s /usr/lib/gelatinous/ogc-kernel-release ]]; then
    echo "ERROR: /usr/lib/gelatinous/ogc-kernel-release is missing" >&2
    exit 1
fi
ogc_release="$(cat /usr/lib/gelatinous/ogc-kernel-release)"

shopt -s nullglob
kmod_rpms=("${AKMODS_KMODS_DIR}/kmod-nvidia-${ogc_release}-${NVIDIA_DRIVER_VERSION}-"*.rpm)
shopt -u nullglob
if [[ ${#kmod_rpms[@]} -ne 1 ]]; then
    echo "ERROR: expected exactly 1 kmod-nvidia RPM matching kmod-nvidia-${ogc_release}-${NVIDIA_DRIVER_VERSION}-*.rpm in ${AKMODS_KMODS_DIR}, found: ${kmod_rpms[*]:-none}" >&2
    ls -la "${AKMODS_KMODS_DIR}" >&2 || true
    exit 1
fi
kmod_rpm="${kmod_rpms[0]}"

# 1. Extract and verify prebuilt NVIDIA open kernel modules (.ko.xz) for OGC.
kmod_tmp="$(mktemp -d)"
rpm2cpio "${kmod_rpm}" | (cd "${kmod_tmp}" && cpio -idmu "./lib/modules/${ogc_release}/extra/nvidia/*" "./usr/lib/modules/${ogc_release}/extra/nvidia/*" 2>/dev/null || true)
kmod_src=""
for candidate in \
    "${kmod_tmp}/lib/modules/${ogc_release}/extra/nvidia" \
    "${kmod_tmp}/usr/lib/modules/${ogc_release}/extra/nvidia"; do
    if [[ -d "${candidate}" ]]; then
        kmod_src="${candidate}"
        break
    fi
done
if [[ -z "${kmod_src}" ]]; then
    echo "ERROR: extracted ${kmod_rpm} missing extra/nvidia modules for ${ogc_release}" >&2
    rm -rf "${kmod_tmp}"
    exit 1
fi

mod_dest="/usr/lib/modules/${ogc_release}/extra/nvidia"
install -d "${mod_dest}"
find "${kmod_src}" -maxdepth 1 -type f -name '*.ko.xz' -exec install -m0644 -t "${mod_dest}" {} +
rm -rf "${kmod_tmp}"

depmod -a "${ogc_release}"
for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
    if [[ ! -f "${mod_dest}/${mod}.ko.xz" ]]; then
        echo "ERROR: missing extracted ${mod_dest}/${mod}.ko.xz from ${kmod_rpm}" >&2
        exit 1
    fi
    vermagic="$(modinfo -k "${ogc_release}" -F vermagic "${mod}")"
    if [[ "${vermagic}" != "${ogc_release} "* ]]; then
        echo "ERROR: ${mod}.ko.xz vermagic '${vermagic}' does not match '${ogc_release}'" >&2
        exit 1
    fi
    mod_ver="$(modinfo -k "${ogc_release}" -F version "${mod}")"
    if [[ "${mod_ver}" != "${NVIDIA_DRIVER_VERSION}" ]]; then
        echo "ERROR: ${mod}.ko.xz version '${mod_ver}' does not match NVIDIA_DRIVER_VERSION '${NVIDIA_DRIVER_VERSION}'" >&2
        exit 1
    fi
done

# 2. Fetch, verify, and run NVIDIA userspace installer cleanly (--no-kernel-module, --no-install-libglvnd,
#    --compat32-libdir=lib/i386-linux-gnu, --no-systemd so exit status stays strict).
run_name="NVIDIA-Linux-x86_64-${NVIDIA_DRIVER_VERSION}.run"
prefetch_path="${NVIDIA_PREFETCH_DIR}/${run_name}"
if [[ -f "${prefetch_path}" ]] && echo "${NVIDIA_RUN_SHA256}  ${prefetch_path}" | sha256sum --check --status; then
    echo "Using pre-cached ${run_name} from ${NVIDIA_PREFETCH_DIR}"
    run_path="${prefetch_path}"
else
    fetch_nvidia_run "${NVIDIA_CACHE_DIR}"
    run_path="${NVIDIA_CACHE_DIR}/${run_name}"
fi
echo "${NVIDIA_RUN_SHA256}  ${run_path}" | sha256sum --check --strict

rm -rf /tmp/nvidia-source
sh "${run_path}" --extract-only --target /tmp/nvidia-source

mkdir -p /var/log
sh "${run_path}" \
    --silent \
    --no-kernel-module \
    --no-nouveau-check \
    --no-x-check \
    --no-check-for-alternate-installs \
    --no-rebuild-initramfs \
    --no-backup \
    --no-install-libglvnd \
    --no-libglx-indirect \
    --no-systemd \
    --glvnd-egl-config-path=/usr/share/glvnd/egl_vendor.d \
    --compat32-libdir=lib/i386-linux-gnu

# Remove the installer's stray unowned 64-bit /usr/lib/libGL.so.1 symlink so ldconfig does
# not serve a 64-bit libGL.so.1 from /lib ahead of /usr/lib64/libGL.so.1.
rm -f /usr/lib/libGL.so.1

# Dedicated nvidia-device-nodes.service creates /dev/nvidia* as root before the
# display manager starts, so /usr/bin/nvidia-modprobe does not need setuid root.
chmod 0755 /usr/bin/nvidia-modprobe
rm -f /usr/bin/nvidia-installer /usr/bin/nvidia-uninstall

# Install Vulkan ICD/layers, Vulkan SC ICD (under /usr/share), D-Bus policy, and systemd units/sleep hooks.
install -Dm0644 /tmp/nvidia-source/nvidia_icd.json /usr/share/vulkan/icd.d/nvidia_icd.json
install -Dm0644 /tmp/nvidia-source/nvidia_layers.json /usr/share/vulkan/implicit_layer.d/nvidia_layers.json
rm -f /etc/vulkan/icd.d/nvidia_icd.json /etc/vulkan/implicit_layer.d/nvidia_layers.json
rmdir /etc/vulkan/icd.d /etc/vulkan/implicit_layer.d /etc/vulkan 2>/dev/null || true

if [[ -f /etc/vulkansc/icd.d/nvidia_icd_vksc.json ]]; then
    install -Dm0644 /etc/vulkansc/icd.d/nvidia_icd_vksc.json /usr/share/vulkansc/icd.d/nvidia_icd_vksc.json
    rm -f /etc/vulkansc/icd.d/nvidia_icd_vksc.json
    rmdir /etc/vulkansc/icd.d /etc/vulkansc 2>/dev/null || true
fi

install -Dm0644 /tmp/nvidia-source/nvidia-dbus.conf /usr/share/dbus-1/system.d/nvidia-dbus.conf

for unit in \
    nvidia-suspend.service \
    nvidia-resume.service \
    nvidia-hibernate.service \
    nvidia-suspend-then-hibernate.service \
    nvidia-powerd.service; do
    install -Dm0644 "/tmp/nvidia-source/systemd/system/${unit}" "/usr/lib/systemd/system/${unit}"
done
install -Dm0755 /tmp/nvidia-source/systemd/system-sleep/nvidia /usr/lib/systemd/system-sleep/nvidia

# gaming-nvidia targets hosts with NVIDIA GPUs; disable systemd user-session freezing
# during suspend so upstream nvidia-sleep.sh VT switching cannot deadlock.
for dropin_dir in /tmp/nvidia-source/systemd/system/systemd-*.service.d; do
    install -Dm0644 "${dropin_dir}/nvidia-suspend-nofreeze.conf" \
        "/usr/lib/systemd/system/$(basename "${dropin_dir}")/nvidia-suspend-nofreeze.conf"
done

if [[ -f /tmp/nvidia-source/LICENSE ]]; then
    install -Dm0644 /tmp/nvidia-source/LICENSE /usr/share/doc/nvidia/LICENSE
fi

rm -rf /tmp/nvidia-source /var/log/nvidia-installer.log*
if [[ "${run_path}" == "${NVIDIA_CACHE_DIR}/"* ]] && ! mountpoint -q "${NVIDIA_CACHE_DIR}" 2>/dev/null; then
    rm -f "${run_path}"
fi

# 3. Install libva-nvidia-driver and nvidia-container-toolkit with Hummingbird & pubkey guards.
parse_manifest_section() {
    python3 - "${MANIFEST}" "$@" <<'PY'
import sys, tomllib

with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)
for section in sys.argv[2:]:
    pkgs = data.get(section, {}).get("packages")
    if not isinstance(pkgs, list) or not pkgs:
        sys.exit(f"ERROR: [{section}].packages must be a non-empty list in {sys.argv[1]}")
    for pkg in pkgs:
        print(pkg)
PY
}

mapfile -t fedora_pkgs < <(parse_manifest_section nvidia_fedora)
mapfile -t toolkit_pkgs < <(parse_manifest_section nvidia_toolkit)
mapfile -t forbidden < <(parse_manifest_section forbidden)

hum_before_file="$(mktemp)"
hum_after_file="$(mktemp)"
keys_before_file="$(mktemp)"
trap 'rm -f "${hum_before_file}" "${hum_after_file}" "${keys_before_file}"' EXIT

rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' \
    | awk -F'\t' '$2 ~ /\.hum[0-9]+(\.|$)/ {print $1}' \
    | sort -u > "${hum_before_file}"
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u > "${keys_before_file}" || true

dnf5 -y install --setopt=install_weak_deps=False --setopt=tsflags=nodocs "${fedora_pkgs[@]}"
dnf5 -y install --setopt=install_weak_deps=False --setopt=tsflags=nodocs \
    --enablerepo=nvidia-container-toolkit "${toolkit_pkgs[@]}"

for pkg in "${fedora_pkgs[@]}" "${toolkit_pkgs[@]}"; do
    if ! rpm -q --quiet "${pkg}" && ! rpm -q --quiet --whatprovides "${pkg}"; then
        echo "ERROR: expected NVIDIA package missing after install: ${pkg}" >&2
        exit 1
    fi
done
for pkg in "${forbidden[@]}"; do
    if rpm -q --quiet "${pkg}"; then
        echo "ERROR: forbidden package installed: ${pkg}" >&2
        exit 1
    fi
done

rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' > "${hum_after_file}"
python3 - "${hum_before_file}" "${hum_after_file}" <<'PY'
import re, sys

hum_re = re.compile(r"\.hum[0-9]+(\.|$)")
with open(sys.argv[1], "r", encoding="utf-8") as f:
    expected = [line.strip() for line in f if line.strip()]
installed = {}
with open(sys.argv[2], "r", encoding="utf-8") as f:
    for line in f:
        line = line.rstrip("\n")
        if line:
            pkg, rel = line.split("\t", 1)
            installed.setdefault(pkg, []).append(rel)
for pkg in expected:
    rels = installed.get(pkg)
    if not rels or any(not hum_re.search(r) for r in rels):
        sys.exit(f"ERROR: Hummingbird package {pkg} altered/removed: {rels}")
PY

mapfile -t new_keys < <(comm -13 "${keys_before_file}" <(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u) || true)
if [[ ${#new_keys[@]} -gt 0 ]]; then
    rpm -e "${new_keys[@]}"
fi

rm -rf /var/cache/dnf \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
       /var/log/dnf5.log* \
       /var/cache/ldconfig/aux-cache

install -d /usr/lib/gelatinous
printf '%s\n' "${NVIDIA_DRIVER_VERSION}" > /usr/lib/gelatinous/nvidia-driver-version
ldconfig

# 4. Verify kernel modules, RPM integrity, userspace artifacts, and 32-bit NVIDIA linking.
if compgen -G "/usr/lib/modules/${ogc_release}/extra/nvidia/*.ko" >/dev/null; then
    echo "ERROR: uncompressed .ko modules remain under /usr/lib/modules/${ogc_release}/extra/nvidia" >&2
    exit 1
fi
for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
    if [[ ! -f "/usr/lib/modules/${ogc_release}/extra/nvidia/${mod}.ko.xz" ]]; then
        echo "ERROR: ${mod}.ko.xz missing after NVIDIA userspace install" >&2
        exit 1
    fi
    modinfo -k "${ogc_release}" "${mod}" >/dev/null
done

rpm -V libglvnd libglvnd-egl libglvnd-glx libglvnd-gles mesa-libGL

for req_file in \
    /usr/bin/nvidia-smi \
    /usr/bin/nvidia-ctk \
    /usr/lib64/dri/nvidia_drv_video.so \
    /usr/lib64/libGLX_nvidia.so.0 \
    /usr/lib64/libEGL_nvidia.so.0 \
    /usr/lib/i386-linux-gnu/libGLX_nvidia.so.0 \
    /usr/lib/i386-linux-gnu/libEGL_nvidia.so.0 \
    /usr/share/glvnd/egl_vendor.d/10_nvidia.json \
    /usr/share/vulkan/icd.d/nvidia_icd.json \
    /usr/share/vulkan/implicit_layer.d/nvidia_layers.json \
    /usr/share/dbus-1/system.d/nvidia-dbus.conf; do
    if [[ ! -e "${req_file}" ]]; then
        echo "ERROR: expected NVIDIA artifact missing: ${req_file}" >&2
        exit 1
    fi
done

if ! compgen -G "/usr/lib/firmware/nvidia/${NVIDIA_DRIVER_VERSION}/*.bin" >/dev/null; then
    echo "ERROR: NVIDIA GSP firmware missing under /usr/lib/firmware/nvidia/${NVIDIA_DRIVER_VERSION}" >&2
    exit 1
fi

for lib32 in /usr/lib/i386-linux-gnu/libGLX_nvidia.so.0 /usr/lib/i386-linux-gnu/libEGL_nvidia.so.0; do
    ld_out="$(/usr/lib/ld-linux.so.2 --list "${lib32}" 2>&1)"
    if grep -q "not found" <<<"${ld_out}"; then
        echo "ERROR: unresolved 32-bit dependencies for ${lib32}:" >&2
        grep "not found" <<<"${ld_out}" >&2
        exit 1
    fi
done

echo "Installed and verified NVIDIA ${NVIDIA_DRIVER_VERSION} (OGC ${ogc_release}) + libva-nvidia-driver + nvidia-container-toolkit"
