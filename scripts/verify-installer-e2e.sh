#!/usr/bin/env bash
# End-to-end QEMU/KVM + swtpm + UEFI Secure Boot verification of the ADR-0001
# Gelatinous OS raw install medium, TPM2/recovery LUKS2, and cosmic-initial-setup flow.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLAVOR="${FLAVOR:-work}"
UNENCRYPTED=0
ISO_USB=0
LIVE_ONLY=0
LVM_TARGET=0
CUSTOM_PASSPHRASE=""
SECURE_BOOT=""
DISK=""
TARGET_SIZE="${TARGET_SIZE:-20G}"
VM_RAM="${VM_RAM:-4096}"
VM_CPUS="${VM_CPUS:-4}"
RUN_TAG=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --unencrypted)
            UNENCRYPTED=1
            shift
            ;;
        --iso-usb)
            ISO_USB=1
            shift
            ;;
        --live-only)
            LIVE_ONLY=1
            shift
            ;;
        --lvm-target)
            LVM_TARGET=1
            shift
            ;;
        --custom-passphrase)
            CUSTOM_PASSPHRASE="${2:?--custom-passphrase requires an argument}"
            shift 2
            ;;
        --custom-passphrase=*)
            CUSTOM_PASSPHRASE="${1#*=}"
            shift
            ;;
        --no-secure-boot)
            SECURE_BOOT=0
            shift
            ;;
        --secure-boot)
            SECURE_BOOT=1
            shift
            ;;
        --flavor)
            FLAVOR="${2:?--flavor requires an argument}"
            shift 2
            ;;
        --flavor=*)
            FLAVOR="${1#*=}"
            shift
            ;;
        --tag)
            RUN_TAG="${2:?--tag requires an argument}"
            shift 2
            ;;
        *)
            DISK="$1"
            shift
            ;;
    esac
done

case "${FLAVOR}" in
    work|gaming|gaming-nvidia) ;;
    *)
        echo "ERROR: unknown flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
        exit 1
        ;;
esac

if [[ -z "${SECURE_BOOT}" ]]; then
    if [[ "${FLAVOR}" == "work" ]]; then
        SECURE_BOOT=1
    else
        SECURE_BOOT=0
    fi
elif [[ "${SECURE_BOOT}" == "1" && "${FLAVOR}" != "work" && -z "${MOK_CERT:-}" ]]; then
    echo "ERROR: SECURE_BOOT=1 requires MOK_CERT for gaming (got '${FLAVOR}')" >&2
    exit 1
fi

if [[ -n "${CUSTOM_PASSPHRASE}" ]]; then
    python3 - "${CUSTOM_PASSPHRASE}" <<'PY'
import sys
p = sys.argv[1]
if not p.strip():
    sys.exit("ERROR: --custom-passphrase cannot be blank")
if len(p) < 8:
    sys.exit("ERROR: --custom-passphrase must be at least 8 characters")
bad = [ch for ch in p if not (0x20 <= ord(ch) <= 0x7E)]
if bad:
    sys.exit(f"ERROR: --custom-passphrase contains characters QMP cannot type: {bad!r}")
PY
fi

DISK="${DISK:-${REPO_ROOT}/output/iso/gelatinous-${FLAVOR}-installer-debug.raw}"
if [[ ! -f "${DISK}" ]]; then
    echo "ERROR: installer medium '${DISK}' not found; run VM_DEBUG=1 iso/raw/build-raw-image.sh first" >&2
    exit 1
fi

for req in /dev/kvm qemu-system-x86_64 swtpm; do
    if [[ "${req}" == "/dev/kvm" ]]; then
        [[ -e "${req}" ]] || { echo "ERROR: ${req} required" >&2; exit 1; }
    else
        command -v "${req}" >/dev/null 2>&1 || { echo "ERROR: ${req} required on PATH" >&2; exit 1; }
    fi
done

if [[ "${SECURE_BOOT}" == "1" ]]; then
    OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/ovmf/OVMF_CODE.secboot.fd}"
    OVMF_VARS_SRC="${OVMF_VARS_SRC:-/usr/share/edk2/ovmf/OVMF_VARS.secboot.fd}"
else
    OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/ovmf/OVMF_CODE.fd}"
    OVMF_VARS_SRC="${OVMF_VARS_SRC:-/usr/share/edk2/ovmf/OVMF_VARS.fd}"
fi
if [[ ! -f "${OVMF_CODE}" || ! -f "${OVMF_VARS_SRC}" ]]; then
    echo "ERROR: missing OVMF firmware (${OVMF_CODE}, ${OVMF_VARS_SRC})" >&2
    exit 1
fi

DISK_ABS="$(realpath "${DISK}")"
OUT_DIR="$(dirname "${DISK_ABS}")"
SSH_KEY="${OUT_DIR}/vm-ssh-key"
if [[ ! -f "${SSH_KEY}" ]]; then
    echo "ERROR: ${SSH_KEY} not found (build raw/ISO medium with VM_DEBUG=1)" >&2
    exit 1
fi

IS_ISO=0
TARGET_DEV="vdb"
if [[ "${DISK_ABS}" == *.iso ]]; then
    IS_ISO=1
    if [[ "${ISO_USB}" == "0" ]]; then
        TARGET_DEV="vda"
    fi
fi

if [[ -z "${RUN_TAG}" ]]; then
    if [[ "${UNENCRYPTED}" == "1" ]]; then
        RUN_TAG="e2e-${FLAVOR}-unencrypted"
    else
        RUN_TAG="e2e-${FLAVOR}-encrypted"
    fi
fi

WORK_DIR="${OUT_DIR}/${RUN_TAG}"
rm -rf "${WORK_DIR}"
mkdir -p "${WORK_DIR}/tpmstate" "${WORK_DIR}/screenshots"

TARGET_DISK="${WORK_DIR}/target.raw"
OVMF_VARS="${WORK_DIR}/OVMF_VARS.fd"
SWTPM_SOCK="${WORK_DIR}/swtpm.sock"
SWTPM_LOG="${WORK_DIR}/swtpm.log"
QMP_SOCK="${WORK_DIR}/qmp.sock"
SERIAL_LOG="${WORK_DIR}/vm-serial.log"

truncate -s "${TARGET_SIZE}" "${TARGET_DISK}"
"$(dirname "$0")/secure-boot/ovmf.sh" "${OVMF_VARS_SRC}" "${OVMF_VARS}"

find_free_port() {
    local port="$1"
    while ss -H -tln "sport = :${port}" 2>/dev/null | grep -q .; do
        port=$((port + 1))
    done
    echo "${port}"
}

SSH_PORT="$(find_free_port 2240)"
VNC_PORT="$(find_free_port 5920)"
VM_PID=""
SWTPM_PID=""

qmp_cmd() {
    python3 - "${QMP_SOCK}" "$@" <<'PY'
import json, socket, sys, time

sock_path = sys.argv[1]
action = sys.argv[2]

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(15)
s.connect(sock_path)
f = s.makefile("rwb", buffering=0)

def recv():
    line = f.readline()
    return json.loads(line.decode())

_greeting = recv()
f.write(json.dumps({"execute": "qmp_capabilities"}).encode() + b"\n")
cap = recv()
assert "return" in cap, cap

def run(cmd, args=None):
    msg = {"execute": cmd}
    if args:
        msg["arguments"] = args
    f.write(json.dumps(msg).encode() + b"\n")
    while True:
        resp = recv()
        if "event" in resp:
            continue
        assert "return" in resp, f"QMP {cmd} failed: {resp}"
        return resp["return"]

QCODE_MAP = {
    "-": "minus",
    "_": ["shift", "minus"],
    "=": "equal",
    "+": ["shift", "equal"],
    " ": "spc",
    ".": "dot",
    ">": ["shift", "dot"],
    ",": "comma",
    "<": ["shift", "comma"],
    "/": "slash",
    "?": ["shift", "slash"],
    ";": "semicolon",
    ":": ["shift", "semicolon"],
    "'": "apostrophe",
    '"': ["shift", "apostrophe"],
    "[": "bracket_left",
    "{": ["shift", "bracket_left"],
    "]": "bracket_right",
    "}": ["shift", "bracket_right"],
    "\\": "backslash",
    "|": ["shift", "backslash"],
    "`": "grave_accent",
    "~": ["shift", "grave_accent"],
    "!": ["shift", "1"],
    "@": ["shift", "2"],
    "#": ["shift", "3"],
    "$": ["shift", "4"],
    "%": ["shift", "5"],
    "^": ["shift", "6"],
    "&": ["shift", "7"],
    "*": ["shift", "8"],
    "(": ["shift", "9"],
    ")": ["shift", "0"],
}

def send_char(ch):
    if ch in QCODE_MAP:
        mapped = QCODE_MAP[ch]
        keys = mapped if isinstance(mapped, list) else [mapped]
    elif "A" <= ch <= "Z":
        keys = ["shift", ch.lower()]
    elif ("a" <= ch <= "z") or ("0" <= ch <= "9"):
        keys = [ch]
    else:
        raise ValueError(f"Unsupported character for QMP typing: {ch!r}")
    run("send-key", {"keys": [{"type": "qcode", "data": k} for k in keys]})
    time.sleep(0.015)

if action == "screendump":
    run("screendump", {"filename": sys.argv[3]})
elif action == "type_text":
    for ch in sys.argv[3]:
        send_char(ch)
elif action == "type_and_enter":
    for ch in sys.argv[3]:
        send_char(ch)
    run("send-key", {"keys": [{"type": "qcode", "data": "ret"}]})
elif action == "click":
    px, py = int(sys.argv[3]), int(sys.argv[4])
    w = int(sys.argv[5]) if len(sys.argv) > 5 else 1280
    h = int(sys.argv[6]) if len(sys.argv) > 6 else 800
    ax = int(px * 32767 / w)
    ay = int(py * 32767 / h)
    run("input-send-event", {"events": [
        {"type": "abs", "data": {"axis": "x", "value": ax}},
        {"type": "abs", "data": {"axis": "y", "value": ay}},
    ]})
    time.sleep(0.15)
    run("input-send-event", {"events": [{"type": "btn", "data": {"down": True, "button": "left"}}]})
    time.sleep(0.15)
    run("input-send-event", {"events": [{"type": "btn", "data": {"down": False, "button": "left"}}]})
elif action == "key":
    keys = [k.strip() for k in sys.argv[3].split("+") if k.strip()]
    run("send-key", {"keys": [{"type": "qcode", "data": k} for k in keys]})
elif action == "quit":
    run("quit")
PY
}

stop_vm() {
    if [[ -n "${VM_PID}" ]] && kill -0 "${VM_PID}" 2>/dev/null; then
        if [[ -S "${QMP_SOCK}" ]]; then
            qmp_cmd quit >/dev/null 2>&1 || true
        fi
        for _ in $(seq 1 15); do
            kill -0 "${VM_PID}" 2>/dev/null || break
            sleep 0.5
        done
        if kill -0 "${VM_PID}" 2>/dev/null; then
            kill "${VM_PID}" 2>/dev/null || true
            for _ in $(seq 1 10); do
                kill -0 "${VM_PID}" 2>/dev/null || break
                sleep 0.5
            done
        fi
        if kill -0 "${VM_PID}" 2>/dev/null; then
            kill -9 "${VM_PID}" 2>/dev/null || true
        fi
        wait "${VM_PID}" 2>/dev/null || true
    fi
    VM_PID=""
    rm -f "${QMP_SOCK}" || true
}

