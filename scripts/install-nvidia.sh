#!/usr/bin/env bash
set -euo pipefail

CACHE_DIR="${GELATINOUS_CACHE_DIR:-/tmp/gelatinous-cache}"
MANIFEST="${1:-/tmp/gaming-nvidia.toml}"
NVIDIA_DRIVER_VERSION="${NVIDIA_DRIVER_VERSION:?NVIDIA_DRIVER_VERSION must be set}"
NVIDIA_RUN_SHA256="${NVIDIA_RUN_SHA256:?NVIDIA_RUN_SHA256 must be set}"

if [[ ! -s /usr/lib/gelatinous/ogc-kernel-release ]]; then
    echo "ERROR: /usr/lib/gelatinous/ogc-kernel-release is missing" >&2
    exit 1
fi
ogc_release="$(cat /usr/lib/gelatinous/ogc-kernel-release)"

mod_tar="${CACHE_DIR}/nvidia-modules-${ogc_release}.tar"
run_path="${CACHE_DIR}/nvidia-installer.run"
cache_json="${CACHE_DIR}/kernel-cache.json"
for req in "${mod_tar}" "${run_path}" "${cache_json}"; do
    if [[ ! -f "${req}" ]]; then
        echo "ERROR: missing prebuilt NVIDIA cache artifact: ${req}" >&2
        exit 1
    fi
done

python3 - "${cache_json}" "${ogc_release}" "${NVIDIA_DRIVER_VERSION}" "${NVIDIA_RUN_SHA256}" <<'PY'
import json
import sys

json_path, want_release, want_nv_ver, want_nv_sha = sys.argv[1:5]
with open(json_path, "r", encoding="utf-8") as f:
    meta = json.load(f)

checks = [
    ("ogc_release", want_release),
    ("nvidia_version", want_nv_ver),
    ("nvidia_sha256", want_nv_sha),
]
for key, expected in checks:
    got = meta.get(key)
    if got != expected:
        sys.exit(f"ERROR: NVIDIA kernel cache mismatch for {key}: cache='{got}', expected='{expected}'")
PY

echo "${NVIDIA_RUN_SHA256}  ${run_path}" | sha256sum --check --strict

# 1. Install prebuilt NVIDIA open kernel modules for OGC.
tar -C / -xf "${mod_tar}"
depmod -a "${ogc_release}"
for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
    modinfo -k "${ogc_release}" "${mod}" >/dev/null
done

# 2. Run NVIDIA userspace installer cleanly (--no-kernel-module, --no-install-libglvnd,
#    --compat32-libdir=lib/i386-linux-gnu, --no-systemd so exit status stays strict).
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
    if [[ ! -f "/usr/lib/modules/${ogc_release}/extra/nvidia/${mod}.ko.zst" ]]; then
        echo "ERROR: ${mod}.ko.zst missing after NVIDIA userspace install" >&2
        exit 1
    fi
    modinfo -k "${ogc_release}" "${mod}" >/dev/null
done

rpm -V libglvnd libglvnd-egl libglvnd-glx mesa-libGL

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
