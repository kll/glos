#!/usr/bin/env bash
set -euo pipefail

CACHE_DIR="${GELATINOUS_CACHE_DIR:-/tmp/gelatinous-cache}"
OGC_TAR="${CACHE_DIR}/ogc.tar"
CACHE_JSON="${CACHE_DIR}/kernel-cache.json"
OGC_KERNEL_TAG="${OGC_KERNEL_TAG:?OGC_KERNEL_TAG must be set}"
OGC_KERNEL_COMMIT="${OGC_KERNEL_COMMIT:?OGC_KERNEL_COMMIT must be set}"
OGC_LOCALVERSION="${OGC_LOCALVERSION:?OGC_LOCALVERSION must be set}"

for req in "${OGC_TAR}" "${CACHE_JSON}"; do
    if [[ ! -f "${req}" ]]; then
        echo "ERROR: prebuilt OGC kernel cache artifact missing: ${req}" >&2
        exit 1
    fi
done

# Snapshot RPMs and remove only the Fedora kernel RPMs (never kernel-headers/tools or deps).
rpm_before_file="$(mktemp)"
hum_before_file="$(mktemp)"
rpm_after_file="$(mktemp)"
trap 'rm -f "${rpm_before_file}" "${hum_before_file}" "${rpm_after_file}"' EXIT

rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' | sort -u > "${rpm_before_file}"
awk -F'\t' '$2 ~ /\.hum[0-9]+(\.|$)/ {print $1}' "${rpm_before_file}" | sort -u > "${hum_before_file}"

kernel_allowlist=(
    kernel
    kernel-core
    kernel-modules
    kernel-modules-core
    kernel-modules-extra
)
old_kernels=()
for kpkg in "${kernel_allowlist[@]}"; do
    if rpm -q --quiet "${kpkg}"; then
        old_kernels+=("${kpkg}")
    fi
