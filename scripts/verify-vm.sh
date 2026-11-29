#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GREETER_ONLY="${GREETER_ONLY:-0}"
DISK=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --greeter-only)
            GREETER_ONLY=1
            shift
            ;;
        *)
            DISK="$1"
            shift
            ;;
    esac
done

DISK="${DISK:-${REPO_ROOT}/output/bootable.raw}"
if [[ ! -f "${DISK}" ]]; then
    echo "ERROR: ${DISK} not found; run scripts/build-disk.sh first" >&2
    exit 1
fi

OUT_DIR="$(dirname "$(realpath "${DISK}")")"
SSH_KEY="${OUT_DIR}/vm-ssh-key"
QMP_SOCK="${OUT_DIR}/qmp.sock"
SERIAL_LOG="${OUT_DIR}/vm-serial.log"
OVMF_VARS_TMP="$(mktemp -p /var/tmp gelatinous-verify-ovmf.XXXXXX.fd)"

if [[ "${GREETER_ONLY}" != "1" && ! -f "${SSH_KEY}" ]]; then
    echo "ERROR: ${SSH_KEY} not found (use GREETER_ONLY=1 for no-SSH smoke check)" >&2
    rm -f "${OVMF_VARS_TMP}"
    exit 1
fi

find_free_port() {
    local port="$1"
    while ss -H -tln "sport = :${port}" 2>/dev/null | grep -q .; do
        port=$((port + 1))
    done
    echo "${port}"
}

SSH_PORT="$(find_free_port 2222)"
VNC_PORT="$(find_free_port 5900)"
VM_PID=""

qmp_cmd() {
    python3 - "${QMP_SOCK}" "$@" <<'PY'
import json, socket, sys

sock_path = sys.argv[1]
action = sys.argv[2]

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(10)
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

if action == "screendump":
    run("screendump", {"filename": sys.argv[3]})
elif action == "type_and_enter":
    text = sys.argv[3]
    for ch in text:
        run("send-key", {"keys": [{"type": "qcode", "data": ch}]})
    run("send-key", {"keys": [{"type": "qcode", "data": "ret"}]})
elif action == "key":
    run("send-key", {"keys": [{"type": "qcode", "data": sys.argv[3]}]})
elif action == "quit":
    run("quit")
PY
}

cleanup() {
    set +e
    if [[ -n "${VM_PID}" ]] && kill -0 "${VM_PID}" 2>/dev/null; then
        if [[ -S "${QMP_SOCK}" ]]; then
            qmp_cmd quit >/dev/null 2>&1 || true
        fi
        for _ in $(seq 1 10); do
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
    rm -f "${QMP_SOCK}" "${OVMF_VARS_TMP}"
}
trap cleanup EXIT INT TERM

rm -f "${SERIAL_LOG}" "${QMP_SOCK}" \
    "${OUT_DIR}/greeter.ppm" "${OUT_DIR}/greeter.png" \
    "${OUT_DIR}/greeter-user.ppm" "${OUT_DIR}/greeter-user.png" \
    "${OUT_DIR}/desktop.ppm" "${OUT_DIR}/desktop.png"

# boot-vm.sh execs QEMU when OVMF_VARS_PATH is supplied, so VM_PID tracks QEMU directly.
HEADLESS=1 SNAPSHOT=1 SSH_PORT="${SSH_PORT}" VNC_PORT="${VNC_PORT}" \
    QMP_SOCK="${QMP_SOCK}" SERIAL_LOG="${SERIAL_LOG}" OVMF_VARS_PATH="${OVMF_VARS_TMP}" \
    "${REPO_ROOT}/scripts/boot-vm.sh" "${DISK}" &
VM_PID=$!

ppm_to_png_and_check() {
    local ppm="$1" png="$2" label="$3"
    qmp_cmd screendump "${ppm}"
    python3 - "${ppm}" "${png}" "${label}" <<'PY'
import struct, sys, zlib

ppm_path, png_path, label = sys.argv[1:4]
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
if nonblack == 0 or len(pixels) < 5:
    sys.exit(f"ERROR: {label} screen appears blank/black")
PY
}

if [[ "${GREETER_ONLY}" == "1" ]]; then
    echo "Running greeter-only smoke check on ${DISK}..."
    ready=0
    for _ in $(seq 1 60); do
        if ! kill -0 "${VM_PID}" 2>/dev/null; then
            echo "ERROR: QEMU exited unexpectedly" >&2
            tail -n 60 "${SERIAL_LOG}" >&2 || true
            exit 1
        fi
        if [[ -S "${QMP_SOCK}" ]]; then
            if qmp_cmd screendump "${OUT_DIR}/greeter.ppm" >/dev/null 2>&1; then
                if python3 - "${OUT_DIR}/greeter.ppm" <<'PY' 2>/dev/null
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
total = 0
for i in range(0, w * h, step):
    p = rgb[i * 3:(i + 1) * 3]
    pixels.add(p)
    if p != b"\x00\x00\x00":
        nonblack += 1
    total += 1