start_swtpm() {
    stop_swtpm
    rm -f "${SWTPM_SOCK}"
    swtpm socket \
        --tpm2 \
        --tpmstate "dir=${WORK_DIR}/tpmstate" \
        --ctrl "type=unixio,path=${SWTPM_SOCK}" \
        --log "file=${SWTPM_LOG},level=20" &
    SWTPM_PID=$!
    for _ in $(seq 1 50); do
        [[ -S "${SWTPM_SOCK}" ]] && return 0
        if ! kill -0 "${SWTPM_PID}" 2>/dev/null; then
            echo "ERROR: swtpm exited unexpectedly" >&2
            cat "${SWTPM_LOG}" >&2 || true
            exit 1
        fi
        sleep 0.1
    done
    echo "ERROR: swtpm socket did not appear" >&2
    exit 1
}

stop_swtpm() {
    if [[ -n "${SWTPM_PID}" ]] && kill -0 "${SWTPM_PID}" 2>/dev/null; then
        kill "${SWTPM_PID}" 2>/dev/null || true
        for _ in $(seq 1 10); do
            kill -0 "${SWTPM_PID}" 2>/dev/null || break
            sleep 0.2
        done
        if kill -0 "${SWTPM_PID}" 2>/dev/null; then
            kill -9 "${SWTPM_PID}" 2>/dev/null || true
        fi
        wait "${SWTPM_PID}" 2>/dev/null || true
    fi
    SWTPM_PID=""
    rm -f "${SWTPM_SOCK}" || true
}

cleanup() {
    stop_vm
    stop_swtpm
}
trap cleanup EXIT INT TERM

launch_qemu() {
    local mode="$1" with_tpm="$2" stage_log="$3"
    local vnc_disp="$((VNC_PORT - 5900))"
    local args=()

    rm -f "${QMP_SOCK}" "${stage_log}"
    if [[ "${SECURE_BOOT}" == "1" ]]; then
        args+=(-machine q35,smm=on,accel=kvm -global driver=cfi.pflash01,property=secure,value=on)
    else
        args+=(-machine q35,accel=kvm)
    fi
    args+=(
        -cpu host
        -smp "${VM_CPUS}"
        -m "${VM_RAM}"
        -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}"
        -drive "if=pflash,format=raw,file=${OVMF_VARS}"
    )
    if [[ "${mode}" == "live" ]]; then
        if [[ "${IS_ISO}" == "1" && "${ISO_USB}" == "0" ]]; then
            args+=(
                -device virtio-scsi-pci,id=scsi0
                -drive "id=cd0,if=none,format=raw,readonly=on,file=${DISK_ABS}"
                -device "scsi-cd,bus=scsi0.0,drive=cd0,bootindex=1"
                -drive "file=${TARGET_DISK},format=raw,if=virtio"
            )
        elif [[ "${IS_ISO}" == "1" ]]; then
            # Attach live USB ISO writable in guest via snapshot=on (host .iso stays untouched)
            # so E2E verifies backing USB disks are locked ro=1 and hidden from sysinstall.
            args+=(
                -drive "file=${DISK_ABS},format=raw,snapshot=on,if=virtio"
                -drive "file=${TARGET_DISK},format=raw,if=virtio"
            )
        else
            args+=(
                -drive "file=${DISK_ABS},format=raw,readonly=on,if=virtio"
                -drive "file=${TARGET_DISK},format=raw,if=virtio"
            )
        fi
    else
        args+=(-drive "file=${TARGET_DISK},format=raw,if=virtio")
    fi
    if [[ "${with_tpm}" == "1" ]]; then
        args+=(
            -chardev "socket,id=chrtpm,path=${SWTPM_SOCK}"
            -tpmdev "emulator,id=tpm0,chardev=chrtpm"
            -device "tpm-tis,tpmdev=tpm0"
        )
    fi
    local gpu_dev="${QEMU_GPU_DEV:-}"
    if [[ -z "${gpu_dev}" ]]; then
        if qemu-system-x86_64 -device help 2>/dev/null | grep -q '"virtio-gpu-pci"'; then
            gpu_dev="virtio-gpu-pci"
        else
            gpu_dev="virtio-vga"
        fi
    fi
    args+=(
        -vga none
        -device "${gpu_dev},xres=1280,yres=800"
        -device qemu-xhci
        -device usb-kbd
        -device usb-tablet
        -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
        -device virtio-net-pci,netdev=net0
        -vnc "127.0.0.1:${vnc_disp}"
        -qmp "unix:${QMP_SOCK},server=on,wait=off"
        -serial "file:${stage_log}"
        -display none
    )
    qemu-system-x86_64 "${args[@]}" &
    VM_PID=$!
}

ssh_vm() {
    ssh -n -i "${SSH_KEY}" \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        -o ConnectTimeout=5 \
        -p "${SSH_PORT}" root@127.0.0.1 "$@"
}

wait_for_ssh() {
    local max_iters="${1:-90}" stage_log="${2:-${SERIAL_LOG}}"
    local ready=0
    for _ in $(seq 1 "${max_iters}"); do
        if ! kill -0 "${VM_PID}" 2>/dev/null; then
            echo "ERROR: QEMU exited unexpectedly while waiting for SSH" >&2
            tail -n 80 "${stage_log}" >&2 || true
            exit 1
        fi
        if ssh_vm true 2>/dev/null; then
            ready=1
            break
        fi
        sleep 2
    done
    if [[ "${ready}" != "1" ]]; then
        echo "ERROR: timed out waiting for VM SSH" >&2
        tail -n 100 "${stage_log}" >&2 || true
        exit 1
    fi
}

