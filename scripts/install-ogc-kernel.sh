#!/usr/bin/env bash
set -euo pipefail

KERNEL_RPMS_DIR="${KERNEL_RPMS_DIR:-/tmp/kernel-rpms}"

shopt -s nullglob
k_meta_matches=("${KERNEL_RPMS_DIR}"/kernel-[0-9]*.rpm)
k_core_matches=("${KERNEL_RPMS_DIR}"/kernel-core-[0-9]*.rpm)
k_mods_matches=("${KERNEL_RPMS_DIR}"/kernel-modules-[0-9]*.rpm)
shopt -u nullglob

for label_and_count in \
    "kernel:${#k_meta_matches[@]}" \
    "kernel-core:${#k_core_matches[@]}" \
    "kernel-modules:${#k_mods_matches[@]}"; do
    label="${label_and_count%%:*}"
    count="${label_and_count#*:}"
    if [[ "${count}" -ne 1 ]]; then
        echo "ERROR: expected exactly 1 ${label}-[0-9]*.rpm in ${KERNEL_RPMS_DIR}, found ${count}" >&2
        ls -la "${KERNEL_RPMS_DIR}" >&2 || true
        exit 1
    fi
done

k_meta="${k_meta_matches[0]}"
k_core="${k_core_matches[0]}"
k_mods="${k_mods_matches[0]}"

# Snapshot RPMs, .hum* packages, and gpg-pubkeys before swapping the kernel.
rpm_before_file="$(mktemp)"
hum_before_file="$(mktemp)"
rpm_after_file="$(mktemp)"
keys_before_file="$(mktemp)"
keys_after_file="$(mktemp)"
trap 'rm -f "${rpm_before_file}" "${hum_before_file}" "${rpm_after_file}" "${keys_before_file}" "${keys_after_file}"' EXIT

rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' | sort -u > "${rpm_before_file}"
awk -F'\t' '$2 ~ /\.hum[0-9]+(\.|$)/ {print $1}' "${rpm_before_file}" | sort -u > "${hum_before_file}"
if [[ ! -s "${hum_before_file}" ]]; then
    echo "ERROR: no Hummingbird (.hum*) packages found before OGC kernel swap" >&2
    exit 1
fi
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u > "${keys_before_file}" || true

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