sys.exit(0 if (nonblack * 10 >= total * 9 and len(pixels) >= 500) else 1)
PY
                then
                    ready=1
                    break
                fi
            fi
        fi
        sleep 2
    done
    if [[ "${ready}" != "1" ]]; then
        echo "ERROR: timed out waiting for graphical cosmic-greeter framebuffer" >&2
        tail -n 80 "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
    if [[ -f "${SERIAL_LOG}" ]] && grep -qaE "\[FAILED\]|avc:\s+denied" "${SERIAL_LOG}"; then
        echo "ERROR: failures or AVC denials found in serial log:" >&2
        grep -aE "\[FAILED\]|avc:\s+denied" "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
    sleep 2
    ppm_to_png_and_check "${OUT_DIR}/greeter.ppm" "${OUT_DIR}/greeter.png" "greeter"
    qmp_cmd quit
    wait "${VM_PID}" 2>/dev/null || true
    VM_PID=""
    echo "Greeter-only VM smoke verification PASSED."
    exit 0
fi

ssh_vm() {
    ssh -n -i "${SSH_KEY}" \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        -o ConnectTimeout=5 \
        -p "${SSH_PORT}" root@127.0.0.1 "$@"
}

echo "Waiting for VM SSH on 127.0.0.1:${SSH_PORT}..."
ssh_ready=0
for _ in $(seq 1 90); do
    if ! kill -0 "${VM_PID}" 2>/dev/null; then
        echo "ERROR: QEMU exited unexpectedly" >&2
        tail -n 60 "${SERIAL_LOG}" >&2 || true
        exit 1
    fi
    if ssh_vm true 2>/dev/null; then
        ssh_ready=1
        break
    fi
    sleep 2
done
if [[ "${ssh_ready}" != "1" ]]; then
    echo "ERROR: timed out waiting for SSH" >&2
    tail -n 80 "${SERIAL_LOG}" >&2 || true
    exit 1
fi
echo "SSH connected."

echo "=== 1. Waiting for systemd boot completion ==="
sys_state="$(ssh_vm 'systemctl is-system-running --wait 2>/dev/null || systemctl is-system-running || true')"
echo "System state: ${sys_state}"
failed_units="$(ssh_vm 'systemctl --failed --no-legend' || true)"
if [[ -n "${failed_units}" ]]; then
    echo "ERROR: failed systemd units:" >&2
    echo "${failed_units}" >&2
    exit 1
fi
if [[ "${sys_state}" != "running" ]]; then
    echo "ERROR: expected systemd state 'running', got '${sys_state}'" >&2
    exit 1
fi

echo "=== 2. Checking SELinux, bootc status, and kargs ==="
selinux_mode="$(ssh_vm 'getenforce')"
echo "SELinux mode: ${selinux_mode}"
[[ "${selinux_mode}" == "Enforcing" ]] || { echo "ERROR: SELinux is not Enforcing" >&2; exit 1; }
ssh_vm 'bootc status'

echo "=== 3. Checking cosmic-greeter, greetd, and resolved ==="
for unit in cosmic-greeter.service cosmic-greeter-daemon.service accounts-daemon.service power-profiles-daemon.service systemd-resolved.service NetworkManager.service; do
    active="$(ssh_vm "systemctl is-active ${unit}" || true)"
    echo "  ${unit}: ${active}"
    [[ "${active}" == "active" ]] || { echo "ERROR: ${unit} not active (got '${active}')" >&2; exit 1; }
done
ssh_vm 'resolvectl status >/dev/null' || { echo "ERROR: resolvectl status failed" >&2; exit 1; }

for _ in $(seq 1 15); do
    if ssh_vm 'pgrep -x greetd >/dev/null && pgrep -x cosmic-comp >/dev/null && pgrep -x cosmic-greeter >/dev/null'; then
        break
    fi
    sleep 1
done
ssh_vm 'pgrep -af "greetd|cosmic-comp|cosmic-greeter"' || { echo "ERROR: expected greeter processes missing" >&2; exit 1; }

echo "=== 4. Checking SELinux AVC denials at boot ==="
avcs="$(ssh_vm 'journalctl -b --no-pager | grep -E "avc:\s+denied" || true')"
if [[ -n "${avcs}" ]]; then
    echo "ERROR: AVC denials observed at boot:" >&2
    echo "${avcs}" >&2
    exit 1
fi
if ssh_vm 'command -v ausearch >/dev/null 2>&1'; then
    audit_avcs="$(ssh_vm 'ausearch --input-logs -m avc,user_avc -ts boot 2>&1 || true')"
    if grep -qE "avc:\s*denied" <<<"${audit_avcs}"; then
        echo "ERROR: audit AVC denials observed at boot:" >&2
        echo "${audit_avcs}" >&2
        exit 1
    fi
