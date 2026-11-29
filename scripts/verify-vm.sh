#!/usr/bin/env bash
set -euo pipefail

DISK="${1:-${DISK:-output/bootable.raw}}"
OUT_DIR="$(dirname "$(realpath "${DISK}")")"
SSH_KEY="${OUT_DIR}/vm-ssh-key"
QMP_SOCK="${OUT_DIR}/qmp.sock"
SERIAL_LOG="${OUT_DIR}/vm-serial.log"

if [[ ! -f "${DISK}" ]]; then
    echo "ERROR: ${DISK} not found; run scripts/build-disk.sh first" >&2
    exit 1
fi
if [[ ! -f "${SSH_KEY}" ]]; then
    echo "ERROR: ${SSH_KEY} not found" >&2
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

cleanup() {
    set +e
    if [[ -n "${VM_PID}" ]] && kill -0 "${VM_PID}" 2>/dev/null; then
        kill "${VM_PID}" 2>/dev/null || true
        wait "${VM_PID}" 2>/dev/null || true
    fi
    rm -f "${QMP_SOCK}"
}
trap cleanup EXIT INT TERM

rm -f "${SERIAL_LOG}" "${QMP_SOCK}" \
    "${OUT_DIR}/greeter.ppm" "${OUT_DIR}/greeter.png" \
    "${OUT_DIR}/greeter-user.ppm" "${OUT_DIR}/greeter-user.png" \
    "${OUT_DIR}/desktop.ppm" "${OUT_DIR}/desktop.png"

HEADLESS=1 SNAPSHOT=1 SSH_PORT="${SSH_PORT}" VNC_PORT="${VNC_PORT}" \
    QMP_SOCK="${QMP_SOCK}" SERIAL_LOG="${SERIAL_LOG}" \
    "$(dirname "$0")/boot-vm.sh" "${DISK}" &
VM_PID=$!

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
for i in $(seq 1 90); do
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

greeting = recv()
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
PY
}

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

# Build PNG using stdlib zlib + struct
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

# Sample pixels to detect black/blank display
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

echo "=== 1. Waiting for systemd boot completion ==="
sys_state="$(ssh_vm 'systemctl is-system-running --wait 2>/dev/null || systemctl is-system-running || true')"
echo "System state: ${sys_state}"
failed_units="$(ssh_vm 'systemctl --failed --no-legend')"
if [[ -n "${failed_units}" ]]; then
    echo "ERROR: failed systemd units:" >&2
    echo "${failed_units}" >&2
    exit 1
fi
if [[ "${sys_state}" != "running" ]]; then
    echo "ERROR: expected systemd state 'running', got '${sys_state}'" >&2
    exit 1
fi

echo "=== 2. Checking SELinux & bootc status ==="
selinux_mode="$(ssh_vm 'getenforce')"
echo "SELinux mode: ${selinux_mode}"
[[ "${selinux_mode}" == "Enforcing" ]] || { echo "ERROR: SELinux is not Enforcing" >&2; exit 1; }
ssh_vm 'bootc status'

echo "=== 3. Checking cosmic-greeter & greetd ==="
for unit in cosmic-greeter.service cosmic-greeter-daemon.service accounts-daemon.service power-profiles-daemon.service systemd-resolved.service NetworkManager.service; do
    active="$(ssh_vm "systemctl is-active ${unit}")"
    echo "  ${unit}: ${active}"
    [[ "${active}" == "active" ]] || { echo "ERROR: ${unit} not active" >&2; exit 1; }
done

for _ in $(seq 1 15); do
    if ssh_vm 'pgrep -x greetd >/dev/null && pgrep -x cosmic-comp >/dev/null && pgrep -x cosmic-greeter >/dev/null'; then
        break
    fi
    sleep 1
done
ssh_vm 'pgrep -af "greetd|cosmic-comp|cosmic-greeter"'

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
ssh_vm 'pgrep -au cosmic "cosmic-|xdg-desktop-portal|pipewire|wireplumber"'
echo "Checking PipeWire/WirePlumber user units for cosmic:"
for uunit in pipewire.socket pipewire-pulse.socket wireplumber.service; do
    ustate="$(ssh_vm "systemctl --machine=cosmic@.host --user is-active ${uunit}")"
    echo "  user unit ${uunit}: ${ustate}"
    [[ "${ustate}" == "active" ]] || { echo "ERROR: user unit ${uunit} is '${ustate}'" >&2; exit 1; }
done
sleep 4
ppm_to_png_and_check "${OUT_DIR}/desktop.ppm" "${OUT_DIR}/desktop.png" "cosmic-desktop"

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
post_failed="$(ssh_vm 'systemctl --failed --no-legend')"
if [[ -n "${post_failed}" ]]; then
    echo "ERROR: failed units after login:" >&2
    echo "${post_failed}" >&2
    exit 1
fi

echo "Powering off VM..."
ssh_vm 'nohup poweroff >/dev/null 2>&1 &' || true
wait "${VM_PID}" 2>/dev/null || true
VM_PID=""
echo "VM verification PASSED."
