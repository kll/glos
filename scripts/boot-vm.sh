#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DISK="${1:-${DISK:-${REPO_ROOT}/output/bootable.raw}}"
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
OVMF_VARS_PATH="${OVMF_VARS_PATH:-}"
SECURE_BOOT="${SECURE_BOOT:-0}"

if [[ "${SECURE_BOOT}" == "1" ]]; then
    OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/ovmf/OVMF_CODE.secboot.fd}"
    OVMF_VARS_SRC="${OVMF_VARS_SRC:-/usr/share/edk2/ovmf/OVMF_VARS.secboot.fd}"
else
    OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/ovmf/OVMF_CODE.fd}"
    OVMF_VARS_SRC="${OVMF_VARS_SRC:-/usr/share/edk2/ovmf/OVMF_VARS.fd}"
fi

if [[ ! -f "${OVMF_CODE}" || ! -f "${OVMF_VARS_SRC}" ]]; then
    echo "ERROR: OVMF firmware not found (${OVMF_CODE}, ${OVMF_VARS_SRC})" >&2
    exit 1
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

caller_managed_ovmf=0
if [[ -n "${OVMF_VARS_PATH}" ]]; then
    OVMF_VARS="${OVMF_VARS_PATH}"
    if [[ "${SNAPSHOT}" == "1" || ! -f "${OVMF_VARS}" ]]; then
        "$(dirname "$0")/secure-boot/ovmf.sh" "${OVMF_VARS_SRC}" "${OVMF_VARS}"
    fi
    caller_managed_ovmf=1
elif [[ "${SNAPSHOT}" == "1" ]]; then
    OVMF_VARS="$(mktemp -p /var/tmp gelatinous-ovmf-vars.XXXXXX.fd)"
    "$(dirname "$0")/secure-boot/ovmf.sh" "${OVMF_VARS_SRC}" "${OVMF_VARS}"
else
    if [[ "${SECURE_BOOT}" == "1" ]]; then
        OVMF_VARS="${OUT_DIR}/OVMF_VARS.secboot.fd"
    else
        OVMF_VARS="${OUT_DIR}/OVMF_VARS.fd"
    fi
    if [[ ! -f "${OVMF_VARS}" ]]; then
        "$(dirname "$0")/secure-boot/ovmf.sh" "${OVMF_VARS_SRC}" "${OVMF_VARS}"
    fi
    caller_managed_ovmf=1
fi

if [[ "${SECURE_BOOT}" == "1" ]]; then
    machine_args=(-machine q35,smm=on,accel=kvm -global driver=cfi.pflash01,property=secure,value=on)
else
    machine_args=(-machine q35,accel=kvm)
fi

qemu_args=(
    "${machine_args[@]}"
    -cpu host
    -smp "${VM_CPUS}"
    -m "${VM_RAM}"
    -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}"
    -drive "if=pflash,format=raw,file=${OVMF_VARS}"
    -drive "file=${DISK_ABS},format=raw,if=virtio"
    -vga none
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

echo "Starting QEMU VM: disk=${DISK_ABS} ssh=127.0.0.1:${SSH_PORT} vnc=127.0.0.1:${VNC_PORT} snapshot=${SNAPSHOT} secure_boot=${SECURE_BOOT}"

if [[ "${caller_managed_ovmf}" == "1" ]]; then
    exec qemu-system-x86_64 "${qemu_args[@]}"
fi

QEMU_PID=""
cleanup() {
    set +e
    if [[ -n "${QEMU_PID}" ]] && kill -0 "${QEMU_PID}" 2>/dev/null; then
        kill "${QEMU_PID}" 2>/dev/null || true
        wait "${QEMU_PID}" 2>/dev/null || true
    fi
    rm -f "${OVMF_VARS}"
}
trap cleanup EXIT INT TERM

qemu-system-x86_64 "${qemu_args[@]}" &
QEMU_PID=$!
wait "${QEMU_PID}"
