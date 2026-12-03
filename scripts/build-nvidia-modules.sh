#!/usr/bin/env bash
set -euo pipefail

NVIDIA_DRIVER_VERSION="${NVIDIA_DRIVER_VERSION:?NVIDIA_DRIVER_VERSION must be set}"
NVIDIA_RUN_SHA256="${NVIDIA_RUN_SHA256:?NVIDIA_RUN_SHA256 must be set}"
OUT_DIR="${OUT_DIR:-/cache-out}"

if [[ ! -s /usr/lib/gelatinous/ogc-kernel-release ]]; then
    echo "ERROR: /usr/lib/gelatinous/ogc-kernel-release is missing" >&2
    exit 1
fi
ogc_release="$(cat /usr/lib/gelatinous/ogc-kernel-release)"
tree="/usr/lib/modules/${ogc_release}/build"
if [[ ! -d "${tree}" ]]; then
    echo "ERROR: OGC kernel build tree missing at ${tree}" >&2
    exit 1
fi

run_name="NVIDIA-Linux-x86_64-${NVIDIA_DRIVER_VERSION}.run"
run_url="https://download.nvidia.com/XFree86/Linux-x86_64/${NVIDIA_DRIVER_VERSION}/${run_name}"
run_path="/tmp/${run_name}"

curl --retry 3 --retry-all-errors -fsSL "${run_url}" -o "${run_path}"
echo "${NVIDIA_RUN_SHA256}  ${run_path}" | sha256sum --check --strict

rm -rf /tmp/nvidia-source
sh "${run_path}" --extract-only --target /tmp/nvidia-source

make -j"$(nproc)" -C /tmp/nvidia-source/kernel-open modules SYSSRC="${tree}"

mod_dest="/usr/lib/modules/${ogc_release}/extra/nvidia"
install -d "${mod_dest}"
find /tmp/nvidia-source/kernel-open -maxdepth 2 -name 'nvidia*.ko' -exec install -m0644 -t "${mod_dest}" {} +
rm -rf /tmp/nvidia-source

strip --strip-debug "${mod_dest}"/nvidia*.ko
zstd -T0 --rm -q "${mod_dest}"/nvidia*.ko

if compgen -G "${mod_dest}/*.ko" >/dev/null; then
    echo "ERROR: uncompressed .ko modules remain in ${mod_dest}" >&2
    exit 1
fi

depmod -a "${ogc_release}"

for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
    if [[ ! -f "${mod_dest}/${mod}.ko.zst" ]]; then
        echo "ERROR: expected compiled module ${mod_dest}/${mod}.ko.zst is missing" >&2
        exit 1
    fi
    vermagic="$(modinfo -k "${ogc_release}" -F vermagic "${mod}")"
    if [[ "${vermagic}" != "${ogc_release} "* ]]; then
        echo "ERROR: ${mod}.ko.zst vermagic '${vermagic}' does not match '${ogc_release}'" >&2
        exit 1
    fi
done

mkdir -p "${OUT_DIR}"
tar -C / -cf "${OUT_DIR}/nvidia-modules-${ogc_release}.tar" \
    "usr/lib/modules/${ogc_release}/extra/nvidia"
install -Dm0755 "${run_path}" "${OUT_DIR}/nvidia-installer.run"
rm -f "${run_path}"

echo "Built NVIDIA ${NVIDIA_DRIVER_VERSION} open kernel modules for ${ogc_release}"
