#!/usr/bin/env bash
set -euo pipefail

# Rebuild initramfs with btrfs and early CPU microcode for the single installed kernel.
mapfile -t kvers < <(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V)
if [[ ${#kvers[@]} -ne 1 ]]; then
    echo "ERROR: expected exactly 1 kernel tree under /usr/lib/modules, found: ${kvers[*]:-none}" >&2
    exit 1
fi
kver="${kvers[0]}"
initramfs="/usr/lib/modules/${kver}/initramfs.img"

mkdir -p /var/roothome
dracut --no-hostonly --reproducible --zstd --tmpdir /tmp --kver "${kver}" --force "${initramfs}"
rm -rf /var/roothome /tmp/dracut.*

modules="$(lsinitrd -m "${initramfs}")"
for mod in btrfs ostree bootc virtiofs crypt systemd-cryptsetup tpm2-tss plymouth; do
    if ! grep -qx "${mod}" <<<"${modules}"; then
        echo "ERROR: ${initramfs} is missing dracut module '${mod}'" >&2
        exit 1
    fi
done
if grep -qxE 'lvm|lvmmerge|lvmthinpool-monitor' <<<"${modules}"; then
    echo "ERROR: ${initramfs} unexpectedly includes LVM dracut module(s)" >&2
    exit 1
fi

listing="$(lsinitrd "${initramfs}")"
for pat in '(^| )usr/lib64/cryptsetup/libcryptsetup-token-systemd-tpm2\.so$' '(^| )usr/lib64/libtss2-esys\.so'; do
    if ! grep -Eq "${pat}" <<<"${listing}"; then
        echo "ERROR: ${initramfs} is missing expected TPM2 library pattern '${pat}'" >&2
        exit 1
    fi
done
kconfig="/usr/lib/modules/${kver}/config"
if grep -qx 'CONFIG_BTRFS_FS=y' "${kconfig}"; then
    if ! grep -Eq '(^| )usr/(s)?bin/btrfs$' <<<"${listing}"; then
        echo "ERROR: ${initramfs} is missing btrfs userspace binary" >&2
        exit 1
    fi
elif grep -qx 'CONFIG_BTRFS_FS=m' "${kconfig}"; then
    if ! grep -Eq 'kernel/fs/btrfs/btrfs\.ko(\.(xz|zst|gz))?$' <<<"${listing}"; then
        echo "ERROR: ${initramfs} is missing btrfs.ko" >&2
        exit 1
    fi
else
    echo "ERROR: ${kconfig} lacks CONFIG_BTRFS_FS=y|m" >&2
    exit 1
fi
if ! grep -Eq '(^| )usr/lib/systemd/systemd-volatile-root$' <<<"${listing}"; then
    echo "ERROR: ${initramfs} is missing systemd-volatile-root" >&2
    exit 1
fi
for vendor in AuthenticAMD GenuineIntel; do
    if ! grep -q "kernel/x86/microcode/${vendor}\.bin" <<<"${listing}"; then
        echo "ERROR: ${initramfs} is missing ${vendor} early microcode" >&2
        exit 1
    fi
done
initrd_release="$(lsinitrd -f usr/lib/initrd-release "${initramfs}")"
for want in 'NAME="Gelatinous OS"' 'DEFAULT_HOSTNAME="gelatinous"'; do
    if ! grep -qxF "${want}" <<<"${initrd_release}"; then
        echo "ERROR: ${initramfs} usr/lib/initrd-release missing ${want}" >&2
        exit 1
    fi
done
echo "Initramfs verified (${initramfs}): btrfs, bootc, ostree, virtiofs, and CPU microcode present"
