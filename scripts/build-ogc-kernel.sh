#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

OGC_KERNEL_TAG="${OGC_KERNEL_TAG:?OGC_KERNEL_TAG must be set}"
OGC_KERNEL_COMMIT="${OGC_KERNEL_COMMIT:?OGC_KERNEL_COMMIT must be set}"
OGC_LOCALVERSION="${OGC_LOCALVERSION:?OGC_LOCALVERSION must be set}"
PATCH_DIR="${PATCH_DIR:-/tmp/kernel-patches}"
OUT_DIR="${OUT_DIR:-/cache-out}"

mapfile -t base_cfgs < <(find /usr/lib/modules -mindepth 2 -maxdepth 2 -name config | sort -V)
if [[ ${#base_cfgs[@]} -ne 1 ]]; then
    echo "ERROR: expected exactly 1 base kernel config under /usr/lib/modules/*/config, found: ${base_cfgs[*]:-none}" >&2
    exit 1
fi
base_cfg="${base_cfgs[0]}"
echo "Seeding OGC kernel .config from Hummingbird/Fedora config: ${base_cfg}"

builddir="/usr/src/ogc-build"
rm -rf "${builddir}"
git clone --depth 1 --branch "${OGC_KERNEL_TAG}" \
    https://github.com/OpenGamingCollective/linux.git "${builddir}"

pushd "${builddir}" >/dev/null
actual_commit="$(git rev-parse HEAD)"
if [[ "${actual_commit}" != "${OGC_KERNEL_COMMIT}" ]]; then
    echo "ERROR: OGC tag ${OGC_KERNEL_TAG} resolved to ${actual_commit}, expected ${OGC_KERNEL_COMMIT}" >&2
    exit 1
fi

patches=("${PATCH_DIR}"/*.patch)
if [[ ${#patches[@]} -eq 0 ]]; then
    echo "ERROR: no kernel patches found in ${PATCH_DIR}" >&2
    exit 1
fi
mapfile -t sorted_patches < <(printf '%s\n' "${patches[@]}" | LC_ALL=C sort)
for patch in "${sorted_patches[@]}"; do
    echo "Applying kernel patch: $(basename "${patch}")"
    git apply --check "${patch}"
    git apply "${patch}"
done

if ! grep -q 'fsverity_verify_blocks' fs/btrfs/extent_io.c || \
   grep -q 'fsverity_verify_folio(vi, folio)' fs/btrfs/extent_io.c; then
    echo "ERROR: btrfs fs-verity patch verification failed in fs/btrfs/extent_io.c" >&2
    exit 1
fi

# Prevent scripts/setlocalversion from appending "+" to shallow tag checkouts.
export LOCALVERSION=

cp "${base_cfg}" .config

# Adapt Fedora's 7.3.6 config for OGC container builds (C binder without Rust/KUnit/BPF preload,
# unsigned OGC build, Zstd-compressed modules, no CGROUP_DEBUG) while keeping full hardware/cgroup/LSM support.
# Note: SECURITY_LOCKDOWN_LSM selects MODULE_SIG=y; we disable MODULE_SIG_ALL with empty keys so unsigned
# OGC/NVIDIA modules load cleanly without Secure Boot (logging expected taint 'E' until upstream signing exists).
scripts/config \
    --disable RUST \
    --disable KUNIT \
    --disable KUNIT_ALL_TESTS \
    --disable BPF_PRELOAD \
    --disable MODULE_SIG_ALL \
    --set-str MODULE_SIG_KEY "" \
    --set-str SYSTEM_TRUSTED_KEYS "" \
    --set-str SYSTEM_REVOCATION_KEYS "" \
    --enable MODULE_COMPRESS \
    --disable MODULE_COMPRESS_XZ \
    --enable MODULE_COMPRESS_ZSTD \
    --enable MODULE_COMPRESS_ALL \
    --disable CGROUP_DEBUG \
    --enable FW_LOADER_COMPRESS \
    --enable FW_LOADER_COMPRESS_XZ \
    --enable FW_LOADER_COMPRESS_ZSTD \
    --enable SCHED_CLASS_EXT \
    --enable NTSYNC \
    --enable ANDROID_BINDER_IPC \
    --enable ANDROID_BINDERFS \
    --enable IA32_EMULATION \
    --enable BTRFS_FS \
    --enable BTRFS_FS_POSIX_ACL \
    --enable FS_VERITY \
    --enable BPF_SYSCALL \
    --enable BPF_JIT \
    --enable CGROUP_BPF \
    --enable BPF_LSM \
    --enable DEBUG_INFO_BTF \
    --enable MEMCG \
    --enable PSI \
    --module DRM_I915 \
    --set-str LOCALVERSION "${OGC_LOCALVERSION}" \
    --disable LOCALVERSION_AUTO

make olddefconfig

required_symbols=(
    FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ FW_LOADER_COMPRESS_ZSTD
    MODULE_COMPRESS MODULE_COMPRESS_ZSTD MODULE_COMPRESS_ALL
    SCHED_CLASS_EXT NTSYNC ANDROID_BINDERFS IA32_EMULATION
    BPF_SYSCALL BPF_JIT CGROUP_BPF BPF_LSM DEBUG_INFO_BTF
    MEMCG PSI TRANSPARENT_HUGEPAGE LRU_GEN AMD_PMC ZRAM
    BTRFS_FS BTRFS_FS_POSIX_ACL FS_VERITY EROFS_FS OVERLAY_FS SQUASHFS SQUASHFS_ZSTD FUSE_FS VIRTIO_FS
    BLK_DEV_LOOP ISO9660_FS BLK_DEV_DM DM_SNAPSHOT DM_CRYPT DM_VERITY CRYPTO_XTS ZSWAP CRYPTO_ZSTD
    SECURITY_SELINUX SECURITY_SELINUX_BOOTPARAM SECURITY_YAMA SECURITY_LANDLOCK SECURITY_LOCKDOWN_LSM AUDIT
    NF_TABLES NF_TABLES_INET NF_TABLES_IPV4 NF_TABLES_IPV6 NFT_CT NFT_NAT NFT_MASQ NFT_REJECT NFT_REJECT_INET NFT_COMPAT
    BRIDGE VETH TUN WIREGUARD USER_NS
    SYSFB_SIMPLEFB DRM_SIMPLEDRM DRM_VIRTIO_GPU DRM_AMDGPU DRM_AMD_DC DRM_XE DRM_FBDEV_EMULATION
    SND_HDA_GENERIC SND_HDA_CODEC_REALTEK SND_HDA_CODEC_HDMI SND_SOC_SOF_PCI SND_SOC_AMD_ACP6x SND_USB_AUDIO
    I2C_HID_ACPI HID_MULTITOUCH HID_ASUS HID_LENOVO HID_LOGITECH_HIDPP
    INPUT_UINPUT UHID HID_PLAYSTATION HID_NINTENDO HID_STEAM JOYSTICK_XPAD
    MT7921E RTW88_CORE RTW89_CORE ATH10K_PCI ATH11K ATH12K CFG80211 MAC80211 IWLWIFI IWLMVM
    BT BT_HCIBTUSB BT_MTK USB4 SENSORS_K10TEMP SENSORS_CORETEMP
    IGB R8169 IGC E1000E KVM_AMD KVM_INTEL VFIO_PCI
    TCG_TPM TCG_TIS TCG_CRB HW_RANDOM_TPM VSOCKETS VIRTIO_VSOCKETS
    NVME_CORE BLK_DEV_NVME SATA_AHCI VIDEO_DEV
)

missing_syms=()
for sym in "${required_symbols[@]}"; do
    if ! grep -Eq "^CONFIG_${sym}=(y|m)$" .config; then
        missing_syms+=("CONFIG_${sym}")
    fi
done
if [[ ${#missing_syms[@]} -gt 0 ]]; then
    echo "ERROR: OGC kernel .config dropped required symbol(s): ${missing_syms[*]}" >&2
    exit 1
fi
if ! grep -qx 'CONFIG_DRM_I915=m' .config; then
    echo "ERROR: expected CONFIG_DRM_I915=m (modular so xe.ko BTF does not clash with vmlinux)" >&2
    exit 1
fi
if grep -qx 'CONFIG_CGROUP_DEBUG=y' .config; then
    echo "ERROR: CONFIG_CGROUP_DEBUG=y unexpectedly enabled in OGC kernel .config" >&2
    exit 1
fi
lsm_val="$(sed -nE 's/^CONFIG_LSM="(.*)"$/\1/p' .config | head -n1)"
for lsm in lockdown yama integrity selinux bpf landlock; do
    if [[ ",${lsm_val}," != *",${lsm},"* ]]; then
        echo "ERROR: CONFIG_LSM='${lsm_val}' missing '${lsm}'" >&2
        exit 1
    fi
done

make modules_prepare
make -j"$(nproc)" bzImage modules
release="$(make -s kernelrelease)"
expected_release="${OGC_KERNEL_TAG#v}"
expected_release="${expected_release%%-*}-${OGC_LOCALVERSION#-}"
if [[ "${release}" != "${expected_release}" ]]; then
    echo "ERROR: unexpected OGC kernelrelease '${release}', expected '${expected_release}'" >&2
    exit 1
fi

make modules_install INSTALL_MOD_PATH=/usr INSTALL_MOD_STRIP=1
if [[ -n "$(find "/usr/lib/modules/${release}/kernel" -type f -name '*.ko' -print -quit)" ]]; then
    echo "ERROR: uncompressed .ko modules remain under /usr/lib/modules/${release}/kernel" >&2
    find "/usr/lib/modules/${release}/kernel" -type f -name '*.ko' | head -n 10 >&2 || true
    exit 1
fi
if [[ -z "$(find "/usr/lib/modules/${release}/kernel" -type f -name '*.ko.zst' -print -quit)" ]]; then
    echo "ERROR: no zstd-compressed .ko.zst modules found under /usr/lib/modules/${release}/kernel" >&2
    exit 1
fi
install -Dm0755 arch/x86/boot/bzImage "/usr/lib/modules/${release}/vmlinuz"
install -Dm0644 .config "/usr/lib/modules/${release}/config"
install -Dm0644 .config /usr/lib/gelatinous/ogc-kernel.config
printf '%s\n' "${release}" > /usr/lib/gelatinous/ogc-kernel-release

kernel_build="/usr/src/linux-${release}"
install -d "${kernel_build}/arch"
cp -a Makefile Module.symvers .config include scripts "${kernel_build}/"
if [[ -d certs ]]; then
    cp -a certs "${kernel_build}/"
fi
cp -a arch/x86 "${kernel_build}/arch/"
if grep -qx 'CONFIG_OBJTOOL=y' .config; then
    install -d "${kernel_build}/tools/objtool"
    cp -a tools/objtool/. "${kernel_build}/tools/objtool/"
fi
if [[ -d tools/bpf/resolve_btfids ]]; then
    install -d "${kernel_build}/tools/bpf/resolve_btfids"
    cp -a tools/bpf/resolve_btfids/. "${kernel_build}/tools/bpf/resolve_btfids/"
fi
for need in Makefile Module.symvers .config arch/x86/Makefile include scripts; do
    test -e "${kernel_build}/${need}" || {
        echo "ERROR: OGC external-module build tree missing ${need}" >&2
        exit 1
    }
done

ln -sfn "${kernel_build}" "/usr/lib/modules/${release}/build"
ln -sfn "${kernel_build}" "/usr/lib/modules/${release}/source"
depmod -a "${release}"

popd >/dev/null
rm -rf "${builddir}"

mkdir -p "${OUT_DIR}"
tar -C / -cf "${OUT_DIR}/ogc.tar" \
    --exclude="usr/lib/modules/${release}/build" \
    --exclude="usr/lib/modules/${release}/source" \
    "usr/lib/modules/${release}" \
    usr/lib/gelatinous/ogc-kernel.config \
    usr/lib/gelatinous/ogc-kernel-release

echo "Built OGC kernel cache archive: ${OUT_DIR}/ogc.tar (release=${release})"