wait_for_live_oneshot_unit() {
    local unit="$1" log_path="$2" done_regex="$3" max_iters="${4:-60}"
    local status=""
    for _ in $(seq 1 "${max_iters}"); do
        status="$(ssh_vm "
            unit=$(printf '%q' "${unit}")
            log_path=$(printf '%q' "${log_path}")
            done_regex=$(printf '%q' "${done_regex}")
            state=\"\$(systemctl show -p ActiveState --value \"\${unit}\" 2>/dev/null || true)\"
            res=\"\$(systemctl show -p Result --value \"\${unit}\" 2>/dev/null || true)\"
            if [[ \"\${state}\" == \"failed\" ]] || { [[ -n \"\${res}\" && \"\${res}\" != \"success\" ]]; } || \
               journalctl -b -u \"\${unit}\" --no-pager -o cat 2>/dev/null | grep -E \"Failed with result|Main process exited, code=exited, status=[1-9]\" >/dev/null; then
                echo \"failed:\${res:-\${state}}\"
            elif [[ \"\${state}\" != \"activating\" && \"\${state}\" != \"deactivating\" ]] && grep -E \"\${done_regex}\" \"\${log_path}\" >/dev/null 2>&1; then
                echo \"done\"
            else
                echo \"pending:\${state}\"
            fi
        " || true)"
        case "${status}" in
            done)
                return 0
                ;;
            failed:*)
                echo "ERROR: ${unit} failed (${status#failed:}):" >&2
                ssh_vm "journalctl -u '${unit}' --no-pager -n 80" >&2 || true
                ssh_vm "cat '${log_path}' 2>/dev/null | tail -n 60" >&2 || true
                exit 1
                ;;
        esac
        sleep 2
    done
    echo "ERROR: timed out waiting for ${unit} (${status:-no status})" >&2
    ssh_vm "cat '${log_path}' 2>/dev/null | tail -n 60" >&2 || true
    exit 1
}

find_oem_next_button() {
    local ppm="$1"
    python3 - "${ppm}" <<'PY'
import sys

def read_ppm(path):
    with open(path, "rb") as f:
        assert f.readline().strip() == b"P6"
        line = f.readline()
        while line.startswith(b"#"):
            line = f.readline()
        w, h = map(int, line.split())
        assert int(f.readline().strip()) == 255
        return w, h, f.read(w * h * 3)

w, h, rgb = read_ppm(sys.argv[1])
def px(x, y):
    i = (y * w + x) * 3
    return rgb[i], rgb[i + 1], rgb[i + 2]

def is_cyan(r, g, b):
    return b > 170 and g > 160 and r < 140

cyan_ys = [y for y in range(25, h - 25) if is_cyan(*px(640, y))]
win_top = (min(cyan_ys) + 4) if len(cyan_ys) >= 2 else 40
win_bottom = (max(cyan_ys) - 4) if len(cyan_ys) >= 2 else h - 76
if win_bottom <= win_top + 180:
    win_top, win_bottom = 40, h - 76

mid_y = (win_top + win_bottom) // 2
cyan_xs = [x for x in range(2, w - 2) if is_cyan(*px(x, mid_y))]
win_left = (min(cyan_xs) + 4) if len(cyan_xs) >= 2 else 8
win_right = (max(cyan_xs) - 4) if len(cyan_xs) >= 2 else w - 8
if win_right <= win_left + 300:
    win_left, win_right = 8, w - 8

pts = []
for y in range(max(win_top + 100, win_bottom - 120), max(win_top + 101, win_bottom - 8)):
    for x in range(w // 2, max(w // 2 + 1, w - 20)):
        if is_cyan(*px(x, y)) and is_cyan(*px(x, y - 4)) and is_cyan(*px(x, y + 4)) and is_cyan(*px(x - 6, y)) and is_cyan(*px(x + 6, y)):
            pts.append((x, y))

if len(pts) < 80:
    sys.exit(f"ERROR: active cyan Next/Finish button not found in {sys.argv[1]} (pts={len(pts)}, win={win_left}..{win_right},{win_top}..{win_bottom})")
print(sum(p[0] for p in pts) // len(pts), sum(p[1] for p in pts) // len(pts))
PY
}

find_oem_user_inputs() {
    local ppm="$1"
    python3 - "${ppm}" <<'PY'
import sys

def read_ppm(path):
    with open(path, "rb") as f:
        assert f.readline().strip() == b"P6"
        line = f.readline()
        while line.startswith(b"#"):
            line = f.readline()
        w, h = map(int, line.split())
        assert int(f.readline().strip()) == 255
        return w, h, f.read(w * h * 3)

w, h, rgb = read_ppm(sys.argv[1])
def px(x, y):
    i = (y * w + x) * 3
    return rgb[i], rgb[i + 1], rgb[i + 2]

def is_cyan(r, g, b):
    return b > 170 and g > 160 and r < 140

cyan_ys = [y for y in range(25, h - 25) if is_cyan(*px(640, y))]
win_top = (min(cyan_ys) + 4) if len(cyan_ys) >= 2 else 40
win_bottom = (max(cyan_ys) - 4) if len(cyan_ys) >= 2 else h - 76
if win_bottom <= win_top + 180:
    win_top, win_bottom = 40, h - 76

bg_r, bg_g, bg_b = px(100, (win_top + win_bottom) // 2)

xs = list(range(360, min(920, w), 4))
border_ys = []
for y in range(win_top + 110, win_bottom - 80):
    hits = 0
    for x in xs:
        r, g, b = px(x, y)
        if max(r - bg_r, g - bg_g, b - bg_b) >= 25:
            hits += 1
    if hits >= int(len(xs) * 0.80):
        border_ys.append(y)

lines = []
for y in border_ys:
    if not lines or y - lines[-1][1] > 2:
        lines.append([y, y])
    else:
        lines[-1][1] = y

boxes = []
i = 0
while i + 1 < len(lines):
    gap = lines[i + 1][0] - lines[i][1]
    if 24 <= gap <= 46:
        boxes.append((lines[i][0], lines[i + 1][1]))
        i += 2
    else:
        i += 1

if len(boxes) != 4:
    sys.exit(f"ERROR: expected 4 input rows on OEM Create Account page, got {boxes} (lines={lines})")
print(" ".join(str((y0 + y1) // 2) for y0, y1 in boxes))
PY
}

poweroff_vm() {
    ssh_vm 'nohup poweroff >/dev/null 2>&1 </dev/null &' || true
    for _ in $(seq 1 60); do
        if ! kill -0 "${VM_PID}" 2>/dev/null; then
            break
        fi
        sleep 0.5
    done
    stop_vm
}

ppm_to_png_and_check() {
    local ppm="$1" png="$2" label="$3" min_nonblack="${4:-1}" min_colors="${5:-5}"
    qmp_cmd screendump "${ppm}"
    python3 - "${ppm}" "${png}" "${label}" "${min_nonblack}" "${min_colors}" <<'PY'
import struct, sys, zlib

ppm_path, png_path, label = sys.argv[1:4]
min_nonblack, min_colors = int(sys.argv[4]), int(sys.argv[5])
with open(ppm_path, "rb") as f:
    magic = f.readline().strip()
    assert magic == b"P6", f"unexpected PPM header {magic}"
    line = f.readline()
    while line.startswith(b"#"):
        line = f.readline()
    w, h = map(int, line.split())
    maxval = int(f.readline().strip())
    assert maxval == 255
    rgb = f.read(w * h * 3)

assert len(rgb) == w * h * 3, f"short PPM body: {len(rgb)}"
raw = bytearray()
stride = w * 3
for y in range(h):
    raw.append(0)
    raw.extend(rgb[y * stride:(y + 1) * stride])

def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)

png = bytearray(b"\x89PNG\r\n\x1a\n")
png.extend(chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)))
png.extend(chunk(b"IDAT", zlib.compress(bytes(raw), 6)))
png.extend(chunk(b"IEND", b""))
with open(png_path, "wb") as f:
    f.write(png)

step = max(1, (w * h) // 10000)
pixels = set()
nonblack = 0
total = 0
for i in range(0, w * h, step):
    p = rgb[i * 3:(i + 1) * 3]
    pixels.add(p)
    if p != b"\x00\x00\x00":
        nonblack += 1
    total += 1
print(f"{label}: {w}x{h} png={png_path} nonblack={nonblack}/{total} distinct_colors={len(pixels)}")
if nonblack < min_nonblack or len(pixels) < min_colors:
    sys.exit(f"ERROR: {label} screen appears blank/black (nonblack={nonblack}, colors={len(pixels)})")
PY
}

check_no_avc_denials() {
    local phase="$1"
    local avcs audit_avcs
    avcs="$(ssh_vm 'journalctl -b --no-pager | grep -E "avc:\s+denied" || true')"
    if [[ -n "${avcs}" ]]; then
        echo "ERROR: SELinux AVC denials observed (${phase}):" >&2
        echo "${avcs}" >&2
        exit 1
    fi
    if ssh_vm 'command -v ausearch >/dev/null 2>&1'; then
        audit_avcs="$(ssh_vm 'ausearch --input-logs -m avc,user_avc -ts boot 2>&1 || true')"
        if grep -qE "avc:\s*denied" <<<"${audit_avcs}"; then
            echo "ERROR: audit AVC denials observed (${phase}):" >&2
            echo "${audit_avcs}" >&2
            exit 1
        fi
    fi
}

check_system_clean() {
    local phase="$1"
    local sys_state failed_units selinux_mode
    sys_state="$(ssh_vm 'systemctl is-system-running --wait 2>/dev/null || systemctl is-system-running || true')"
    failed_units="$(ssh_vm 'systemctl --failed --no-legend' || true)"
    if [[ -n "${failed_units}" ]]; then
        echo "ERROR: failed systemd units (${phase}):" >&2
        ssh_vm "journalctl -b -p err --no-pager | tail -40" >&2 || true
        echo "${failed_units}" >&2
        exit 1
    fi
    if [[ "${sys_state}" != "running" ]]; then
        echo "ERROR: expected systemd state 'running' (${phase}), got '${sys_state}'" >&2
        exit 1
    fi
    selinux_mode="$(ssh_vm 'getenforce')"
    [[ "${selinux_mode}" == "Enforcing" ]] || { echo "ERROR: SELinux not Enforcing (${phase}): ${selinux_mode}" >&2; exit 1; }
    if [[ "${SECURE_BOOT}" == "1" ]]; then
        local sb
        sb="$(ssh_vm 'python3 -c "import glob, pathlib; p = sorted(glob.glob(\"/sys/firmware/efi/efivars/SecureBoot-*\"))[0]; d = pathlib.Path(p).read_bytes(); print(d[4] if len(d) >= 5 else -1)"')"
        [[ "${sb}" == "1" ]] || { echo "ERROR: UEFI SecureBoot != 1 (${phase}), got '${sb}'" >&2; exit 1; }
    fi
    check_no_avc_denials "${phase}"
}

if [[ "${LVM_TARGET}" == "1" ]]; then
    echo "========================================================================"
    echo "Stage 0: Formatting target /dev/${TARGET_DEV} with GPT + LVM2 PV/VG/LV"
    echo "========================================================================"
    launch_qemu live 0 "${WORK_DIR}/stage0-lvm-serial.log"
    wait_for_ssh 90 "${WORK_DIR}/stage0-lvm-serial.log"
    ssh_vm "
        set -euo pipefail
        printf 'label: gpt\ntype=E6D6D379-F507-44C2-A23C-238F2A3DF928\n' | sfdisk /dev/${TARGET_DEV}
        udevadm settle
        pvcreate -ff -y /dev/${TARGET_DEV}1
        vgcreate glos-lvm-test /dev/${TARGET_DEV}1
        lvcreate -y -L 1G -n root glos-lvm-test
        mkfs.ext4 -q /dev/glos-lvm-test/root
        vgchange -an glos-lvm-test
        sync
    " || {
        echo "ERROR: Stage 0 LVM setup on /dev/${TARGET_DEV} failed" >&2
        exit 1
    }
    poweroff_vm
fi

echo "========================================================================"
echo "Stage 1: Live medium boot & ADR-0001 installation (UNENCRYPTED=${UNENCRYPTED}, SECURE_BOOT=${SECURE_BOOT}, LVM_TARGET=${LVM_TARGET})"
echo "========================================================================"
start_swtpm
launch_qemu live 1 "${WORK_DIR}/stage1-live-serial.log"
wait_for_ssh 90 "${WORK_DIR}/stage1-live-serial.log"
check_system_clean "stage1-live-boot"

ssh_vm '
    set -euo pipefail
    test -L /run/udev/rules.d/69-dm-lvm.rules
    [[ "$(readlink /run/udev/rules.d/69-dm-lvm.rules)" == "/dev/null" ]]
    [[ "$(systemctl is-active lvm2-monitor.service 2>/dev/null || true)" == "inactive" ]]
' || {
    echo "ERROR: live LVM auto-activation mask/unit guard check failed" >&2
    exit 1
}
if [[ "${LVM_TARGET}" == "1" ]]; then
    ssh_vm "
        set -euo pipefail
        udevadm settle
        active_lvs=\"\$(lvs --noheadings -o lv_name -S 'lv_active=active' 2>/dev/null || true)\"
        [[ -z \"\${active_lvs}\" ]] || { echo \"ERROR: LVM volume auto-activated on live boot: \${active_lvs}\" >&2; exit 1; }
        [[ ! -e /dev/glos-lvm-test/root ]]
        [[ \"\$(lsblk -rnpo TYPE /dev/${TARGET_DEV})\" == *part* ]]
    " || {
        echo "ERROR: live LVM target verification failed on /dev/${TARGET_DEV}" >&2
        exit 1
    }
fi

ssh_vm 'grep -qE "(^| )gelatinous\.live( |$)" /proc/cmdline && grep -qE "(^| )gelatinous\.live\.installer=gnome-setup( |$)" /proc/cmdline' || {
    echo "ERROR: live /proc/cmdline missing gelatinous.live args" >&2
    exit 1
}
if [[ "${IS_ISO}" == "1" ]]; then
    ssh_vm '
        set -euo pipefail
        grep -Eq "(^| )gelatinous\.live\.iso=[^ ]+" /proc/cmdline
        mountpoint -q /run/gelatinous-live/iso
        mountpoint -q /run/gelatinous-live/squashfs
        loop_dev="$(cat /run/gelatinous-live/iso-loop)"
        test -b "${loop_dev}"
    ' || {
        echo "ERROR: live ISO mount/loop verification failed" >&2
        exit 1
    }
fi
for skipped in uupd.timer brew-setup.service bootc-generic-growpart.service bootloader-update.service; do
    act="$(ssh_vm "systemctl is-active ${skipped} 2>/dev/null || true")"
    if [[ "${act}" == "active" ]]; then
        echo "ERROR: unit ${skipped} unexpectedly active in live session" >&2
        exit 1
    fi
done

for _ in $(seq 1 30); do
    if ssh_vm 'pgrep -u liveuser -x cosmic-session >/dev/null && pgrep -u liveuser -x cosmic-comp >/dev/null && pgrep -u liveuser -x cosmic-panel >/dev/null && pgrep -u liveuser -x gnome-setup >/dev/null'; then
        break
    fi
    sleep 1
done
ssh_vm 'pgrep -u liveuser -x cosmic-session >/dev/null && pgrep -u liveuser -x cosmic-comp >/dev/null && pgrep -u liveuser -x cosmic-panel >/dev/null && pgrep -u liveuser -x gnome-setup >/dev/null' || {
    echo "ERROR: liveuser COSMIC session or gnome-setup autostart did not start" >&2
    exit 1
}
ssh_vm 'pgrep -au liveuser "cosmic-session|cosmic-comp|cosmic-panel|gnome-setup"'
ssh_vm '
    set -euo pipefail
    [[ "$(readlink -f /opt/google)" == "/usr/lib/opt/google" ]]
    [[ "$(getent passwd liveuser | cut -d: -f7)" == "/usr/bin/zsh" ]]
    test -f /var/home/liveuser/.zshrc
    /usr/bin/google-chrome-stable --version >/dev/null
    su - liveuser -c "google-chrome-stable --headless --disable-gpu --no-first-run --dump-dom about:blank 2>/dev/null" | grep -i "<html" >/dev/null
    grep -qF "\"google-chrome\"" /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites
    resolvectl mdns | grep -qx "Global: resolve"
    resolvectl mdns | grep -E "^Link .* resolve$" >/dev/null
    resolvectl status | grep -F "mDNS=resolve" >/dev/null
' || {
    echo "ERROR: live Chrome or mDNS check failed" >&2
    exit 1
}
sleep 6
ppm_to_png_and_check "${WORK_DIR}/screenshots/01-live-gnome-setup.ppm" "${WORK_DIR}/screenshots/01-live-gnome-setup.png" "01-live-gnome-setup"

if [[ "${LIVE_ONLY}" == "1" ]]; then
    ssh_vm '
        set -euo pipefail
        if journalctl -b --no-pager | grep -qE "Failed to load .*XKB|xkbregistry: ERROR|compiled against libxml 215|Failed to set localed keyboard"; then
            echo "ERROR: gnome-setup XKB/libxml2/localed failure observed in live journal" >&2
            exit 1
        fi
        journalctl -b -u NetworkManager --no-pager | grep "libnm-device-plugin-wifi.so" >/dev/null
        [[ "$(nmcli radio wifi)" == "enabled" ]]
        test -f /usr/share/dbus-1/system-services/fi.w1.wpa_supplicant1.service
        test -f /usr/lib/firmware/regulatory.db
    '
    if [[ "${SECURE_BOOT}" == "1" ]]; then
        ssh_vm '
            set -euo pipefail
            expected_pcr=7
            if [[ -f /run/gelatinous-live/ventoy ]] || grep -qw gelatinous.live.pcr7-reenroll /proc/cmdline; then
                expected_pcr=0
            fi
            grep -qx "Encrypt=key-file+tpm2" /run/gelatinous-live/repart.d/*-copy.conf
            grep -qx "TPM2PCRs=${expected_pcr}" /run/gelatinous-live/repart.d/*-copy.conf
        '
    else
        ssh_vm 'grep -qx "Encrypt=key-file" /run/gelatinous-live/repart.d/*-copy.conf && ! grep -q "^TPM2PCRs=" /run/gelatinous-live/repart.d/*-copy.conf'
    fi
    check_no_avc_denials "stage1-live-only"
    poweroff_vm
    stop_swtpm
    echo "Live-only verification PASSED (${RUN_TAG})."
    exit 0
fi

# Click through Language -> Keyboard Layout (search "dvorak")
# -> Welcome -> Select a Disk -> Recovery Key -> Installation Complete.
read -r NEXT_X NEXT_Y < <(python3 - "${WORK_DIR}/screenshots/01-live-gnome-setup.ppm" <<'PY'
import sys
with open(sys.argv[1], "rb") as f:
    hdr = []
    while len(hdr) < 4:
        line = f.readline().decode("ascii").split("#", 1)[0].strip()
        if line:
            hdr.extend(line.split())
    w, h = int(hdr[1]), int(hdr[2])
    rgb = f.read(w * h * 3)
xs, ys = [], []
for y in range(250, 520):
    for x in range(980, 1055):
        i = (y * w + x) * 3
        r, g, b = rgb[i], rgb[i + 1], rgb[i + 2]
        if g > 180 and b > 200 and r < 150:
            xs.append(x)
            ys.append(y)
if xs:
    print((min(xs) + max(xs)) // 2, (min(ys) + max(ys)) // 2)
else:
    print(1026, 351)
PY
)
qmp_cmd click 500 325
sleep 0.4
qmp_cmd click "${NEXT_X}" "${NEXT_Y}"
sleep 2.5
ppm_to_png_and_check "${WORK_DIR}/screenshots/01b-live-gnome-setup-keyboard.ppm" "${WORK_DIR}/screenshots/01b-live-gnome-setup-keyboard.png" "01b-live-gnome-setup-keyboard"

qmp_cmd click 600 288
sleep 0.3
qmp_cmd type_text "dvorak"
sleep 1.5
ppm_to_png_and_check "${WORK_DIR}/screenshots/01c-live-gnome-setup-keyboard-search.ppm" "${WORK_DIR}/screenshots/01c-live-gnome-setup-keyboard-search.png" "01c-live-gnome-setup-keyboard-search"

qmp_cmd click "${NEXT_X}" "${NEXT_Y}"
sleep 2.5
ppm_to_png_and_check "${WORK_DIR}/screenshots/01d-live-gnome-setup-welcome.ppm" "${WORK_DIR}/screenshots/01d-live-gnome-setup-welcome.png" "01d-live-gnome-setup-welcome"

read -r INSTALL_X INSTALL_Y < <(python3 - "${WORK_DIR}/screenshots/01d-live-gnome-setup-welcome.ppm" <<'PY'
import sys

def read_ppm(path):
    with open(path, "rb") as f:
        assert f.readline().strip() == b"P6"
        line = f.readline()
        while line.startswith(b"#"):
            line = f.readline()
        w, h = map(int, line.split())
        assert int(f.readline().strip()) == 255
        return w, h, f.read(w * h * 3)

w, h, rgb = read_ppm(sys.argv[1])
def is_cyan(x, y):
    idx = (y * w + x) * 3
    r, g, b = rgb[idx], rgb[idx + 1], rgb[idx + 2]
    return b > 170 and g > 160 and r < 140

pts = []
for y in range(440, min(680, h - 8)):
    for x in range(560, min(880, w - 16)):
        if is_cyan(x, y) and is_cyan(x, y - 4) and is_cyan(x, y + 4) and is_cyan(x - 12, y) and is_cyan(x + 12, y):
            pts.append((x, y))

if len(pts) < 50:
    print("740 570")
else:
    cx = sum(p[0] for p in pts) // len(pts)
    cy = sum(p[1] for p in pts) // len(pts)
    print(f"{cx} {cy}")
PY
)
echo "Clicking Welcome 'Install Now' button at (${INSTALL_X}, ${INSTALL_Y})..."
qmp_cmd click "${INSTALL_X}" "${INSTALL_Y}"
sleep 2.5

if [[ "${SECURE_BOOT}" == "1" ]]; then
    ssh_vm '
        set -euo pipefail
        for sock_unit in gelatinous-sysinstall.socket gelatinous-cryptenroll.socket; do
            [[ "$(systemctl is-active "${sock_unit}")" == "active" ]]
        done
        grep -qx "Encrypt=key-file+tpm2" /run/gelatinous-live/repart.d/*-copy.conf
        expected_pcr=7
        if [[ -f /run/gelatinous-live/ventoy ]] || grep -qw gelatinous.live.pcr7-reenroll /proc/cmdline; then
            expected_pcr=0
        fi
        grep -qx "TPM2PCRs=${expected_pcr}" /run/gelatinous-live/repart.d/*-copy.conf
        ! grep -q "^Encrypt=" /run/gelatinous-live/repart-unencrypted.d/*-copy.conf
    '
else
    ssh_vm '
        set -euo pipefail
        for sock_unit in gelatinous-sysinstall.socket gelatinous-cryptenroll.socket; do
            [[ "$(systemctl is-active "${sock_unit}")" == "active" ]]
        done
        grep -qx "Encrypt=key-file" /run/gelatinous-live/repart.d/*-copy.conf
        ! grep -q "^TPM2PCRs=" /run/gelatinous-live/repart.d/*-copy.conf
        ! grep -q "^Encrypt=" /run/gelatinous-live/repart-unencrypted.d/*-copy.conf
    '
fi || {
    echo "ERROR: live sysinstall sockets or repart definitions check failed" >&2
    exit 1
}

if [[ "${IS_ISO}" == "1" ]]; then
    backing_list="$(ssh_vm '
        set -euo pipefail
        test -s /run/gelatinous-live/backing-disks
        cat /run/gelatinous-live/backing-disks
        while IFS= read -r bd; do
            [[ -n "${bd}" ]] || continue
            [[ -b "${bd}" ]] || { echo "ERROR: backing disk ${bd} is not a block device" >&2; exit 1; }
            read -r hex_maj hex_min < <(stat -Lc "%t %T" "${bd}")
            bd_sys="$(basename "$(readlink -f "/sys/dev/block/$((16#${hex_maj})):$((16#${hex_min}))")")"
            ro_val="$(cat "/sys/class/block/${bd_sys}/ro")"
            [[ "${ro_val}" == "1" ]] || { echo "ERROR: backing disk ${bd} (${bd_sys}) ro=${ro_val}, expected 1" >&2; exit 1; }
        done < /run/gelatinous-live/backing-disks
    ')" || {
        echo "ERROR: live ISO backing disk protection check failed" >&2
        exit 1
    }
    mapfile -t backing_disks < <(printf '%s\n' "${backing_list}" | sed '/^$/d')
    [[ ${#backing_disks[@]} -gt 0 ]] || {
        echo "ERROR: /run/gelatinous-live/backing-disks was empty" >&2
        exit 1
    }
    cands="$(ssh_vm 'varlinkctl call --collect --json=short /run/systemd/io.systemd.SysInstall io.systemd.SysInstall.ListCandidateDevices '\''{"definitions":["/run/gelatinous-live/repart.d"]}'\''')" || {
        echo "ERROR: SysInstall.ListCandidateDevices check failed" >&2
        exit 1
    }
    python3 - "${TARGET_DEV}" "${cands}" "${backing_disks[@]}" <<'PY'
import json, sys

target_node = f"/dev/{sys.argv[1]}"
raw = sys.argv[2]
backing = set(sys.argv[3:])
parsed = json.loads(raw)
items = parsed if isinstance(parsed, list) else [parsed]
nodes = {item.get("node") for item in items if isinstance(item, dict) and item.get("node")}
print(f"SysInstall candidate devices: {sorted(nodes)} (backing_ro={sorted(backing)})")
if target_node not in nodes:
    sys.exit(f"ERROR: expected target {target_node} in candidate devices {sorted(nodes)}")
overlap = nodes & backing
if overlap:
    sys.exit(f"ERROR: live backing disk(s) {sorted(overlap)} leaked into candidate devices {sorted(nodes)}")
PY
fi

if [[ "${LVM_TARGET}" == "1" ]]; then
    lvm_cands="$(ssh_vm 'varlinkctl call --collect --json=short /run/systemd/io.systemd.SysInstall io.systemd.SysInstall.ListCandidateDevices '\''{"definitions":["/run/gelatinous-live/repart.d"]}'\''')" || {
        echo "ERROR: SysInstall.ListCandidateDevices failed for LVM target" >&2
        exit 1
    }
    python3 - "${TARGET_DEV}" "${lvm_cands}" <<'PY'
import json, sys

target_node = f"/dev/{sys.argv[1]}"
parsed = json.loads(sys.argv[2])
items = parsed if isinstance(parsed, list) else [parsed]
match = next((i for i in items if isinstance(i, dict) and i.get("node") == target_node), None)
if not match:
    sys.exit(f"ERROR: LVM target {target_node} missing from SysInstall.ListCandidateDevices: {items}")
if match.get("fit") != "insufficient_free_space":
    sys.exit(f"ERROR: expected fit='insufficient_free_space' for LVM target {target_node}, got {match!r}")
print(f"Verified SysInstall candidate fit='insufficient_free_space' for LVM target {target_node}")
PY
fi

disk_coords=""
for _ in $(seq 1 15); do
    qmp_cmd screendump "${WORK_DIR}/screenshots/01e-live-gnome-setup-disk.ppm"
    if disk_coords="$(python3 - "${WORK_DIR}/screenshots/01e-live-gnome-setup-disk.ppm" <<'PY' 2>/dev/null
import sys

def read_ppm(path):
    with open(path, "rb") as f:
        assert f.readline().strip() == b"P6"
        line = f.readline()
        while line.startswith(b"#"):
            line = f.readline()
        w, h = map(int, line.split())
        assert int(f.readline().strip()) == 255
        return w, h, f.read(w * h * 3)

w, h, rgb = read_ppm(sys.argv[1])
def px(x, y):
    i = (y * w + x) * 3
    return rgb[i], rgb[i + 1], rgb[i + 2]

def is_cyan(r, g, b):
    return b > 170 and g > 160 and r < 140

cyan_ys = [y for y in range(40, h - 40) if is_cyan(*px(300, y))]
win_top = (min(cyan_ys) + 4) if len(cyan_ys) >= 2 else 122
win_bottom = (max(cyan_ys) - 4) if len(cyan_ys) >= 2 else 584
if win_bottom <= win_top + 120:
    win_top, win_bottom = 122, 584

bg_samples = [px(300, y) for y in range(win_top + 40, win_bottom - 20, 6)]
bg_r = sorted(c[0] for c in bg_samples)[len(bg_samples) // 5]
bg_g = sorted(c[1] for c in bg_samples)[len(bg_samples) // 5]
bg_b = sorted(c[2] for c in bg_samples)[len(bg_samples) // 5]

xs = list(range(490, min(750, w), 4))
light_mode = (bg_r + bg_g + bg_b) > 540
min_delta = 3 if light_mode else 8
min_hits = int(len(xs) * (0.25 if light_mode else 0.75))
active_ys = []
for y in range(win_top + 40, win_bottom - 4):
    hits = 0
    for x in xs:
        r, g, b = px(x, y)
        if r > bg_r + min_delta and g > bg_g + min_delta and b > bg_b + min_delta and (max(r, g, b) - min(r, g, b)) < 35:
            hits += 1
    if hits >= min_hits:
        active_ys.append(y)

bands = []
for y in active_ys:
    if not bands or y - bands[-1][1] > 3:
        bands.append([y, y])
    else:
        bands[-1][1] = y

card_bands = [(y0, y1) for y0, y1 in bands if (y1 - y0 + 1) >= 40]
if len(card_bands) < 2:
    sys.exit(1)

b0, b1 = card_bands[0], card_bands[1]
sw_pts = [(x, y) for y in range(b0[0], b0[1] + 1) for x in range(740, min(870, w)) if is_cyan(*px(x, y))]
if sw_pts:
    sw_x = sum(p[0] for p in sw_pts) // len(sw_pts)
    sw_y = sum(p[1] for p in sw_pts) // len(sw_pts)
else:
    sw_x = 815
    sw_y = (b0[0] + b0[1]) // 2
disk_y = (b1[0] + b1[1]) // 2
print(f"{sw_x} {sw_y} 560 {disk_y}")
PY
    )"; then
        break
    fi
    sleep 1
done
[[ -n "${disk_coords}" ]] || {
    echo "ERROR: timed out waiting for candidate disk row on Select a Disk page" >&2
    exit 1
}
ppm_to_png_and_check "${WORK_DIR}/screenshots/01e-live-gnome-setup-disk.ppm" "${WORK_DIR}/screenshots/01e-live-gnome-setup-disk.png" "01e-live-gnome-setup-disk"
read -r SW_X SW_Y DISK_X DISK_Y <<<"${disk_coords}"

if [[ "${UNENCRYPTED}" == "1" ]]; then
    echo "Disabling Encrypt Disk switch at (${SW_X}, ${SW_Y})..."
    qmp_cmd click "${SW_X}" "${SW_Y}"
    sleep 0.5
fi
echo "Clicking target disk /dev/${TARGET_DEV} at (${DISK_X}, ${DISK_Y})..."
qmp_cmd click "${DISK_X}" "${DISK_Y}"
if [[ "${LVM_TARGET}" == "1" ]]; then
    echo "Waiting for 'Erase and Install' 3s safety countdown on non-empty LVM disk..."
    sleep 5
    ppm_to_png_and_check "${WORK_DIR}/screenshots/01e2-live-erase-confirm.ppm" "${WORK_DIR}/screenshots/01e2-live-erase-confirm.png" "01e2-live-erase-confirm"
    read -r ERASE_X ERASE_Y < <(python3 - "${WORK_DIR}/screenshots/01e2-live-erase-confirm.ppm" <<'PY'
import sys

def read_ppm(path):
    with open(path, "rb") as f:
        assert f.readline().strip() == b"P6"
        line = f.readline()
        while line.startswith(b"#"):
            line = f.readline()
        w, h = map(int, line.split())
        assert int(f.readline().strip()) == 255
        return w, h, f.read(w * h * 3)

w, h, rgb = read_ppm(sys.argv[1])
def is_destructive_red(x, y):
    idx = (y * w + x) * 3
    r, g, b = rgb[idx], rgb[idx + 1], rgb[idx + 2]
    return r > g + 8 and r > b + 8

cx_mid = w // 2
ys = [y for y in range(250, min(600, h)) if is_destructive_red(cx_mid, y)]
if ys:
    cy = (min(ys) + max(ys)) // 2
    xs = [x for x in range(400, min(880, w)) if is_destructive_red(x, cy)]
    cx = ((min(xs) + max(xs)) // 2) if xs else cx_mid
    print(f"{cx} {cy}")
else:
    print("640 444")
PY
    )
    echo "Clicking 'Erase and Install' at (${ERASE_X}, ${ERASE_Y})..."
    qmp_cmd click "${ERASE_X}" "${ERASE_Y}"
else
    sleep 1.5
    echo "Confirming 'Begin Installation?' alert dialog..."
    qmp_cmd key "ret"
fi

echo "Waiting for real gnome-setup installation + gelatinous-sysinstall-post@dev-${TARGET_DEV}.service..."
wait_for_live_oneshot_unit \
    "gelatinous-sysinstall-post@dev-${TARGET_DEV}.service" \
    "/run/gelatinous-install.log" \
    "^==> Gelatinous post-install for /dev/${TARGET_DEV} finished in [0-9]+s$" \
    90

read_live_clipboard() {
    ssh_vm '
        su - liveuser -c '\''
            set -euo pipefail
            export XDG_RUNTIME_DIR="/run/user/$(id -u)"
            for s in "${XDG_RUNTIME_DIR}"/wayland-*; do
                if [[ -S "$s" ]]; then
                    export WAYLAND_DISPLAY="${s##*/}"
                    exec wl-paste -n
                fi
            done
            echo "ERROR: no liveuser Wayland socket found" >&2
            exit 1
        '\''
    '
}

test_luks_passphrase() {
    local dev="$1" slot="$2" secret="$3"
    printf '%s' "${secret}" | ssh -i "${SSH_KEY}" \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        -o ConnectTimeout=5 \
        -p "${SSH_PORT}" root@127.0.0.1 \
        "cryptsetup open --test-passphrase --disable-external-tokens --key-file=- --key-slot=${slot} ${dev}" >/dev/null 2>&1
}

luks_part=""
BOOT_PASSPHRASE=""
RECOVERY_KEY=""
if [[ "${UNENCRYPTED}" == "0" ]]; then
    luks_part="$(ssh_vm "lsblk -rnpo NAME,FSTYPE /dev/${TARGET_DEV} | awk '\$2 == \"crypto_LUKS\" {print \$1; exit}'")"
    [[ -n "${luks_part}" ]] || { echo "ERROR: no crypto_LUKS partition found on /dev/${TARGET_DEV}" >&2; exit 1; }

    boot_slot=""
    if [[ "${SECURE_BOOT}" == "0" ]]; then
        BOOT_PASSPHRASE="boot-passphrase-test-01"
        sleep 4
        ppm_to_png_and_check "${WORK_DIR}/screenshots/01e3-live-gnome-setup-boot-passphrase.ppm" "${WORK_DIR}/screenshots/01e3-live-gnome-setup-boot-passphrase.png" "01e3-live-gnome-setup-boot-passphrase"
        echo "Entering disk boot passphrase on PassphrasePage (Secure Boot off)..."
        qmp_cmd type_text "${BOOT_PASSPHRASE}"
        sleep 0.3
        qmp_cmd key "tab"
        sleep 0.2
        qmp_cmd key "tab"
        sleep 0.2
        qmp_cmd type_and_enter "${BOOT_PASSPHRASE}"
        for _ in $(seq 1 20); do
            slots_boot="$(ssh_vm "varlinkctl call --collect --json=short /run/systemd/io.systemd.CryptEnroll io.systemd.CryptEnroll.ListSlots '{\"node\":\"${luks_part}\"}'" 2>/dev/null || true)"
            boot_slot="$(python3 - "${slots_boot}" <<'PY' 2>/dev/null || true
import json, sys
slots = [s for s in json.loads(sys.argv[1]) if isinstance(s, dict)]
pw = sorted(s["slot"] for s in slots if s.get("type") == "password")
if len(pw) == 2:
    print(pw[-1])
PY
            )"
            [[ -n "${boot_slot}" ]] && break
            sleep 1
        done
        [[ -n "${boot_slot}" ]] || {
            echo "ERROR: PassphrasePage did not enroll boot passphrase on ${luks_part}" >&2
            ssh_vm "cryptsetup luksDump ${luks_part}" >&2 || true
            exit 1
        }
    fi

    sleep 4
    ppm_to_png_and_check "${WORK_DIR}/screenshots/01f-live-gnome-setup-recovery-key.ppm" "${WORK_DIR}/screenshots/01f-live-gnome-setup-recovery-key.png" "01f-live-gnome-setup-recovery-key"

    if [[ -n "${CUSTOM_PASSPHRASE}" ]]; then
        echo "Testing Custom recovery passphrase mode..."
        qmp_cmd key "alt+u"
        sleep 0.6
        qmp_cmd type_text "${CUSTOM_PASSPHRASE}"
        sleep 0.3
        qmp_cmd key "tab"
        sleep 0.2
        qmp_cmd key "tab"
        sleep 0.2
        qmp_cmd type_text "${CUSTOM_PASSPHRASE}"
        sleep 0.5
        ppm_to_png_and_check "${WORK_DIR}/screenshots/01f2-live-gnome-setup-recovery-custom.ppm" "${WORK_DIR}/screenshots/01f2-live-gnome-setup-recovery-custom.png" "01f2-live-gnome-setup-recovery-custom"
        qmp_cmd key "alt+d"
        RECOVERY_KEY="${CUSTOM_PASSPHRASE}"
    else
        echo "Testing Generated Diceware passphrase (Copy, Regenerate, Custom preview, Confirm, Done)..."
        qmp_cmd key "alt+c"
        sleep 0.5
        diceware_1="$(read_live_clipboard || true)"
        [[ "${diceware_1}" =~ ^[a-z]+(-[a-z]+){5,9}$ ]] || {
            echo "ERROR: clipboard did not contain a valid 6-word Diceware passphrase" >&2
            exit 1
        }
        echo "Generated Diceware #1 verified (6 words)."

        qmp_cmd key "alt+r"
        sleep 0.6
        qmp_cmd key "alt+c"
        sleep 0.5
        diceware_2="$(read_live_clipboard || true)"
        [[ "${diceware_2}" =~ ^[a-z]+(-[a-z]+){5,9}$ ]] || {
            echo "ERROR: clipboard did not contain a valid regenerated Diceware passphrase" >&2
            exit 1
        }
        [[ "${diceware_2}" != "${diceware_1}" ]] || {
            echo "ERROR: Regenerate did not produce a distinct Diceware passphrase" >&2
            exit 1
        }
        echo "Regenerate produced a distinct 6-word Diceware passphrase."

        # Preview Custom mode in a screenshot, then switch back to Generated mode.
        qmp_cmd key "alt+u"
        sleep 0.6
        ppm_to_png_and_check "${WORK_DIR}/screenshots/01f2-live-gnome-setup-recovery-custom.ppm" "${WORK_DIR}/screenshots/01f2-live-gnome-setup-recovery-custom.png" "01f2-live-gnome-setup-recovery-custom"
        qmp_cmd key "alt+g"
        sleep 0.5
        qmp_cmd key "alt+i"
        sleep 0.4
        qmp_cmd key "alt+d"
        RECOVERY_KEY="${diceware_2}"
    fi

    enrolled_ok=0
    recovery_slot=""
    for attempt in $(seq 1 25); do
        empty_rc=0
        ssh_vm "python3 -c 'import ctypes, sys; lib = ctypes.CDLL(\"libcryptsetup.so.12\"); lib.crypt_init.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_char_p]; lib.crypt_load.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p]; lib.crypt_activate_by_passphrase.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_uint32]; lib.crypt_free.argtypes = [ctypes.c_void_p]; cd = ctypes.c_void_p(); sys.exit(2) if lib.crypt_init(ctypes.byref(cd), sys.argv[1].encode()) < 0 else None; ok = lib.crypt_load(cd, b\"LUKS2\", None); sys.exit((lib.crypt_free(cd) or 2)) if ok < 0 else None; r = lib.crypt_activate_by_passphrase(cd, None, -1, b\"\", 0, 0); lib.crypt_free(cd); sys.exit(0 if r >= 0 else 1)' '${luks_part}' 2>/dev/null" || empty_rc=$?
        slots_now="$(ssh_vm "varlinkctl call --collect --json=short /run/systemd/io.systemd.CryptEnroll io.systemd.CryptEnroll.ListSlots '{\"node\":\"${luks_part}\"}'" 2>/dev/null || true)"
        if [[ "${empty_rc}" -eq 1 ]] && recovery_slot="$(python3 - "${slots_now}" "${SECURE_BOOT}" "${boot_slot}" <<'PY' 2>/dev/null
import json, sys
slots = [s for s in json.loads(sys.argv[1]) if isinstance(s, dict)]
secure_boot = sys.argv[2] == "1"
boot_slot = int(sys.argv[3]) if sys.argv[3] else None
types = [s.get("type") for s in slots]
pw_slots = sorted(s["slot"] for s in slots if s.get("type") == "password")
if "recovery" in types:
    sys.exit(1)
if secure_boot:
    if len(pw_slots) == 1 and "tpm2" in types:
        print(pw_slots[0])
        sys.exit(0)
else:
    if len(pw_slots) == 2 and "tpm2" not in types and boot_slot in pw_slots:
        rec = [s for s in pw_slots if s != boot_slot]
        if len(rec) == 1:
            print(rec[0])
            sys.exit(0)
sys.exit(1)
PY
        )"; then
            enrolled_ok=1
            break
        fi
        sleep 1
    done
    [[ "${enrolled_ok}" == "1" && -n "${recovery_slot}" ]] || {
        echo "ERROR: RecoveryKeyPage did not enroll recovery passphrase or wipe temporary empty slot on ${luks_part}" >&2
        ssh_vm "cryptsetup luksDump ${luks_part}" >&2 || true
        exit 1
    }

    luks_dump="$(ssh_vm "cryptsetup luksDump ${luks_part} 2>&1")"
    if [[ "${SECURE_BOOT}" == "1" ]]; then
        grep -q 'systemd-tpm2' <<<"${luks_dump}" || { echo "ERROR: missing systemd-tpm2 token in luksDump" >&2; exit 1; }
    else
        ! grep -q 'systemd-tpm2' <<<"${luks_dump}" || { echo "ERROR: unexpected systemd-tpm2 token with Secure Boot disabled" >&2; exit 1; }
        test_luks_passphrase "${luks_part}" "${boot_slot}" "${BOOT_PASSPHRASE}" || {
            echo "ERROR: enrolled boot passphrase did not unlock slot ${boot_slot} on ${luks_part}" >&2
            exit 1
        }
    fi

    test_luks_passphrase "${luks_part}" "${recovery_slot}" "${RECOVERY_KEY}" || {
        echo "ERROR: enrolled recovery passphrase did not unlock slot ${recovery_slot} on ${luks_part}" >&2
        exit 1
    }
    if test_luks_passphrase "${luks_part}" "${recovery_slot}" "definitely-wrong-passphrase-negative-check"; then
        echo "ERROR: wrong passphrase unexpectedly unlocked slot ${recovery_slot} on ${luks_part}" >&2
        exit 1
    fi
    echo "Verified LUKS2 recovery passphrase on slot ${recovery_slot} with external tokens disabled (and rejected wrong passphrase)."
fi

sleep 2
ppm_to_png_and_check "${WORK_DIR}/screenshots/01g-live-gnome-setup-done.ppm" "${WORK_DIR}/screenshots/01g-live-gnome-setup-done.png" "01g-live-gnome-setup-done"

ssh_vm '
    set -euo pipefail
    if journalctl -b --no-pager | grep -qE "Failed to load .*XKB|xkbregistry: ERROR|compiled against libxml 215|Failed to set localed keyboard"; then
        echo "ERROR: gnome-setup XKB/libxml2/localed failure observed in live journal:" >&2
        journalctl -b --no-pager | grep -E "Failed to load .*XKB|xkbregistry: ERROR|compiled against libxml 215|Failed to set localed keyboard" >&2
        exit 1
    fi
    journalctl -b -u NetworkManager --no-pager | grep "libnm-device-plugin-wifi.so" >/dev/null
    [[ "$(nmcli radio wifi)" == "enabled" ]]
    test -f /usr/share/dbus-1/system-services/fi.w1.wpa_supplicant1.service
    test -f /usr/lib/firmware/regulatory.db
'

check_no_avc_denials "stage1-post-install"
echo "Powering off Stage 1 live VM..."
poweroff_vm
stop_swtpm

echo "========================================================================"
echo "Stage 2: Installed first boot (TPM2/passphrase/plain unlock + cosmic-initial-setup OEM -> desktop)"
echo "========================================================================"
start_swtpm
launch_qemu installed 1 "${WORK_DIR}/stage2-installed-serial.log"
if [[ "${UNENCRYPTED}" == "0" && "${SECURE_BOOT}" == "0" ]]; then
    for _ in $(seq 1 45); do
        if grep -q "Booting " "${WORK_DIR}/stage2-installed-serial.log" 2>/dev/null; then
            break
        fi
        sleep 1
    done
    sleep 12
    echo "Unlocking Stage 2 installed boot with disk boot passphrase via QMP (Secure Boot off)..."
    qmp_cmd type_and_enter "${BOOT_PASSPHRASE}"
fi
wait_for_ssh 120 "${WORK_DIR}/stage2-installed-serial.log"
check_system_clean "stage2-installed-boot"

ssh_vm '! grep -qE "(^| )gelatinous\.live( |$)" /proc/cmdline && grep -qE "composefs(\.digest)?=" /proc/cmdline && grep -qw rhgb /proc/cmdline && grep -qw quiet /proc/cmdline' || {
    echo "ERROR: unexpected /proc/cmdline on installed boot: $(ssh_vm 'cat /proc/cmdline')" >&2
    exit 1
}
if [[ "${UNENCRYPTED}" == "0" ]]; then
    if [[ "${SECURE_BOOT}" == "1" ]]; then
        ssh_vm 'grep -q "rd.luks.uuid=" /proc/cmdline && grep -q "tpm2-device=auto" /proc/cmdline' || {
            echo "ERROR: encrypted installed boot missing rd.luks.uuid or tpm2-device=auto" >&2
            exit 1
        }
        ssh_vm '
            set -euo pipefail
            test ! -e /etc/gelatinous/tpm2-reenroll-pcr7
            src="$(findmnt -nvo SOURCE /sysroot)"
            src="${src%%\[*}"
            luks_dev="$(cryptsetup status "${src#/dev/mapper/}" | awk "/^[[:space:]]*device:/ {print \$2; exit}")"
            python3 - "$(cryptsetup luksDump --dump-json-metadata "${luks_dev}")" <<'\''PY'\''
import json, sys
tokens = [t for t in (json.loads(sys.argv[1]).get("tokens") or {}).values() if t.get("type") == "systemd-tpm2"]
pcrs = [t.get("tpm2-pcrs") for t in tokens]
if pcrs != [[7]]:
    sys.exit(f"ERROR: expected final TPM2 PCR 7 token only, got {pcrs}")
PY
        ' || {
            echo "ERROR: installed LUKS2 TPM2 PCR 7 token check failed" >&2
            exit 1
        }
    else
        ssh_vm 'grep -q "rd.luks.uuid=" /proc/cmdline && ! grep -q "tpm2-device=auto" /proc/cmdline' || {
            echo "ERROR: Secure-Boot-off encrypted boot missing rd.luks.uuid or unexpectedly carries tpm2-device=auto" >&2
            exit 1
        }
    fi
else
    ssh_vm '! grep -q "rd.luks" /proc/cmdline && ! test -s /etc/crypttab' || {
        echo "ERROR: unencrypted installed boot unexpectedly carries LUKS kargs or crypttab" >&2
        exit 1
    }
fi

ssh_vm '
    set -euo pipefail
    test ! -e /boot/loader/entries/gelatinous-live.conf
    [[ "$(efibootmgr | grep -cE "^Boot[0-9A-Fa-f]{4}\*?[[:space:]]+Gelatinous OS([[:space:]]|$)")" == "1" ]]
    test -f /run/greetd/cosmic-greeter-runtime.toml
    [[ "$(ls -Z /run/greetd/cosmic-greeter-runtime.toml | awk "{print \$1}")" == *":xdm_var_run_t:"* ]]
    test ! -e /etc/greetd/cosmic-greeter-runtime.toml
    [[ "$(systemctl show -p ActiveState --value gelatinous-luks-guard.service)" == "active" ]]
    [[ "$(systemctl show -p Result --value gelatinous-luks-guard.service)" == "success" ]]
    test ! -e /run/gelatinous-luks-empty-slot
' || {
    echo "ERROR: live entry persisted, Gelatinous OS NVRAM boot entry mismatch, greetd runtime config, or LUKS guard failed" >&2
    exit 1
}

EXPECTED_PRETTY="Gelatinous OS (COSMIC Work)"
if [[ "${FLAVOR}" == "gaming" ]]; then
    EXPECTED_PRETTY="Gelatinous OS (COSMIC Gaming)"
elif [[ "${FLAVOR}" == "gaming-nvidia" ]]; then
    EXPECTED_PRETTY="Gelatinous OS (COSMIC Gaming NVIDIA)"
fi
ssh_vm "
    set -euo pipefail
    . /etc/os-release
    [[ \"\${NAME:-}\" == 'Gelatinous OS' ]]
    [[ \"\${PRETTY_NAME:-}\" == '${EXPECTED_PRETTY}' ]]
    [[ \"\${LOGO:-}\" == 'glos-logo' ]]
    [[ \"\$(readlink -f /opt/google)\" == '/usr/lib/opt/google' ]]
    /usr/bin/google-chrome-stable --version >/dev/null
    grep -qF '\"google-chrome\"' /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites
    resolvectl mdns | grep -qx 'Global: resolve'
    resolvectl mdns | grep -E '^Link .* resolve$' >/dev/null
    resolvectl status | grep -F 'mDNS=resolve' >/dev/null
    test -f /etc/fastfetch/config.jsonc
    test -f /usr/share/glos/fastfetch-logo.txt
    test -f /usr/share/icons/hicolor/256x256/apps/glos-logo.png
    test -f /usr/share/pixmaps/system-logo-white.png
    test -f /usr/share/plymouth/themes/spinner/watermark.png
    grep -qxF 'title ${EXPECTED_PRETTY}' /boot/loader/entries/*.conf
    if grep -qi 'Hummingbird OS' /boot/loader/entries/*.conf; then
        echo 'ERROR: installed BLS entry still references Hummingbird OS' >&2
        cat /boot/loader/entries/*.conf >&2
        exit 1
    fi
    journalctl -b -u NetworkManager --no-pager | grep 'libnm-device-plugin-wifi.so' >/dev/null
    [[ \"\$(nmcli radio wifi)\" == 'enabled' ]]
    [[ \"\$(systemctl is-active ModemManager.service)\" == 'active' ]]
    command -v wpa_supplicant >/dev/null
    test -f /usr/share/dbus-1/system-services/fi.w1.wpa_supplicant1.service
    test -f /usr/lib/firmware/regulatory.db
"

if [[ "${FLAVOR}" == "work" ]]; then
    ssh_vm 'grep -qE "\[(integrity|confidentiality)\]" /sys/kernel/security/lockdown' || {
        echo "ERROR: work flavor missing lockdown integrity" >&2
        exit 1
    }
fi

ssh_vm '
    set -euo pipefail
    fstype="$(findmnt -nvo FSTYPE /sysroot)"
    [[ "${fstype}" == "btrfs" ]]
    size_bytes="$(df -B1 --output=size /sysroot | tail -1 | tr -d " ")"
    (( size_bytes > 15000000000 ))
    objects="$(find /sysroot/composefs/objects -type f | wc -l)"
    verity="$(find /sysroot/composefs/objects -type f -print0 | xargs -0r lsattr 2>/dev/null | awk "\$1 ~ /V/" | wc -l)"
    echo "Installed /sysroot size=${size_bytes} composefs verity=${verity}/${objects}"
    (( objects > 0 && verity == objects ))
    ! journalctl -b --no-pager | grep -qiE "FILE CORRUPTED|fs-verity.*error|fsverity.*error"
    resolvectl status >/dev/null
    ! journalctl -b -u systemd-resolved --no-pager | grep -q "Failed to open /etc/resolv.conf"
    bootc status
'

if [[ "${UNENCRYPTED}" == "0" ]]; then
    ssh_vm 'findmnt -nvo SOURCE /sysroot | grep -q "^/dev/mapper/luks-"' || {
        echo "ERROR: expected /sysroot backed by /dev/mapper/luks-*" >&2
        exit 1
    }
fi

echo "Verifying pristine OEM state (0 human users) and OEM cosmic-initial-setup launch..."
ssh_vm '! awk -F: '\''$3 >= 1000 && $3 < 60000 && $1 != "nobody" { found=1 } END { exit !found }'\'' /etc/passwd' || {
    echo "ERROR: expected zero UID >= 1000 users before OEM setup" >&2
    exit 1
}

oem_ready=0
for _ in $(seq 1 30); do
    if ssh_vm 'pgrep -x greetd >/dev/null && pgrep -u cosmic-initial-setup -x cosmic-session >/dev/null && pgrep -u cosmic-initial-setup -x cosmic-comp >/dev/null && pgrep -u cosmic-initial-setup -f "[/]usr/bin/cosmic-initial-setup" >/dev/null'; then
        oem_ready=1
        break
    fi
    sleep 1
done
[[ "${oem_ready}" == "1" ]] || {
    echo "ERROR: OEM cosmic-initial-setup session did not start automatically on 0-user first boot" >&2
    exit 1
}
sleep 5

oem_capture_and_advance() {
    local name="$1"
    sleep 1.5
    ppm_to_png_and_check "${WORK_DIR}/screenshots/${name}.ppm" "${WORK_DIR}/screenshots/${name}.png" "${name}"
    local nx ny
    read -r nx ny < <(find_oem_next_button "${WORK_DIR}/screenshots/${name}.ppm")
    echo "OEM step ${name}: clicking Next/Finish at (${nx}, ${ny})..."
    qmp_cmd click "${nx}" "${ny}"
}

oem_capture_and_advance "02a-oem-a11y"
oem_capture_and_advance "02b-oem-language"
oem_capture_and_advance "02c-oem-keyboard"

sleep 1.5
qmp_cmd screendump "${WORK_DIR}/screenshots/02d-oem-account.ppm"
read -r OEM_U1 OEM_U2 OEM_U3 OEM_U4 < <(find_oem_user_inputs "${WORK_DIR}/screenshots/02d-oem-account.ppm")
echo "Filling OEM Create Account fields at x=640 y=(${OEM_U1}, ${OEM_U2}, ${OEM_U3}, ${OEM_U4})..."
qmp_cmd click 640 "${OEM_U1}"
sleep 0.2
# Full name "Cosmic" auto-populates User name "cosmic" in cosmic-initial-setup
# (its EditorField::Username handler rejects clearing the field to an empty string).
qmp_cmd type_text "Cosmic"
sleep 0.2
qmp_cmd click 640 "${OEM_U3}"
sleep 0.2
qmp_cmd type_text "cosmic"
sleep 0.2
qmp_cmd click 640 "${OEM_U4}"
sleep 0.2
qmp_cmd type_text "cosmic"
sleep 0.6
ppm_to_png_and_check "${WORK_DIR}/screenshots/02d-oem-account.ppm" "${WORK_DIR}/screenshots/02d-oem-account.png" "02d-oem-account"
read -r OEM_NX OEM_NY < <(find_oem_next_button "${WORK_DIR}/screenshots/02d-oem-account.ppm")
echo "OEM step 02d-oem-account: clicking Next at (${OEM_NX}, ${OEM_NY})..."
qmp_cmd click "${OEM_NX}" "${OEM_NY}"

sleep 1.5
qmp_cmd type_text "Chicago"
sleep 1.2
qmp_cmd key "ret"
sleep 1.2
ppm_to_png_and_check "${WORK_DIR}/screenshots/02e-oem-location.ppm" "${WORK_DIR}/screenshots/02e-oem-location.png" "02e-oem-location"
if ! read -r OEM_NX OEM_NY < <(find_oem_next_button "${WORK_DIR}/screenshots/02e-oem-location.ppm" 2>/dev/null); then
    echo "Note: pressing Enter did not highlight Next on Location; clicking first result row..."
    qmp_cmd click 640 245
    sleep 1.0
    ppm_to_png_and_check "${WORK_DIR}/screenshots/02e-oem-location.ppm" "${WORK_DIR}/screenshots/02e-oem-location.png" "02e-oem-location"
    read -r OEM_NX OEM_NY < <(find_oem_next_button "${WORK_DIR}/screenshots/02e-oem-location.ppm")
fi
echo "OEM step 02e-oem-location: clicking Next at (${OEM_NX}, ${OEM_NY})..."
qmp_cmd click "${OEM_NX}" "${OEM_NY}"

oem_capture_and_advance "02f-oem-appearance"
oem_capture_and_advance "02g-oem-layout"
oem_capture_and_advance "02h-oem-workflow"
oem_capture_and_advance "02i-oem-shortcuts"
oem_capture_and_advance "02j-oem-launcher"

echo "Waiting for OEM handoff + automatic transition to cosmic-greeter..."
oem_done=0
for _ in $(seq 1 40); do
    if ssh_vm '
        [[ "$(systemctl show -p ActiveState --value gelatinous-oem-handoff.service 2>/dev/null || true)" == "active" ]] && \
        [[ "$(systemctl show -p Result --value gelatinous-oem-handoff.service 2>/dev/null || true)" == "success" ]] && \
        pgrep -u cosmic-greeter -x cosmic-greeter >/dev/null && \
        ! pgrep -u cosmic-initial-setup >/dev/null
    '; then
        oem_done=1
        break
    fi
    sleep 1
done
[[ "${oem_done}" == "1" ]] || {
    echo "ERROR: OEM initial setup handoff or automatic cosmic-greeter transition failed" >&2
    ssh_vm 'systemctl status gelatinous-oem-handoff.path gelatinous-oem-handoff.service --no-pager; journalctl -b -u gelatinous-oem-handoff.service --no-pager -n 40; ps -ef | grep -E "greetd|cosmic"' >&2 || true
    exit 1
}

ssh_vm '
    set -euo pipefail
    test "$(id -u cosmic)" = "1000"
    [[ "$(getent passwd cosmic | cut -d: -f7)" == "/usr/bin/zsh" ]]
    test -f /var/home/cosmic/.zshrc
    id -nG cosmic | grep -qw wheel
    [[ "$(timedatectl show -p Timezone --value)" == "America/Chicago" ]]
    [[ "$(ls -Zd /etc/localtime | awk "{print \$1}")" == *":locale_t:"* ]]
    grep -E "^cosmic:" /etc/subuid >/dev/null
    grep -E "^cosmic:" /etc/subgid >/dev/null
    [[ "$(ls -Z /etc/passwd | awk "{print \$1}")" == *":passwd_file_t:"* ]]
    [[ "$(ls -Z /etc/shadow | awk "{print \$1}")" == *":shadow_t:"* ]]
    [[ "$(ls -dZ /var/home/cosmic | awk "{print \$1}")" == *":user_home_dir_t:"* ]]
    test -d /var/home/cosmic/.config/cosmic
    [[ "$(ls -dZ /var/home/cosmic/.config/cosmic | awk "{print \$1}")" == *":config_home_t:"* ]]
    test ! -e /var/home/cosmic/.config/cosmic/com.system76.CosmicComp/v1/autotile
    test -f /var/home/cosmic/.config/cosmic-initial-setup-done
    [[ "$(ls -Z /var/home/cosmic/.config/cosmic-initial-setup-done | awk "{print \$1}")" == *":config_home_t:"* ]]
    [[ "$(ls -Z /var/lib/AccountsService/users/cosmic | awk "{print \$1}")" == *":accountsd_var_lib_t:"* ]]
    systemctl is-enabled --quiet tailscaled.service
    systemctl is-active --quiet tailscaled.service
    test -f /var/home/cosmic/.config/autostart/tailscale-systray.desktop
    [[ "$(stat -c "%u:%g" /var/home/cosmic/.config/autostart/tailscale-systray.desktop)" == "1000:1000" ]]
    [[ "$(ls -Z /var/home/cosmic/.config/autostart/tailscale-systray.desktop | awk "{print \$1}")" == *":config_home_t:"* ]]
    [[ "$(tailscale --socket=/run/tailscale/tailscaled.sock debug prefs | python3 -c "import json, sys; print(json.load(sys.stdin).get(\"OperatorUser\", \"\"))")" == "cosmic" ]]
' || {
    echo "ERROR: OEM-created user cosmic failed UID/wheel/timezone/handoff/SELinux/Tailscale checks" >&2
    exit 1
}
sleep 3
ppm_to_png_and_check "${WORK_DIR}/screenshots/03-installed-greeter.ppm" "${WORK_DIR}/screenshots/03-installed-greeter.png" "03-installed-greeter"

echo "Logging into COSMIC desktop as user cosmic via QMP..."
qmp_cmd type_and_enter "cosmic"

session_ok=0
retried=0
for attempt in $(seq 1 30); do
    if ssh_vm 'pgrep -u cosmic -x cosmic-session >/dev/null && pgrep -u cosmic -x cosmic-comp >/dev/null && pgrep -u cosmic -x cosmic-panel >/dev/null && ! pgrep -f "[/]usr/bin/cosmic-initial-setup" >/dev/null'; then
        session_ok=1
        break
    fi
    if [[ "${attempt}" -eq 12 && "${retried}" -eq 0 ]] && ssh_vm 'pgrep -u cosmic-greeter -x cosmic-greeter >/dev/null && ! pgrep -u cosmic >/dev/null'; then
        qmp_cmd type_and_enter "cosmic"
        retried=1
    fi
    sleep 1
done
[[ "${session_ok}" == "1" ]] || {
    echo "ERROR: COSMIC user session did not start cleanly (or cosmic-initial-setup re-launched) after greeter login" >&2
    exit 1
}

for uunit in pipewire.socket pipewire-pulse.socket wireplumber.service; do
    ustate="$(ssh_vm "systemctl --machine=cosmic@.host --user is-active ${uunit}" || true)"
    [[ "${ustate}" == "active" ]] || { echo "ERROR: user unit ${uunit} is '${ustate}'" >&2; exit 1; }
done
sleep 4
ssh_vm '! pgrep -f "[/]usr/bin/cosmic-initial-setup" >/dev/null' || {
    echo "ERROR: cosmic-initial-setup unexpectedly running inside logged-in user session" >&2
    ssh_vm 'pgrep -af "[c]osmic-initial-setup"' >&2 || true
    exit 1
}
ts_tray_ok=0
for _ in $(seq 1 15); do
    if ssh_vm 'pgrep -u cosmic -f "(^|/)[t]ailscale systray( |$)" >/dev/null'; then
        ts_tray_ok=1
        break
    fi
    sleep 1
done
[[ "${ts_tray_ok}" == "1" ]] || {
    echo "ERROR: tailscale systray did not auto-start inside cosmic user session" >&2
    ssh_vm 'ls -la /var/home/cosmic/.config/autostart; journalctl -b --no-pager | grep -i tailscale | tail -n 40' >&2 || true
    exit 1
}
ts_sni_ok=0
for _ in $(seq 1 15); do
    if ssh_vm 'su - cosmic -c "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus busctl --user get-property org.kde.StatusNotifierWatcher /StatusNotifierWatcher org.kde.StatusNotifierWatcher RegisteredStatusNotifierItems" | grep -q "StatusNotifierItem"'; then
        ts_sni_ok=1
        break
    fi
    sleep 1
done
[[ "${ts_sni_ok}" == "1" ]] || {
    echo "ERROR: tailscale systray did not register with org.kde.StatusNotifierWatcher" >&2
    ssh_vm 'journalctl -b --no-pager | grep -iE "tailscale|statusnotifier" | tail -n 40' >&2 || true
    exit 1
}
ppm_to_png_and_check "${WORK_DIR}/screenshots/04-installed-desktop.ppm" "${WORK_DIR}/screenshots/04-installed-desktop.png" "04-installed-desktop"

python3 - "${WORK_DIR}/screenshots/03-installed-greeter.ppm" "${WORK_DIR}/screenshots/04-installed-desktop.ppm" <<'PY'
import sys

def read_ppm(path):
    with open(path, "rb") as f:
        assert f.readline().strip() == b"P6"
        line = f.readline()
        while line.startswith(b"#"):
            line = f.readline()
        w, h = map(int, line.split())
        assert int(f.readline().strip()) == 255
        return w, h, f.read(w * h * 3)

w1, h1, rgb1 = read_ppm(sys.argv[1])
w2, h2, rgb2 = read_ppm(sys.argv[2])
if (w1, h1) != (w2, h2):
    sys.exit(0)
step = max(1, (w1 * h1) // 10000)
diff = sum(1 for i in range(0, w1 * h1, step) if rgb1[i*3:(i+1)*3] != rgb2[i*3:(i+1)*3])
total = len(range(0, w1 * h1, step))
pct = (diff * 100.0) / max(1, total)
print(f"greeter->desktop pixel diff: {diff}/{total} ({pct:.1f}%)")
if pct < 10.0:
    sys.exit("ERROR: installed desktop does not meaningfully differ from greeter")
PY

ssh_vm '
    set -euo pipefail
    [[ "$(systemctl show -p Result --value brew-setup.service)" == "success" ]]
    [[ "$(stat -c "%u:%g" /home/linuxbrew/.linuxbrew/bin/brew)" == "1000:1000" ]]
    [[ "$(ls -dZ /var/home/linuxbrew | awk "{print \$1}")" == *":user_home_dir_t:"* ]]
    su - cosmic -c "bash -lic '\''command -v brew >/dev/null && brew --version'\''"
    su - cosmic -c "ujust --list" >/dev/null
    uupd --version >/dev/null
    fastfetch --version >/dev/null
    su - cosmic -c "fastfetch --pipe" | grep "Gelatinous OS" >/dev/null
    su - cosmic -c "google-chrome-stable --headless --disable-gpu --no-first-run --dump-dom about:blank 2>/dev/null" | grep -i "<html" >/dev/null
    flatpak remotes --system --columns=name | grep -qx flathub
    su - cosmic -c "export XDG_RUNTIME_DIR=/run/user/1000; podman info --format \"rootless={{.Host.Security.Rootless}}\"" | grep -qx "rootless=true"
    ts_status="$(su - cosmic -c "export XDG_RUNTIME_DIR=/run/user/1000; ujust tailscale status")"
    echo "${ts_status}"
    grep -qx "tailscaled.service: enabled=yes, active=yes" <<<"${ts_status}"
    grep -qx "tailscale operator: cosmic" <<<"${ts_status}"
    grep -qx "tailscale systray:  autostart=yes, running=yes" <<<"${ts_status}"
    su - cosmic -c "export XDG_RUNTIME_DIR=/run/user/1000; ujust tailscale systray-off"
    test ! -e /var/home/cosmic/.config/autostart/tailscale-systray.desktop
    systemctl is-active --quiet tailscaled.service
    ! pgrep -u cosmic -f "(^|/)[t]ailscale systray( |$)" >/dev/null
    su - cosmic -c "export XDG_RUNTIME_DIR=/run/user/1000; ujust tailscale systray-on"
    test -f /var/home/cosmic/.config/autostart/tailscale-systray.desktop
    [[ "$(tailscale --socket=/run/tailscale/tailscaled.sock debug prefs | python3 -c "import json, sys; print(json.load(sys.stdin).get(\"OperatorUser\", \"\"))")" == "cosmic" ]]
'
check_no_avc_denials "stage2-post-login"
# Opt-in paired VM test. Both local images need sshd and the same MOK.
if [[ -n "${SWITCH_IMAGE:-}" ]]; then
    [[ "$SECURE_BOOT" == 1 && "$UNENCRYPTED" == 0 && -n "${MOK_CERT:-}" ]] || {
        echo "SWITCH_IMAGE requires Secure Boot, encrypted install and MOK_CERT" >&2
        exit 1
    }
    expected=$(podman image inspect --format '{{ index .Config.Labels "io.gelatinous.flavor" }}' "$SWITCH_IMAGE")
    [[ "$expected" != "$FLAVOR" && "$expected" =~ ^(work|gaming|gaming-nvidia)$ ]]
    pcr=$(ssh_vm 'cat /sys/class/tpm/tpm0/pcr-sha256/7')
    [[ "$pcr" =~ ^[[:xdigit:]]{64}$ ]]
    for phase in switch rollback; do
        if [[ "$phase" == switch ]]; then
            podman save --format oci-archive "$SWITCH_IMAGE" | \
                ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
                    -o UserKnownHostsFile=/dev/null -p "$SSH_PORT" root@127.0.0.1 \
                    'cat > /var/tmp/switch.oci'
            ssh_vm 'bootc switch --transport oci-archive /var/tmp/switch.oci'
        else
            expected="$FLAVOR"
            ssh_vm 'bootc rollback'
        fi
        poweroff_vm
        stop_swtpm
        start_swtpm
        launch_qemu installed 1 "$WORK_DIR/$phase.log"
        wait_for_ssh 120 "$WORK_DIR/$phase.log"
        check_system_clean "$phase"
        [[ "$(ssh_vm 'cat /sys/class/tpm/tpm0/pcr-sha256/7')" == "$pcr" ]]
        ssh_vm 'grep -q "\[integrity\]" /sys/kernel/security/lockdown && grep -q "rd.luks.uuid=" /proc/cmdline'
        case "$expected" in
            work) ssh_vm '! uname -r | grep -q ogc' ;;
            gaming) ssh_vm 'uname -r | grep -q ogc && test ! -e /usr/bin/nvidia-smi' ;;
            gaming-nvidia) ssh_vm 'uname -r | grep -q ogc && test -e /usr/bin/nvidia-smi' ;;
        esac
        echo "Verified unattended $phase to $expected with unchanged PCR 7"
    done
    ssh_vm 'rm -f /var/tmp/switch.oci'
fi

echo "Powering off Stage 2 installed VM..."
poweroff_vm
stop_swtpm

if [[ "${UNENCRYPTED}" == "0" ]]; then
    echo "========================================================================"
    echo "Stage 3: TPM-less boot (Plymouth LUKS prompt -> recovery-key unlock -> greeter)"
    echo "========================================================================"
    launch_qemu installed 0 "${WORK_DIR}/stage3-recovery-serial.log"

    prompt_ready=0
    for _ in $(seq 1 45); do
        if ! kill -0 "${VM_PID}" 2>/dev/null; then
            echo "ERROR: QEMU exited unexpectedly waiting for Plymouth LUKS prompt" >&2
            tail -n 80 "${WORK_DIR}/stage3-recovery-serial.log" >&2 || true
            exit 1
        fi
        if grep -q "Booting " "${WORK_DIR}/stage3-recovery-serial.log" 2>/dev/null \
            && [[ -S "${QMP_SOCK}" ]] \
            && qmp_cmd screendump "${WORK_DIR}/screenshots/05-recovery-plymouth-prompt.ppm" >/dev/null 2>&1; then
            if python3 - "${WORK_DIR}/screenshots/05-recovery-plymouth-prompt.ppm" <<'PY' 2>/dev/null
import sys
with open(sys.argv[1], "rb") as f:
    if f.readline().strip() != b"P6":
        sys.exit(1)
    line = f.readline()
    while line.startswith(b"#"):
        line = f.readline()
    w, h = map(int, line.split())
    if int(f.readline().strip()) != 255:
        sys.exit(1)
    rgb = f.read(w * h * 3)
if len(rgb) != w * h * 3:
    sys.exit(1)
step = max(1, (w * h) // 5000)
pixels = set()
nonblack = 0
for i in range(0, w * h, step):
    p = rgb[i*3:(i+1)*3]
    pixels.add(p)
    if p != b"\x00\x00\x00":
        nonblack += 1
sys.exit(0 if (nonblack >= 40 and len(pixels) >= 20) else 1)
PY
            then
                prompt_ready=1
                break
            fi
        fi
        sleep 2
    done
    [[ "${prompt_ready}" == "1" ]] || {
        echo "ERROR: timed out waiting for Plymouth LUKS prompt framebuffer" >&2
        tail -n 80 "${WORK_DIR}/stage3-recovery-serial.log" >&2 || true
        exit 1
    }
    if ssh_vm true 2>/dev/null; then
        echo "ERROR: VM unexpectedly booted without TPM or recovery key!" >&2
        exit 1
    fi
    sleep 6
    ppm_to_png_and_check "${WORK_DIR}/screenshots/05-recovery-plymouth-prompt.ppm" "${WORK_DIR}/screenshots/05-recovery-plymouth-prompt.png" "05-recovery-plymouth-prompt" 80 20

    echo "Entering recovery key via QMP..."
    qmp_cmd type_and_enter "${RECOVERY_KEY}"
    recovery_ssh_up=0
    for _ in $(seq 1 12); do
        if ! kill -0 "${VM_PID}" 2>/dev/null; then
            echo "ERROR: QEMU exited unexpectedly after recovery key entry" >&2
            tail -n 80 "${WORK_DIR}/stage3-recovery-serial.log" >&2 || true
            exit 1
        fi
        if ssh_vm true 2>/dev/null; then
            recovery_ssh_up=1
            break
        fi
        sleep 2
    done
    if [[ "${recovery_ssh_up}" != "1" ]] && kill -0 "${VM_PID}" 2>/dev/null; then
        echo "Note: SSH not up 24s after first recovery-key entry; retrying recovery key via QMP once..."
        qmp_cmd type_and_enter "${RECOVERY_KEY}"
    fi
    wait_for_ssh 90 "${WORK_DIR}/stage3-recovery-serial.log"
    check_system_clean "stage3-recovery-boot"

    for _ in $(seq 1 25); do
        if ssh_vm 'pgrep -u cosmic-greeter -x cosmic-greeter >/dev/null && ! pgrep -f "[/]usr/bin/cosmic-initial-setup" >/dev/null'; then
            break
        fi
        sleep 1
    done
    ssh_vm 'pgrep -u cosmic-greeter -x cosmic-greeter >/dev/null && ! pgrep -f "[/]usr/bin/cosmic-initial-setup" >/dev/null' || {
        echo "ERROR: expected cosmic-greeter (and NOT cosmic-initial-setup) on Stage 3 boot" >&2
        exit 1
    }
    ssh_vm '[[ "$(tailscale --socket=/run/tailscale/tailscaled.sock debug prefs | python3 -c "import json, sys; print(json.load(sys.stdin).get(\"OperatorUser\", \"\"))")" == "cosmic" ]]' || {
        echo "ERROR: pre-login Tailscale operator did not persist across reboot into Stage 3" >&2
        ssh_vm 'systemctl status gelatinous-tailscale-operator.service --no-pager; ls -la /var/lib/tailscale; tailscale --socket=/run/tailscale/tailscaled.sock debug prefs' >&2 || true
        exit 1
    }
    echo "Powering off Stage 3 recovery VM..."
    poweroff_vm
fi

echo "ADR-0001 Installer E2E verification PASSED (${RUN_TAG})."
