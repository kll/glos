#!/usr/bin/env bash
set -euo pipefail

COMMON_SHARED="${COMMON_SHARED:-/tmp/common-shared}"
UUPD_VERSION="${UUPD_VERSION:?UUPD_VERSION must be set}"
UUPD_SHA256="${UUPD_SHA256:?UUPD_SHA256 must be set}"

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
# (never copy /system_files/bluefin, rechunker-group-fix.service, or zsh/luks helpers not wired here).
install_from_common 0755 usr/bin/ujust
install_from_common 0644 usr/share/ublue-os/just/ujust-flags

# Omit 90-apple-superdrive.rules because it invokes /usr/bin/sg_raw (sg3_utils is not installed).
udev_rules=(
    10-switch.rules
    50-steam-horipad-controller.rules
    50-usb-realtek-net.rules
    50-zsa.rules
    70-titan-key.rules
    70-usb-printer-uaccess.rules
    70-wooting.rules
    88-neutron_hifi_dac.rules
)
for rule in "${udev_rules[@]}"; do
    install_from_common 0644 "usr/lib/udev/rules.d/${rule}"
done

# Install SHA-256-verified uupd release binary (image-owned per utah#1783).
arch="$(uname -m)"
if [[ "${arch}" != "x86_64" ]]; then
    echo "ERROR: unsupported architecture '${arch}' for pinned x86_64 uupd release ${UUPD_VERSION}" >&2
    exit 1
fi
uupd_tarball="uupd_Linux_${arch}.tar.gz"

mkdir -p /tmp/uupd
curl --retry 3 --retry-all-errors -fsSL \
    "https://github.com/ublue-os/uupd/releases/download/${UUPD_VERSION}/${uupd_tarball}" \
    -o "/tmp/uupd/${uupd_tarball}"
echo "${UUPD_SHA256}  /tmp/uupd/${uupd_tarball}" | sha256sum --check --strict
tar -xzf "/tmp/uupd/${uupd_tarball}" -C /tmp/uupd
install -Dm0755 /tmp/uupd/uupd /usr/bin/uupd
rm -rf /tmp/uupd

uupd_ver="$(uupd --version)"
expected_uupd_ver="uupd version ${UUPD_VERSION#v}"
if [[ "${uupd_ver}" != "${expected_uupd_ver}" ]]; then
    echo "ERROR: uupd --version returned '${uupd_ver}', expected '${expected_uupd_ver}'" >&2
    exit 1
fi
echo "Installed ${uupd_ver}"