done
if [[ ${#old_kernels[@]} -gt 0 ]]; then
    echo "Removing base kernel RPMs: ${old_kernels[*]}"
    dnf5 -y remove --setopt=clean_requirements_on_remove=False "${old_kernels[@]}"
fi

rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' | sort -u > "${rpm_after_file}"
python3 - "${rpm_before_file}" "${rpm_after_file}" "${hum_before_file}" "${old_kernels[@]}" <<'PY'
import re
import sys

before_path, after_path, hum_path = sys.argv[1:4]
allowed_removed = set(sys.argv[4:])
hum_re = re.compile(r"\.hum[0-9]+(\.|$)")

def load(path):
    entries = {}
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if line:
                pkg, rel = line.split("\t", 1)
                entries.setdefault(pkg, []).append(rel)
    return entries

before = load(before_path)
after = load(after_path)
with open(hum_path, "r", encoding="utf-8") as f:
    expected_hum = [line.strip() for line in f if line.strip()]

removed_names = []
for pkg in sorted(set(before) - set(after)):
    name = pkg.rsplit(".", 1)[0]
    if name not in allowed_removed:
        removed_names.append(pkg)
if removed_names:
    sys.exit(f"ERROR: kernel removal unexpectedly removed non-kernel package(s): {', '.join(removed_names)}")

added_names = sorted(set(after) - set(before))
if added_names:
    sys.exit(f"ERROR: kernel removal unexpectedly added package(s): {', '.join(added_names)}")

for pkg in expected_hum:
    rels = after.get(pkg)
    if not rels or any(not hum_re.search(r) for r in rels):
        sys.exit(f"ERROR: Hummingbird package {pkg} altered/removed during kernel swap: {rels}")
PY

rm -rf /usr/lib/modules/* /boot/vmlinuz* /boot/initramfs*

tar -C / -xf "${OGC_TAR}"

if [[ ! -s /usr/lib/gelatinous/ogc-kernel-release ]]; then
    echo "ERROR: /usr/lib/gelatinous/ogc-kernel-release missing after unpacking ${OGC_TAR}" >&2
    exit 1
fi
ogc_release="$(cat /usr/lib/gelatinous/ogc-kernel-release)"
if [[ ! -f "/usr/lib/modules/${ogc_release}/vmlinuz" ]]; then
    echo "ERROR: OGC vmlinuz missing at /usr/lib/modules/${ogc_release}/vmlinuz" >&2
    exit 1
fi

python3 - "${CACHE_JSON}" "${OGC_KERNEL_TAG}" "${OGC_KERNEL_COMMIT}" "${OGC_LOCALVERSION}" "${ogc_release}" <<'PY'
import json
import sys

json_path, want_tag, want_commit, want_local, unpacked_rel = sys.argv[1:6]
with open(json_path, "r", encoding="utf-8") as f:
    meta = json.load(f)

want_rel = want_tag.lstrip("v").split("-", 1)[0] + "-" + want_local.lstrip("-")
checks = [
    ("ogc_tag", want_tag),
    ("ogc_commit", want_commit),
    ("ogc_release", want_rel),
]
for key, expected in checks:
    got = meta.get(key)
    if got != expected:
        sys.exit(f"ERROR: kernel cache mismatch for {key}: cache='{got}', expected='{expected}'")
if unpacked_rel != want_rel:
    sys.exit(f"ERROR: unpacked ogc-kernel-release '{unpacked_rel}' != expected '{want_rel}'")
PY

if [[ -z "$(find "/usr/lib/modules/${ogc_release}/kernel" -type f -name '*.ko.zst' -print -quit)" ]] || \
   [[ -n "$(find "/usr/lib/modules/${ogc_release}/kernel" -type f -name '*.ko' -print -quit)" ]]; then
    echo "ERROR: expected only zstd-compressed .ko.zst modules under /usr/lib/modules/${ogc_release}/kernel" >&2
    exit 1
fi

depmod -a "${ogc_release}"

required_symbols=(
    FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ FW_LOADER_COMPRESS_ZSTD
    MODULE_COMPRESS MODULE_COMPRESS_ZSTD MODULE_COMPRESS_ALL
    SCHED_CLASS_EXT NTSYNC ANDROID_BINDERFS IA32_EMULATION
    BPF_LSM MEMCG PSI TRANSPARENT_HUGEPAGE LRU_GEN AMD_PMC ZRAM
    BTRFS_FS FS_VERITY EROFS_FS VIRTIO_FS
    SECURITY_SELINUX SECURITY_YAMA SECURITY_LANDLOCK SECURITY_LOCKDOWN_LSM
    NF_TABLES NFT_CT NFT_NAT NFT_MASQ NFT_REJECT NFT_COMPAT WIREGUARD
    DRM_SIMPLEDRM DRM_I915 DRM_AMDGPU DRM_XE
    SND_HDA_GENERIC SND_HDA_CODEC_REALTEK SND_HDA_CODEC_HDMI SND_SOC_SOF_PCI SND_SOC_AMD_ACP6x
    I2C_HID_ACPI HID_MULTITOUCH
    MT7921E RTW88_CORE RTW89_CORE ATH10K_PCI ATH11K ATH12K BT_MTK
    KVM_AMD KVM_INTEL USB4 CGROUP_BPF USER_NS
)
for sym in "${required_symbols[@]}"; do
    if ! grep -Eq "^CONFIG_${sym}=(y|m)$" /usr/lib/gelatinous/ogc-kernel.config; then
        echo "ERROR: OGC config missing CONFIG_${sym}" >&2
        exit 1
    fi
done
if grep -qx 'CONFIG_CGROUP_DEBUG=y' /usr/lib/gelatinous/ogc-kernel.config; then
    echo "ERROR: OGC config unexpectedly has CONFIG_CGROUP_DEBUG=y" >&2
    exit 1
fi

rm -rf /var/cache/dnf \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
       /var/log/dnf5.log*

echo "Installed OGC kernel ${ogc_release} (verified against ${CACHE_JSON})"
