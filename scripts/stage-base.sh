#!/usr/bin/env bash
set -euo pipefail

COMMON_SHARED="${COMMON_SHARED:-/tmp/common-shared}"
UUPD_VERSION="${UUPD_VERSION:?UUPD_VERSION must be set}"
UUPD_SHA256="${UUPD_SHA256:?UUPD_SHA256 must be set}"
FLATHUB_REPO_SHA256="${FLATHUB_REPO_SHA256:?FLATHUB_REPO_SHA256 must be set}"

if [[ ! -d "${COMMON_SHARED}" ]]; then
    echo "ERROR: missing bind-mounted Bluefin common shared tree at ${COMMON_SHARED}" >&2
    exit 1
fi

install_from_common() {
    local mode="$1" rel="$2"
    local src="${COMMON_SHARED}/${rel}"
    local dst="/${rel}"
    if [[ ! -f "${src}" ]]; then
        echo "ERROR: expected file missing in projectbluefin/common: ${src}" >&2
        exit 1
    fi
    install -Dm"${mode}" "${src}" "${dst}"
}

# Cherry-pick DE-agnostic helpers and generic udev rules from projectbluefin/common
# (never copy /system_files/bluefin or rechunker-group-fix.service).
install_from_common 0755 usr/bin/ujust
install_from_common 0644 usr/share/ublue-os/just/ujust-flags
install_from_common 0644 usr/share/zsh/site-functions/_ujust
install_from_common 0755 usr/bin/luks-tpm2-autounlock

udev_rules=(
    10-switch.rules
    50-steam-horipad-controller.rules
    50-usb-realtek-net.rules
    50-zsa.rules
    70-titan-key.rules
    70-usb-printer-uaccess.rules
    70-wooting.rules
    88-neutron_hifi_dac.rules
    90-apple-superdrive.rules
)
for rule in "${udev_rules[@]}"; do
    install_from_common 0644 "usr/lib/udev/rules.d/${rule}"
done

# Drop brew image's 01-homebrew.preset so 85-gelatinous-desktop.preset owns
# brew-setup.service and keeps brew-update/brew-upgrade timers disabled.
rm -f /usr/lib/systemd/system-preset/01-homebrew.preset

# Install SHA-256-verified uupd release binary (image-owned per utah#1783).
mkdir -p /tmp/uupd
curl --retry 3 --retry-all-errors -fsSL \
    "https://github.com/ublue-os/uupd/releases/download/${UUPD_VERSION}/uupd_Linux_x86_64.tar.gz" \
    -o /tmp/uupd/uupd_Linux_x86_64.tar.gz
echo "${UUPD_SHA256}  /tmp/uupd/uupd_Linux_x86_64.tar.gz" | sha256sum --check --strict
tar -xzf /tmp/uupd/uupd_Linux_x86_64.tar.gz -C /tmp/uupd
install -Dm0755 /tmp/uupd/uupd /usr/bin/uupd
rm -rf /tmp/uupd

uupd_ver="$(uupd --version)"
expected_uupd_ver="uupd version ${UUPD_VERSION#v}"
if [[ "${uupd_ver}" != "${expected_uupd_ver}" ]]; then
    echo "ERROR: uupd --version returned '${uupd_ver}', expected '${expected_uupd_ver}'" >&2
    exit 1
fi
echo "Installed ${uupd_ver}"

# Install SHA-256-verified Flathub remote descriptor with collection ID.
install -d -m0755 /etc/flatpak/remotes.d
curl --retry 3 --retry-all-errors -fsSL \
    https://dl.flathub.org/repo/flathub.flatpakrepo \
    -o /tmp/flathub.flatpakrepo
echo "${FLATHUB_REPO_SHA256}  /tmp/flathub.flatpakrepo" | sha256sum --check --strict
install -Dm0644 /tmp/flathub.flatpakrepo /etc/flatpak/remotes.d/flathub.flatpakrepo
rm -f /tmp/flathub.flatpakrepo

if ! grep -q '^DeployCollectionID=' /etc/flatpak/remotes.d/flathub.flatpakrepo; then
    sed -i '/^\[Flatpak Repo\]$/a DeployCollectionID=org.flathub.Stable' \
        /etc/flatpak/remotes.d/flathub.flatpakrepo
fi
grep -qx 'DeployCollectionID=org.flathub.Stable' /etc/flatpak/remotes.d/flathub.flatpakrepo

# Seed empty /etc/crypttab so dracut's crypt generator does not exit 2 on
# crypttab-less boots (projectbluefin/utah#590), then rebuild initramfs with
# btrfs and early CPU microcode.
if [[ ! -e /etc/crypttab ]]; then
    : > /etc/crypttab
fi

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
for mod in btrfs ostree bootc virtiofs; do
    if ! grep -qx "${mod}" <<<"${modules}"; then
        echo "ERROR: ${initramfs} is missing dracut module '${mod}'" >&2
        exit 1
    fi
done

listing="$(lsinitrd "${initramfs}")"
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
echo "Initramfs verified (${initramfs}): btrfs, bootc, ostree, virtiofs, and CPU microcode present"