rm -rf /usr/lib/modules/* /boot/vmlinuz* /boot/initramfs* /boot/loader

echo "Installing prebuilt OGC kernel RPMs: $(basename "${k_meta}"), $(basename "${k_core}"), $(basename "${k_mods}")"
dnf5 -y install \
    --disablerepo="*" \
    --setopt=localpkg_gpgcheck=0 \
    --setopt=install_weak_deps=False \
    --setopt=tsflags=nodocs \
    "${k_meta}" "${k_core}" "${k_mods}"

rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' | sort -u > "${rpm_after_file}"
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u > "${keys_after_file}" || true

if ! diff -u "${keys_before_file}" "${keys_after_file}" >&2; then
    echo "ERROR: gpg-pubkey set drifted during OGC kernel swap" >&2
    exit 1
fi

python3 - "${rpm_before_file}" "${rpm_after_file}" "${hum_before_file}" "${old_kernels[@]}" <<'PY'
import re
import sys

before_path, after_path, hum_path = sys.argv[1:4]
allowed_removed = set(sys.argv[4:])
allowed_added = {"kernel", "kernel-core", "kernel-modules"}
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
    sys.exit(f"ERROR: kernel swap unexpectedly removed non-kernel package(s): {', '.join(removed_names)}")

added_names = []
for pkg in sorted(set(after) - set(before)):
    name = pkg.rsplit(".", 1)[0]
    if name not in allowed_added:
        added_names.append(pkg)
if added_names:
    sys.exit(f"ERROR: kernel swap unexpectedly added non-kernel package(s): {', '.join(added_names)}")

for pkg in expected_hum:
    rels = after.get(pkg)
    if not rels or any(not hum_re.search(r) for r in rels):
        sys.exit(f"ERROR: Hummingbird package {pkg} altered/removed during kernel swap: {rels}")
PY

ogc_release="$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core)"
if [[ ! "${ogc_release}" =~ -ogc[0-9]+(\.[0-9]+)?\.fc44\.x86_64$ ]]; then
    echo "ERROR: expected OGC kernel-core release matching *-ogc*.fc44.x86_64, got '${ogc_release}'" >&2
    exit 1
fi

vmlinuz="/usr/lib/modules/${ogc_release}/vmlinuz"
kconfig="/usr/lib/modules/${ogc_release}/config"
for req_file in "${vmlinuz}" "${kconfig}"; do
    if [[ ! -f "${req_file}" ]]; then
        echo "ERROR: expected OGC kernel file missing: ${req_file}" >&2
        exit 1
    fi
done

mok_cert="/usr/share/ublue-os/etc/pki/akmods/certs/akmods-ublue.der"
if [[ ! -s "${mok_cert}" ]]; then
    echo "ERROR: expected Universal Blue MOK certificate missing: ${mok_cert}" >&2
    exit 1
fi

python3 - "${vmlinuz}" "${mok_cert}" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
cert_der = open(sys.argv[2], "rb").read()
if cert_der[:2] != b"\x30\x82":
    sys.exit(f"ERROR: {sys.argv[2]} is not a valid DER X.509 certificate")
if data[:2] != b"MZ":
    sys.exit("ERROR: OGC vmlinuz missing MZ header")
pe_off = struct.unpack_from("<I", data, 0x3C)[0]
if data[pe_off:pe_off + 4] != b"PE\0\0":
    sys.exit("ERROR: OGC vmlinuz missing PE signature")
opt_off = pe_off + 24
magic = struct.unpack_from("<H", data, opt_off)[0]
if magic != 0x20B:
    sys.exit(f"ERROR: OGC vmlinuz is not PE32+ (magic={hex(magic)})")
sec_off, sec_size = struct.unpack_from("<II", data, opt_off + 112 + 4 * 8)
if sec_off == 0 or sec_size == 0:
    sys.exit("ERROR: OGC vmlinuz PE security directory is empty (unsigned kernel)")
if sec_size <= 8 or cert_der not in data[sec_off + 8:sec_off + sec_size]:
    sys.exit(
        f"ERROR: OGC vmlinuz PE signature does not match {sys.argv[2]}; "
        "refresh system_files/common/usr/share/ublue-os/etc/pki/akmods/certs/akmods-ublue.der from AKMODS_IMAGE"
    )
PY

install -d /usr/lib/gelatinous
printf '%s\n' "${ogc_release}" > /usr/lib/gelatinous/ogc-kernel-release

if [[ -z "$(find "/usr/lib/modules/${ogc_release}/kernel" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' \) -print -quit)" ]]; then
    echo "ERROR: no kernel modules found under /usr/lib/modules/${ogc_release}/kernel" >&2
    exit 1
fi

depmod -a "${ogc_release}"

required_symbols=(
    FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ FW_LOADER_COMPRESS_ZSTD
    MODULE_COMPRESS MODULE_COMPRESS_XZ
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
    if ! grep -Eq "^CONFIG_${sym}=(y|m)$" "${kconfig}"; then
        echo "ERROR: OGC config (${kconfig}) missing CONFIG_${sym}" >&2
        exit 1
    fi
done
if grep -qx 'CONFIG_CGROUP_DEBUG=y' "${kconfig}"; then
    echo "ERROR: OGC config (${kconfig}) unexpectedly has CONFIG_CGROUP_DEBUG=y" >&2
    exit 1
fi

# Discard any kernel-install / %posttrans output in /boot before rebuild-initramfs.sh and bootc lint.
find /boot -mindepth 1 -maxdepth 1 -exec rm -rf {} +

rm -rf /var/cache/dnf \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
       /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
       /var/log/dnf5.log*

echo "Installed prebuilt OGC kernel ${ogc_release}"
