#!/usr/bin/env bash
set -euo pipefail

DISK="${1:-${DISK:-output/bootable.raw}}"
if [[ ! -f "${DISK}" ]]; then
    echo "ERROR: disk image '${DISK}' not found; run scripts/build-disk.sh first" >&2
    exit 1
fi

DISK_ABS="$(realpath "${DISK}")"
OUT_DIR="$(dirname "${DISK_ABS}")"
VM_RAM="${VM_RAM:-4096}"
VM_CPUS="${VM_CPUS:-4}"
SSH_PORT="${SSH_PORT:-2222}"
VNC_PORT="${VNC_PORT:-}"
SNAPSHOT="${SNAPSHOT:-1}"
HEADLESS="${HEADLESS:-0}"
QMP_SOCK="${QMP_SOCK:-}"
SERIAL_LOG="${SERIAL_LOG:-}"

OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/ovmf/OVMF_CODE.fd}"
OVMF_VARS_SRC="${OVMF_VARS_SRC:-/usr/share/edk2/ovmf/OVMF_VARS.fd}"

if [[ ! -f "${OVMF_CODE}" || ! -f "${OVMF_VARS_SRC}" ]]; then
    echo "ERROR: OVMF firmware not found (${OVMF_CODE}, ${OVMF_VARS_SRC})" >&2
    exit 1
fi

if [[ "${SNAPSHOT}" == "1" ]]; then
    OVMF_VARS="$(mktemp -p /var/tmp gelatinous-ovmf-vars.XXXXXX.fd)"
    cp "${OVMF_VARS_SRC}" "${OVMF_VARS}"
    trap 'rm -f "${OVMF_VARS}"' EXIT
else
    OVMF_VARS="${OUT_DIR}/OVMF_VARS.fd"
    if [[ ! -f "${OVMF_VARS}" ]]; then
        cp "${OVMF_VARS_SRC}" "${OVMF_VARS}"
    fi
fi

find_free_port() {
    local port="$1"
    while ss -H -tln "sport = :${port}" 2>/dev/null | grep -q .; do
        port=$((port + 1))
    done
    echo "${port}"
}

if [[ -z "${VNC_PORT}" ]]; then
    VNC_PORT="$(find_free_port 5900)"
fi
VNC_DISPLAY="$((VNC_PORT - 5900))"

qemu_args=(
    -machine q35,accel=kvm
    -cpu host
    -smp "${VM_CPUS}"
    -m "${VM_RAM}"
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}"
    -drive "if=pflash,format=raw,file=${OVMF_VARS}"
    -drive "file=${DISK_ABS},format=raw,if=virtio"
    -device "virtio-gpu-pci,xres=1280,yres=800"
    -device qemu-xhci
    -device usb-kbd
    -device usb-tablet
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
    -device virtio-net-pci,netdev=net0
    -vnc "127.0.0.1:${VNC_DISPLAY}"
)

if [[ "${SNAPSHOT}" == "1" ]]; then
    qemu_args+=(-snapshot)
fi

if [[ -n "${QMP_SOCK}" ]]; then
    rm -f "${QMP_SOCK}"
    qemu_args+=(-qmp "unix:${QMP_SOCK},server=on,wait=off")
fi

if [[ -n "${SERIAL_LOG}" ]]; then
    qemu_args+=(-serial "file:${SERIAL_LOG}")
elif [[ "${HEADLESS}" == "1" ]]; then
    qemu_args+=(-serial "file:${OUT_DIR}/vm-serial.log")
else
    qemu_args+=(-serial mon:stdio)
fi

echo "Starting QEMU VM: disk=${DISK_ABS} ssh=127.0.0.1:${SSH_PORT} vnc=127.0.0.1:${VNC_PORT} snapshot=${SNAPSHOT}"
qemu-system-x86_64 "${qemu_args[@]}"