fi

sleep 3
ppm_to_png_and_check "${OUT_DIR}/greeter.ppm" "${OUT_DIR}/greeter.png" "greeter"

echo "=== 5. Creating test user & testing COSMIC session login ==="
ssh_vm 'useradd -m -G wheel cosmic && echo "cosmic:cosmic" | chpasswd && ls -ldZ /var/home /var/home/cosmic'
home_ctx="$(ssh_vm 'ls -dZ /var/home /var/home/cosmic')"
echo "${home_ctx}"
grep -q ':home_root_t:' <<<"${home_ctx}" || { echo "ERROR: /var/home missing home_root_t" >&2; exit 1; }
grep -q ':user_home_dir_t:' <<<"${home_ctx}" || { echo "ERROR: /var/home/cosmic missing user_home_dir_t" >&2; exit 1; }

ssh_vm 'systemctl restart cosmic-greeter.service'
for _ in $(seq 1 20); do
    if ssh_vm 'pgrep -x cosmic-greeter >/dev/null'; then
        break
    fi
    sleep 1
done
sleep 4
ppm_to_png_and_check "${OUT_DIR}/greeter-user.ppm" "${OUT_DIR}/greeter-user.png" "greeter-with-user"

echo "Sending login password for user cosmic via QMP..."
qmp_cmd type_and_enter "cosmic"

session_ok=0
for _ in $(seq 1 30); do
    if ssh_vm 'pgrep -u cosmic -x cosmic-session >/dev/null && pgrep -u cosmic -x cosmic-comp >/dev/null && pgrep -u cosmic -x cosmic-panel >/dev/null'; then
        session_ok=1
        break
    fi
    sleep 1
done
if [[ "${session_ok}" != "1" ]]; then
    echo "ERROR: COSMIC user session did not start after login" >&2
    ssh_vm 'ps -ef | grep -E "cosmic|greetd" || true' >&2
    ssh_vm 'journalctl -b -n 80 --no-pager' >&2
    exit 1
fi

echo "COSMIC desktop processes running for user cosmic:"
ssh_vm 'pgrep -au cosmic "cosmic-|xdg-desktop-portal|pipewire|wireplumber"' || { echo "ERROR: expected COSMIC user processes missing" >&2; exit 1; }
echo "Checking PipeWire/WirePlumber user units for cosmic:"
for uunit in pipewire.socket pipewire-pulse.socket wireplumber.service; do
    ustate="$(ssh_vm "systemctl --machine=cosmic@.host --user is-active ${uunit}" || true)"
    echo "  user unit ${uunit}: ${ustate}"
    [[ "${ustate}" == "active" ]] || { echo "ERROR: user unit ${uunit} is '${ustate}'" >&2; exit 1; }
done
sleep 4
ppm_to_png_and_check "${OUT_DIR}/desktop.ppm" "${OUT_DIR}/desktop.png" "cosmic-desktop"

# Verify desktop framebuffer visually transitioned away from the greeter screen.
python3 - "${OUT_DIR}/greeter-user.ppm" "${OUT_DIR}/desktop.ppm" <<'PY'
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
diff = 0
total = 0
for i in range(0, w1 * h1, step):
    if rgb1[i * 3:(i + 1) * 3] != rgb2[i * 3:(i + 1) * 3]:
        diff += 1
    total += 1
pct = (diff * 100.0) / max(1, total)
print(f"greeter->desktop pixel diff: {diff}/{total} ({pct:.1f}%)")
if pct < 10.0:
    sys.exit("ERROR: desktop screenshot does not meaningfully differ from greeter screenshot")
PY

echo "=== 6. Checking post-login SELinux AVC denials & failed units ==="
post_avcs="$(ssh_vm 'journalctl -b --no-pager | grep -E "avc:\s+denied" || true')"
if [[ -n "${post_avcs}" ]]; then
    echo "ERROR: AVC denials after login:" >&2
    echo "${post_avcs}" >&2
    exit 1
fi
if ssh_vm 'command -v ausearch >/dev/null 2>&1'; then
    post_audit_avcs="$(ssh_vm 'ausearch --input-logs -m avc,user_avc -ts boot 2>&1 || true')"
    if grep -qE "avc:\s*denied" <<<"${post_audit_avcs}"; then
        echo "ERROR: audit AVC denials after login:" >&2
        echo "${post_audit_avcs}" >&2
        exit 1
    fi
fi
post_failed="$(ssh_vm 'systemctl --failed --no-legend' || true)"
if [[ -n "${post_failed}" ]]; then
    echo "ERROR: failed units after login:" >&2
    echo "${post_failed}" >&2
    exit 1
fi

echo "Powering off VM..."
ssh_vm 'nohup poweroff >/dev/null 2>&1 </dev/null &' || true
wait "${VM_PID}" 2>/dev/null || true
VM_PID=""
echo "VM verification PASSED."
