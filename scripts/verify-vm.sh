#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GREETER_ONLY="${GREETER_ONLY:-0}"
FLAVOR="${FLAVOR:-}"
SECURE_BOOT="${SECURE_BOOT:-0}"
DISK=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --greeter-only)
            GREETER_ONLY=1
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
        *)
            DISK="$1"
            shift
            ;;
    esac
done

if [[ -n "${FLAVOR}" ]]; then
    case "${FLAVOR}" in
        work|gaming|gaming-nvidia) ;;
        *)
            echo "ERROR: unknown flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
            exit 1
            ;;
    esac
    if [[ "${SECURE_BOOT}" == "1" && "${FLAVOR}" != "work" && -z "${MOK_CERT:-}" ]]; then
        echo "ERROR: SECURE_BOOT=1 requires MOK_CERT for gaming (got '${FLAVOR}'; OGC/NVIDIA kernels require MOK enrollment)" >&2
        exit 1
    fi
fi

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
    "${OUT_DIR}/initial-setup.ppm" "${OUT_DIR}/initial-setup.png" \
    "${OUT_DIR}/greeter.ppm" "${OUT_DIR}/greeter.png" \
    "${OUT_DIR}/greeter-user.ppm" "${OUT_DIR}/greeter-user.png" \
    "${OUT_DIR}/desktop.ppm" "${OUT_DIR}/desktop.png" \
    "${OUT_DIR}/login-failed.ppm" "${OUT_DIR}/login-failed.png"

# boot-vm.sh execs QEMU when OVMF_VARS_PATH is supplied, so VM_PID tracks QEMU directly.
HEADLESS=1 SNAPSHOT=1 SECURE_BOOT="${SECURE_BOOT}" SSH_PORT="${SSH_PORT}" VNC_PORT="${VNC_PORT}" \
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

# Optional snapshot-only test. Both images must enable SSH for VM diagnostics.
if [[ -n "${UPDATE_IMAGE:-}" ]]; then
    echo "Testing staged deployment of ${UPDATE_IMAGE}..."
    old_boot=$(ssh_vm 'cat /proc/sys/kernel/random/boot_id')
    old_digest=$(ssh_vm 'bootc status --json | jq -er .status.booted.image.imageDigest')
    podman save --format oci-archive "$UPDATE_IMAGE" | \
        ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -p "$SSH_PORT" root@127.0.0.1 \
            'cat > /var/tmp/update.oci'
    ssh_vm 'bootc switch --transport oci-archive /var/tmp/update.oci'
    staged=$(ssh_vm 'bootc status --json | jq -er .status.staged.image.imageDigest')
    echo "Staged $staged over $old_digest"
    [[ "$staged" != "$old_digest" ]]
    ssh_vm 'systemctl is-active bootc-finalize-staged.service && systemctl show bootc-finalize-staged.service -p After --value | grep -w tmp.mount'
    ssh_vm 'systemctl reboot --no-block' || true
    for _ in $(seq 1 120); do
        new_boot=$(ssh_vm 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
        if [[ -n "$new_boot" && "$new_boot" != "$old_boot" ]]; then
            break
        fi
        sleep 2
    done
    [[ -n "$new_boot" && "$new_boot" != "$old_boot" ]]
    [[ "$(ssh_vm 'bootc status --json | jq -er .status.booted.image.imageDigest')" == "$staged" ]]
    ssh_vm 'journalctl -b -1 -u bootc-finalize-staged.service -u tmp.mount -o cat' | \
        awk '{ print }
             /bootc-finalize-staged.service: Deactivated successfully/ { done_ok=1 }
             /Unmounting tmp.mount/ { ordered=done_ok }
             END { exit !ordered }'
    echo "Booted staged digest $staged"
fi

echo "=== 1. Waiting for systemd boot completion ==="
sys_state="$(ssh_vm 'systemctl is-system-running --wait 2>/dev/null || systemctl is-system-running || true')"
echo "System state: ${sys_state}"
ssh_vm "ujust backlight-info"
ssh_vm "echo $(base64 -w0 "$REPO_ROOT/tests/backlight/vm_leds.py") | base64 -d | python3 -"
ssh_vm 'test -z "$(systemctl list-units --state=running --no-legend "gelatinous-via-backlight@*.service")"'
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

echo "=== 2. Checking SELinux, btrfs composefs, bootc status, and kernel ==="
selinux_mode="$(ssh_vm 'getenforce')"
echo "SELinux mode: ${selinux_mode}"
[[ "${selinux_mode}" == "Enforcing" ]] || { echo "ERROR: SELinux is not Enforcing" >&2; exit 1; }
sysroot_fs="$(ssh_vm 'findmnt -nvo FSTYPE /sysroot')"
echo "/sysroot filesystem: ${sysroot_fs}"
[[ "${sysroot_fs}" == "btrfs" ]] || { echo "ERROR: expected /sysroot to be btrfs, got '${sysroot_fs}'" >&2; exit 1; }
kver="$(ssh_vm 'uname -r')"
echo "Kernel release: ${kver}"
if [[ "$(printf '7.3.6\n%s\n' "${kver%%-*}" | sort -V | head -n1)" != "7.3.6" ]]; then
    echo "ERROR: kernel ${kver} is older than 7.3.6 (btrfs fs-verity fix required)" >&2
    exit 1
fi
fsverity_errs="$(ssh_vm 'journalctl -b --no-pager | grep -iE "FILE CORRUPTED|fs-verity.*error|fsverity.*error" || true')"
if [[ -n "${fsverity_errs}" ]]; then
    echo "ERROR: btrfs fs-verity corruption errors observed in journal:" >&2
    echo "${fsverity_errs}" >&2
    exit 1
fi
ssh_vm 'bootc status'

echo "=== 3. Checking cosmic-greeter, resolved, avahi, printing, zram, oomd, firewalld, uupd, brew, flatpak, and firmware ==="
for unit in cosmic-greeter.service cosmic-greeter-daemon.service accounts-daemon.service power-profiles-daemon.service systemd-resolved.service NetworkManager.service avahi-daemon.service cups.socket cups-browsed.service pcscd.socket systemd-oomd.service fwupd-refresh.timer firewalld.service uupd.timer lvm2-monitor.service lvm2-lvmpolld.socket dm-event.socket logrotate.timer machines.target systemd-machined.socket systemd-mountfsd.socket systemd-nsresourced.socket; do
    active="$(ssh_vm "systemctl is-active ${unit}" || true)"
    echo "  ${unit}: ${active}"
    # cups-browsed exits successfully when the distro disables all discovery.
    # Still require evidence that it actually ran, and keep cups.socket mandatory.
    if [[ "$unit" == cups-browsed.service && "$active" == inactive ]]; then
        ssh_vm '
            set -e
            grep -Eiq "^BrowseRemoteProtocols[[:space:]]+none[[:space:]]*$" /etc/cups/cups-browsed.conf
            if grep -Eiq "^[[:space:]]*(BrowsePoll|BrowseLocalProtocols)[[:space:]]" /etc/cups/cups-browsed.conf; then exit 1; fi
            test "$(systemctl show cups-browsed -p ExecMainStartTimestampMonotonic --value)" -gt 0
            test "$(systemctl show cups-browsed -p Result --value)" = success
            test "$(systemctl show cups-browsed -p ExecMainStatus --value)" = 0
        '
        continue
    fi
    [[ "${active}" == "active" ]] || { echo "ERROR: ${unit} not active (got '${active}')" >&2; exit 1; }
done
vm_hostname="$(ssh_vm 'uname -n')"
echo "VM hostname: ${vm_hostname}"
[[ "${vm_hostname}" == "gelatinous" ]] || { echo "ERROR: expected hostname 'gelatinous', got '${vm_hostname}'" >&2; exit 1; }
[[ "$(ssh_vm 'hostname')" == "gelatinous" ]] || { echo "ERROR: hostname CLI did not return 'gelatinous'" >&2; exit 1; }
avahi_conflicts="$(ssh_vm 'journalctl -b -u avahi-daemon --no-pager | grep -i "Host name conflict" || true')"
if [[ -n "${avahi_conflicts}" ]]; then
    echo "ERROR: Avahi hostname conflict observed:" >&2
    echo "${avahi_conflicts}" >&2
    exit 1
fi
ssh_vm 'swapon --show --noheadings | grep -q "/dev/zram0"' || {
    echo "ERROR: /dev/zram0 swap device is not active" >&2
    ssh_vm 'swapon --show' >&2 || true
    exit 1
}
ssh_vm 'resolvectl mdns | grep -qx "Global: resolve"' || {
    echo "ERROR: expected systemd-resolved Global mDNS mode 'resolve'" >&2
    ssh_vm 'resolvectl mdns' >&2 || true
    exit 1
}
ssh_vm 'resolvectl status >/dev/null' || { echo "ERROR: resolvectl status failed" >&2; exit 1; }

expected_uupd_ver="${UUPD_VERSION:-$(sed -nE 's/^ARG UUPD_VERSION=v?(.+)$/\1/p' "${REPO_ROOT}/Containerfile" | head -n1)}"
[[ -n "${expected_uupd_ver}" ]] || { echo "ERROR: could not determine UUPD_VERSION from Containerfile" >&2; exit 1; }
expected_uupd_ver="${expected_uupd_ver#v}"
uupd_ver="$(ssh_vm 'uupd --version')"
echo "uupd: ${uupd_ver}"
[[ "${uupd_ver}" == "uupd version ${expected_uupd_ver}" ]] || { echo "ERROR: unexpected uupd version '${uupd_ver}', expected 'uupd version ${expected_uupd_ver}'" >&2; exit 1; }
bootc_timer_state="$(ssh_vm 'systemctl is-enabled bootc-fetch-apply-updates.timer 2>/dev/null || true')"
[[ "${bootc_timer_state}" == "masked" ]] || { echo "ERROR: expected bootc-fetch-apply-updates.timer to be masked, got '${bootc_timer_state}'" >&2; exit 1; }
for disabled_unit in brew-update.timer brew-upgrade.timer flatpak-add-fedora-repos.service; do
    en_state="$(ssh_vm "systemctl is-enabled ${disabled_unit} 2>/dev/null || true")"
    act_state="$(ssh_vm "systemctl is-active ${disabled_unit} 2>/dev/null || true")"
    if [[ "${en_state}" == "enabled" || "${act_state}" == "active" ]]; then
        echo "ERROR: ${disabled_unit} should be disabled/inactive (enabled='${en_state}', active='${act_state}')" >&2
        exit 1
    fi
done

brew_result="$(ssh_vm 'systemctl show -p Result --value brew-setup.service')"
echo "brew-setup.service result: ${brew_result}"
[[ "${brew_result}" == "success" ]] || { echo "ERROR: brew-setup.service did not succeed (got '${brew_result}')" >&2; exit 1; }
brew_owner="$(ssh_vm 'stat -c "%u:%g" /home/linuxbrew/.linuxbrew/bin/brew')"
[[ "${brew_owner}" == "1000:1000" ]] || { echo "ERROR: unexpected brew owner '${brew_owner}', expected 1000:1000" >&2; exit 1; }
brew_dir_ctx="$(ssh_vm 'ls -dZ /var/home/linuxbrew')"
brew_bin_ctx="$(ssh_vm 'ls -dZ /var/home/linuxbrew/.linuxbrew/Homebrew/bin/brew')"
echo "${brew_dir_ctx}"
echo "${brew_bin_ctx}"
grep -q ':user_home_dir_t:' <<<"${brew_dir_ctx}" || { echo "ERROR: /var/home/linuxbrew missing user_home_dir_t" >&2; exit 1; }
grep -q ':user_home_t:' <<<"${brew_bin_ctx}" || { echo "ERROR: /var/home/linuxbrew/.linuxbrew/Homebrew/bin/brew missing user_home_t" >&2; exit 1; }

flatpak_remotes="$(ssh_vm 'flatpak remotes --system --columns=name')"
echo "Flatpak system remotes: ${flatpak_remotes}"
grep -qx 'flathub' <<<"${flatpak_remotes}" || { echo "ERROR: flathub remote missing" >&2; exit 1; }
if grep -qx 'fedora' <<<"${flatpak_remotes}"; then
    echo "ERROR: unexpected fedora flatpak remote configured" >&2
    exit 1
fi

ssh_vm 'rpm -q cosmic-edit cosmic-player cosmic-store cosmic-monitor cosmic-files cosmic-settings cosmic-term btrfs-progs'
ssh_vm 'test -d /usr/lib/firmware/amdgpu && compgen -G "/usr/lib/firmware/iwlwifi-*" >/dev/null' || {
    echo "ERROR: expected hardware firmware missing under /usr/lib/firmware" >&2
    exit 1
}

detected_flavor="$(ssh_vm 'if [ -f /usr/lib/gelatinous/nvidia-driver-version ]; then echo gaming-nvidia; elif [ -f /usr/lib/gelatinous/ogc-kernel-release ]; then echo gaming; else echo work; fi')"
if [[ -z "${FLAVOR}" ]]; then
    FLAVOR="${detected_flavor}"
elif [[ "${FLAVOR}" != "${detected_flavor}" ]]; then
    echo "ERROR: expected flavor '${FLAVOR}', but VM detected '${detected_flavor}'" >&2
    exit 1
fi
echo "=== 3b. Running flavor-specific checks (${FLAVOR}, SECURE_BOOT=${SECURE_BOOT}) ==="

if [[ "${SECURE_BOOT}" == "1" && "${FLAVOR}" != "work" && -z "${MOK_CERT:-}" ]]; then
    echo "ERROR: SECURE_BOOT=1 requires MOK_CERT for gaming (detected '${FLAVOR}'; OGC/NVIDIA kernels require MOK enrollment)" >&2
    exit 1
fi

if [[ "${SECURE_BOOT}" == "1" ]]; then
    sb_state="$(ssh_vm 'python3 -c "import glob, pathlib; p = sorted(glob.glob(\"/sys/firmware/efi/efivars/SecureBoot-*\"))[0]; data = pathlib.Path(p).read_bytes(); print(data[4] if len(data) >= 5 else -1)"')"
    echo "UEFI SecureBoot efivar state: ${sb_state}"
    [[ "${sb_state}" == "1" ]] || { echo "ERROR: UEFI Secure Boot is not active (got '${sb_state}')" >&2; exit 1; }
    if [[ -n "${MOK_CERT:-}" ]]; then
        ssh_vm 'grep -q "\[integrity\]" /sys/kernel/security/lockdown'
    fi
fi

if [[ "${FLAVOR}" == "work" ]]; then
    if [[ "${kver}" == *-ogc* ]]; then
        echo "ERROR: work flavor unexpectedly booted OGC kernel '${kver}'" >&2
        exit 1
    fi
    lockdown_state="$(ssh_vm 'cat /sys/kernel/security/lockdown')"
    echo "Kernel lockdown: ${lockdown_state}"
    grep -qE '\[(integrity|confidentiality)\]' <<<"${lockdown_state}" || {
        echo "ERROR: expected lockdown integrity/confidentiality on work flavor, got '${lockdown_state}'" >&2
        exit 1
    }
    for kv in \
        "kernel.kptr_restrict=2" \
        "kernel.dmesg_restrict=1" \
        "kernel.unprivileged_bpf_disabled=1" \
        "kernel.yama.ptrace_scope=1" \
        "kernel.kexec_load_disabled=1" \
        "fs.suid_dumpable=0" \
        "net.ipv4.conf.all.rp_filter=2" \
        "net.ipv4.conf.default.rp_filter=2"; do
        key="${kv%%=*}"
        want="${kv#*=}"
        got="$(ssh_vm "sysctl -n ${key}")"
        if [[ "${got}" != "${want}" ]]; then
            echo "ERROR: sysctl ${key}='${got}', expected '${want}'" >&2
            exit 1
        fi
    done
    ssh_vm 'test ! -e /usr/bin/steam && test ! -e /usr/bin/nvidia-smi' || {
        echo "ERROR: unexpected gaming/NVIDIA binaries present on work VM" >&2
        exit 1
    }
else
    ogc_release="$(ssh_vm 'cat /usr/lib/gelatinous/ogc-kernel-release')"
    if [[ "${kver}" != "${ogc_release}" ]]; then
        echo "ERROR: booted kernel '${kver}' does not match OGC release '${ogc_release}'" >&2
        exit 1
    fi
    ssh_vm 'test -d /sys/kernel/sched_ext' || { echo "ERROR: /sys/kernel/sched_ext missing on OGC kernel" >&2; exit 1; }
    ssh_vm 'grep -qw "memory" /sys/fs/cgroup/cgroup.controllers' || {
        echo "ERROR: cgroup v2 memory controller missing on OGC kernel" >&2
        exit 1
    }
    ssh_vm "for sym in FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ FW_LOADER_COMPRESS_ZSTD MODULE_COMPRESS MODULE_COMPRESS_XZ NTSYNC ANDROID_BINDERFS MEMCG PSI SND_HDA_CODEC_REALTEK I2C_HID_ACPI; do grep -Eq \"^CONFIG_\${sym}=(y|m)\$\" '/usr/lib/modules/${kver}/config' || { echo \"MISSING CONFIG_\${sym}\" >&2; exit 1; }; done && ! grep -qx 'CONFIG_CGROUP_DEBUG=y' '/usr/lib/modules/${kver}/config'" || {
        echo "ERROR: OGC kernel config check failed in VM" >&2
        exit 1
    }
    ssh_vm "test -n \"\$(find '/usr/lib/modules/${kver}/kernel' -type f \\( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' \\) -print -quit)\"" || {
        echo "ERROR: no kernel modules found under /usr/lib/modules/${kver}/kernel on OGC VM" >&2
        exit 1
    }
    ssh_vm 'test -x /usr/bin/gamescope && test -x /usr/bin/gamemoderun && test -x /usr/bin/mangohud && test -x /usr/bin/steam && test -x /usr/bin/vulkaninfo && test -f /usr/share/vulkan/implicit_layer.d/MangoHud.x86.json' || {
        echo "ERROR: missing gaming executables or 32-bit MangoHud layer in VM" >&2
        exit 1
    }
    ssh_vm '/usr/lib/steam/bin_steamdeps.py' || { echo "ERROR: bin_steamdeps.py failed" >&2; exit 1; }
    ssh_vm 'ldconfig -p | grep -q "/usr/lib/i386-linux-gnu/"' || {
        echo "ERROR: /usr/lib/i386-linux-gnu missing from ldconfig cache" >&2
        exit 1
    }
    ssh_vm 'for lib in libGL.so.1 libEGL.so.1 libvulkan.so.1 libvulkan_radeon.so libX11.so.6 libXtst.so.6 libpipewire-0.3.so.0 libgtk-x11-2.0.so.0 libbz2.so.1.0 mangohud/libMangoHud.so; do out="$(/usr/lib/ld-linux.so.2 --list "/usr/lib/i386-linux-gnu/${lib}" 2>&1)"; ! grep -q "not found" <<<"${out}" || { echo "MISSING for ${lib}:"; echo "${out}"; exit 1; }; done'
    ssh_vm 'ls -Z /usr/lib/ld-linux.so.2 | grep -q ":ld_so_t:" && ls -dZ /usr/lib/i386-linux-gnu | grep -q ":lib_t:"' || {
        echo "ERROR: unexpected SELinux context on 32-bit runtime paths" >&2
        exit 1
    }

    if [[ "${FLAVOR}" == "gaming" ]]; then
        ssh_vm 'test ! -e /usr/bin/nvidia-smi && test ! -e /usr/lib/gelatinous/nvidia-driver-version' || {
            echo "ERROR: unexpected NVIDIA files on gaming VM" >&2
            exit 1
        }
    else
        ssh_vm 'for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do modinfo "${mod}" >/dev/null; done'
        ssh_vm 'test -x /usr/bin/nvidia-smi && nvidia-ctk --version && test -f /usr/lib64/dri/nvidia_drv_video.so && test -f /usr/share/glvnd/egl_vendor.d/10_nvidia.json && test -f /usr/share/vulkan/icd.d/nvidia_icd.json && test -f /usr/share/vulkansc/icd.d/nvidia_icd_vksc.json'
        for unit in nvidia-device-nodes.service nvidia-cdi-refresh.service; do
            en_state="$(ssh_vm "systemctl is-enabled ${unit} 2>/dev/null || true")"
            active_state="$(ssh_vm "systemctl show -p ActiveState --value ${unit}")"
            echo "  ${unit} enabled=${en_state} ActiveState=${active_state}"
            [[ "${en_state}" == "enabled" ]] || {
                echo "ERROR: expected ${unit} to be enabled, got '${en_state}'" >&2
                exit 1
            }
            if [[ "${active_state}" == "failed" ]]; then
                echo "ERROR: ${unit} failed on GPU-less VM" >&2
                exit 1
            fi
        done
        ssh_vm 'test ! -e /usr/lib/libGL.so.1 && ! ldconfig -p | grep -qE "=> /lib/libGL[.]so"' || {
            echo "ERROR: unexpected /lib/libGL.so* entry on gaming-nvidia VM" >&2
            exit 1
        }
        ssh_vm 'for lib in libGLX_nvidia.so.0 libEGL_nvidia.so.0; do out="$(/usr/lib/ld-linux.so.2 --list "/usr/lib/i386-linux-gnu/${lib}" 2>&1)"; ! grep -q "not found" <<<"${out}" || { echo "MISSING for ${lib}:"; echo "${out}"; exit 1; }; done'
    fi
fi

for _ in $(seq 1 30); do
    if ssh_vm 'pgrep -x greetd >/dev/null && pgrep -u cosmic-initial-setup -x cosmic-session >/dev/null && pgrep -u cosmic-initial-setup -x cosmic-comp >/dev/null && pgrep -u cosmic-initial-setup -f "/usr/bin/cosmic-initial-setup" >/dev/null'; then
        break
    fi
    sleep 1
done
ssh_vm 'pgrep -af "greetd|cosmic-session|cosmic-comp|cosmic-initial-setup"' || { echo "ERROR: expected initial-setup processes missing" >&2; exit 1; }
ssh_vm 'pgrep -u cosmic-initial-setup -x cosmic-session >/dev/null && pgrep -u cosmic-initial-setup -f "/usr/bin/cosmic-initial-setup" >/dev/null' || {
    echo "ERROR: cosmic-initial-setup did not autostart on 0-user boot" >&2
    exit 1
}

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
verity_errs="$(ssh_vm 'journalctl -k -b --no-pager | grep -E "fs-verity.*FILE CORRUPTED" || true')"
if [[ -n "${verity_errs}" ]]; then
    echo "ERROR: btrfs fs-verity corruption warning(s) observed in dmesg:" >&2
    echo "${verity_errs}" >&2
    exit 1
fi

sleep 6
ppm_to_png_and_check "${OUT_DIR}/initial-setup.ppm" "${OUT_DIR}/initial-setup.png" "initial-setup"

echo "=== 5. Creating test user & testing COSMIC session login ==="
ssh_vm 'useradd -m -G wheel cosmic && echo "cosmic:cosmic" | chpasswd && ls -ldZ /var/home /var/home/cosmic'
cosmic_uid="$(ssh_vm 'id -u cosmic')"
[[ "${cosmic_uid}" == "1000" ]] || { echo "ERROR: expected test user cosmic to have UID 1000 for Homebrew, got '${cosmic_uid}'" >&2; exit 1; }
cosmic_shell="$(ssh_vm 'getent passwd cosmic | cut -d: -f7')"
[[ "${cosmic_shell}" == "/usr/bin/zsh" ]] || { echo "ERROR: expected test user cosmic to have login shell /usr/bin/zsh, got '${cosmic_shell}'" >&2; exit 1; }
ssh_vm 'test -f /var/home/cosmic/.zshrc' || { echo "ERROR: expected /var/home/cosmic/.zshrc from /etc/skel" >&2; exit 1; }
var_home_ctx="$(ssh_vm 'ls -dZ /var/home')"
cosmic_home_ctx="$(ssh_vm 'ls -dZ /var/home/cosmic')"
echo "${var_home_ctx}"
echo "${cosmic_home_ctx}"
grep -q ':home_root_t:' <<<"${var_home_ctx}" || { echo "ERROR: /var/home missing home_root_t" >&2; exit 1; }
grep -q ':user_home_dir_t:' <<<"${cosmic_home_ctx}" || { echo "ERROR: /var/home/cosmic missing user_home_dir_t" >&2; exit 1; }

ssh_vm 'systemctl restart cosmic-greeter.service'
for _ in $(seq 1 25); do
    if ssh_vm 'pgrep -u cosmic-greeter -x cosmic-greeter >/dev/null && test "$(pgrep -f "[g]reetd --session-worker" | wc -l)" -ge 2'; then
        break
    fi
    sleep 1
done
ssh_vm 'pgrep -u cosmic-greeter -x cosmic-greeter >/dev/null && ! pgrep -u cosmic-initial-setup -f "/usr/bin/cosmic-initial-setup" >/dev/null' || {
    echo "ERROR: expected cosmic-greeter after user creation (and cosmic-initial-setup absent)" >&2
    exit 1
}
sleep 3
ppm_to_png_and_check "${OUT_DIR}/greeter-user.ppm" "${OUT_DIR}/greeter-user.png" "greeter-with-user"

echo "Sending login password for user cosmic via QMP..."
qmp_cmd type_and_enter "cosmic"

session_ok=0
retried_login=0
for attempt in $(seq 1 30); do
    if ssh_vm 'pgrep -u cosmic -x cosmic-session >/dev/null && pgrep -u cosmic -x cosmic-comp >/dev/null && pgrep -u cosmic -x cosmic-panel >/dev/null'; then
        session_ok=1
        break
    fi
    auth_err="$(ssh_vm 'journalctl -b --no-pager | grep -E "pam_unix.*authentication failure|greetd.*auth(entication)? failed|FAILED LOGIN" || true')"
    if [[ -n "${auth_err}" ]]; then
        echo "ERROR: authentication failure observed after greeter login attempt:" >&2
        echo "${auth_err}" >&2
        break
    fi
    if [[ "${attempt}" -eq 12 && "${retried_login}" -eq 0 ]] && ssh_vm 'pgrep -u cosmic-greeter -x cosmic-greeter >/dev/null && ! pgrep -u cosmic >/dev/null'; then
        echo "Note: no user processes started at ${attempt}s and no auth failure logged; retrying password entry via QMP once..."
        qmp_cmd type_and_enter "cosmic"
        retried_login=1
    fi
    sleep 1
done
if [[ "${session_ok}" != "1" ]]; then
    echo "ERROR: COSMIC user session did not start after login" >&2
    ppm_to_png_and_check "${OUT_DIR}/login-failed.ppm" "${OUT_DIR}/login-failed.png" "login-failed" >/dev/null 2>&1 || true
    ssh_vm 'ps -ef | grep -E "cosmic|greetd" || true' >&2
    ssh_vm 'journalctl -b --no-pager | grep -vE "sshd-session|AUDIT" | tail -n 80' >&2
    exit 1
fi

echo "COSMIC desktop processes running for user cosmic:"
ssh_vm 'pgrep -au cosmic "cosmic-|xdg-desktop-portal|pipewire|wireplumber"' || { echo "ERROR: expected COSMIC user processes missing" >&2; exit 1; }
echo "Checking PipeWire/WirePlumber/oo7 user units for cosmic:"
for uunit in pipewire.socket pipewire-pulse.socket wireplumber.service oo7-daemon.service; do
    ustate="$(ssh_vm "systemctl --machine=cosmic@.host --user is-active ${uunit}" || true)"
    echo "  user unit ${uunit}: ${ustate}"
    [[ "${ustate}" == "active" ]] || { echo "ERROR: user unit ${uunit} is '${ustate}'" >&2; exit 1; }
done
ssh_vm "busctl --machine=cosmic@.host --user list | grep -q 'org\.freedesktop\.secrets'" || {
    echo "ERROR: org.freedesktop.secrets is not registered on user cosmic session D-Bus" >&2
    exit 1
}
oo7_collections="$(ssh_vm 'su - cosmic -c "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus timeout 15 oo7-cli list-collections"')"
echo "oo7 collections:"
echo "${oo7_collections}"
if grep -q '(locked)' <<<"${oo7_collections}"; then
    echo "ERROR: oo7 login keyring remained locked after PAM greeter login" >&2
    exit 1
fi
oo7_roundtrip="$(ssh_vm 'su - cosmic -c "export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus; printf gelatinous-test-secret | timeout 15 oo7-cli store \"Gelatinous VM Test\" test-key=gelatinous-vm-check && val=\$(timeout 15 oo7-cli lookup --secret-only test-key=gelatinous-vm-check) && timeout 15 oo7-cli delete test-key=gelatinous-vm-check && printf \"%s\" \"\${val}\""')"
[[ "${oo7_roundtrip}" == "gelatinous-test-secret" ]] || {
    echo "ERROR: oo7-cli roundtrip failed (got '${oo7_roundtrip}')" >&2
    exit 1
}
default_browser="$(ssh_vm 'su - cosmic -c "XDG_CURRENT_DESKTOP=COSMIC xdg-mime query default x-scheme-handler/https"')"
echo "Default HTTPS handler: ${default_browser}"
[[ "${default_browser}" == "google-chrome.desktop" ]] || {
    echo "ERROR: expected default HTTPS handler 'google-chrome.desktop', got '${default_browser}'" >&2
    exit 1
}
ssh_vm 'zenity --version >/dev/null' || { echo "ERROR: zenity --version failed" >&2; exit 1; }
post_login_host="$(ssh_vm 'uname -n')"
[[ "${post_login_host}" == "gelatinous" ]] || {
    echo "ERROR: hostname drifted after login (got '${post_login_host}')" >&2
    exit 1
}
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

echo "=== 6. Checking user-facing tools (brew, ujust, distrobox, rootless podman) ==="
ssh_vm 'sudo -i bash -lic "test -z \"\${HOMEBREW_PREFIX:-}\" && test -z \"\${BREW_BASH_COMPLETION:-}\""' || {
    echo "ERROR: interactive root shell unexpectedly loaded Homebrew or brew bash completions" >&2
    exit 1
}

brew_ver="$(ssh_vm 'su - cosmic -c "bash -lic '\''command -v brew >/dev/null && test \"\${BREW_BASH_COMPLETION:-}\" = 1 && brew --version'\''"')"
echo "${brew_ver}"
grep -q '^Homebrew ' <<<"${brew_ver}" || { echo "ERROR: unexpected brew --version output: ${brew_ver}" >&2; exit 1; }

zsh_brew_ver="$(ssh_vm 'su - cosmic -c "zsh -ic '\''command -v brew >/dev/null && brew --version'\''"')"
grep -q '^Homebrew ' <<<"${zsh_brew_ver}" || { echo "ERROR: unexpected zsh -ic brew --version output: ${zsh_brew_ver}" >&2; exit 1; }

ssh_vm 'test -L /home/linuxbrew/.linuxbrew/etc/bash_completion.d/brew' || {
    echo "ERROR: brew bash completion symlink was not linked by UID 1000" >&2
    exit 1
}
root_brew_files="$(ssh_vm 'find /home/linuxbrew/.linuxbrew -uid 0')"
if [[ -n "${root_brew_files}" ]]; then
    echo "ERROR: root-owned files found inside /home/linuxbrew/.linuxbrew:" >&2
    echo "${root_brew_files}" >&2
    exit 1
fi

ujust_list="$(ssh_vm 'su - cosmic -c "ujust --list"')"
echo "${ujust_list}"
for recipe in update toggle-updates clean-system bios status enroll-secure-boot-key; do
    grep -qE "(^|[[:space:]])${recipe}([[:space:]]|\$)" <<<"${ujust_list}" || {
        echo "ERROR: ujust --list missing recipe '${recipe}'" >&2
        exit 1
    }
done

container_check="$(ssh_vm 'su - cosmic -c "export XDG_RUNTIME_DIR=/run/user/1000; distrobox --version && podman --version && podman info --format \"rootless={{.Host.Security.Rootless}}\""')"
echo "${container_check}"
grep -qx 'rootless=true' <<<"${container_check}" || {
    echo "ERROR: expected rootless podman info to report rootless=true" >&2
    exit 1
}

ssh_vm 'machinectl list --no-pager >/dev/null && machinectl list-images --no-pager >/dev/null' || {
    echo "ERROR: machinectl failed" >&2
    exit 1
}
ssh_vm 'systemctl is-active systemd-machined.service >/dev/null' || {
    echo "ERROR: systemd-machined.service did not activate cleanly" >&2
    exit 1
}
ssh_vm 'test -d /var/lib/machines && test "$(stat -c %a /var/lib/machines)" = "700" && ls -dZ /var/lib/machines | grep -q ":systemd_machined_var_lib_t:"' || {
    echo "ERROR: /var/lib/machines missing or unexpected mode/SELinux context" >&2
    ssh_vm 'ls -ldZ /var/lib/machines 2>&1 || true' >&2
    exit 1
}
ssh_vm 'getent passwd 4000000 >/dev/null || true; userdbctl user >/dev/null' || {
    echo "ERROR: userdbctl user lookup failed" >&2
    exit 1
}
ssh_vm '! systemctl is-failed --quiet systemd-nsresourced.service' || {
    echo "ERROR: systemd-nsresourced.service failed" >&2
    exit 1
}
nsr_errs="$(ssh_vm 'journalctl -b -u systemd-nsresourced.service -p err --no-pager --output=cat || true')"
if [[ -n "${nsr_errs}" ]]; then
    echo "ERROR: systemd-nsresourced.service logged errors:" >&2
    echo "${nsr_errs}" >&2
    exit 1
fi
ssh_vm 'su - cosmic -c "export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus; machinectl --user list --no-pager >/dev/null"' || {
    echo "ERROR: user-level machinectl --user list failed" >&2
    exit 1
}
user_failed="$(ssh_vm 'systemctl --machine=cosmic@.host --user --failed --no-legend || true')"
if [[ -n "${user_failed}" ]]; then
    echo "ERROR: failed user units for cosmic:" >&2
    echo "${user_failed}" >&2
    exit 1
fi
ssh_vm 'su - cosmic -c "mtr -n -r -c1 127.0.0.1 >/dev/null"' || {
    echo "ERROR: mtr failed as non-root user cosmic" >&2
    exit 1
}
ssh_vm 'su - cosmic -c "printf '\''%s\n'\'' '\''Gelatinous-Test-Passw0rd!'\'' | pwscore >/dev/null"' || {
    echo "ERROR: pwscore failed as non-root user cosmic" >&2
    exit 1
}
ssh_vm 'su - cosmic -c "TERM=xterm-256color clear >/dev/null && tput -T xterm-256color cols >/dev/null && openssl version >/dev/null && /usr/bin/time --version >/dev/null"' || {
    echo "ERROR: core CLI checks (clear/tput/openssl/time) failed as cosmic" >&2
    exit 1
}

ssh_vm 'systemctl is-active uresourced.service >/dev/null' || {
    echo "ERROR: system uresourced.service did not activate on user login" >&2
    exit 1
}
for uunit in uresourced.service p11-kit-server.socket; do
    ustate="$(ssh_vm "systemctl --machine=cosmic@.host --user is-active ${uunit}" || true)"
    echo "  user unit ${uunit}: ${ustate}"
    [[ "${ustate}" == "active" ]] || { echo "ERROR: user unit ${uunit} is '${ustate}'" >&2; exit 1; }
done
ssh_vm 'test -d /var/lib/logrotate' || {
    echo "ERROR: /var/lib/logrotate missing on booted system" >&2
    exit 1
}
ssh_vm 'ls -dZ /var/lib/logrotate | grep -q ":logrotate_var_lib_t:"' || {
    echo "ERROR: /var/lib/logrotate missing logrotate_var_lib_t context" >&2
    ssh_vm 'ls -ldZ /var/lib/logrotate 2>&1 || true' >&2
    exit 1
}
ssh_vm 'systemctl start logrotate.service && [[ "$(systemctl show logrotate.service -p Result --value)" == "success" && "$(systemctl show logrotate.service -p ExecMainStatus --value)" == "0" ]]' || {
    echo "ERROR: logrotate.service failed" >&2
    ssh_vm 'journalctl -b -u logrotate.service --no-pager >&2 || true'
    exit 1
}
pcsc_out="$(ssh_vm 'systemd-run --machine=cosmic@.host --user --pipe --wait --collect opensc-tool -l 2>&1 || true')"
echo "opensc-tool -l output: ${pcsc_out}"
if [[ "$(ssh_vm 'systemctl is-active pcscd.service || true')" != "active" ]]; then
    echo "ERROR: pcscd.service did not socket-activate on opensc-tool -l" >&2
    exit 1
fi
if grep -qiE 'SCardEstablishContext failed|Service not available|Authorization|polkit|denied|failed' <<<"${pcsc_out}"; then
    echo "ERROR: pcscd/opensc-tool access failed inside active cosmic session: ${pcsc_out}" >&2
    exit 1
fi
pcsc_errs="$(ssh_vm 'journalctl -b -u pcscd.service -p err --no-pager --output=cat || true')"
if [[ -n "${pcsc_errs}" ]]; then
    echo "ERROR: pcscd.service logged errors:" >&2
    echo "${pcsc_errs}" >&2
    exit 1
fi
ssh_vm 'lvm version >/dev/null' || {
    echo "ERROR: lvm version failed on booted VM" >&2
    exit 1
}
ssh_vm 'su - cosmic -c "
    set -euo pipefail
    python --version >/dev/null
    g++ --version >/dev/null
    make --version >/dev/null
    buildah --version >/dev/null
    jq --version >/dev/null
    sqlite3 --version >/dev/null
    man --version >/dev/null
    opensc-tool -i >/dev/null
    command -v pkcs11-tool >/dev/null
    playerctl --version >/dev/null
    t=\$(mktemp -d)
    trap \"rm -rf \${t}\" EXIT
    python3 -m venv \"\${t}/venv\"
    \"\${t}/venv/bin/pip\" --version >/dev/null
    printf \"%s\n\" \"#include <stdatomic.h>\" \"int main(void) { _Atomic __int128 x = 0; return (int)atomic_fetch_add(&x, 1); }\" > \"\${t}/atomic_test.c\"
    gcc -O2 \"\${t}/atomic_test.c\" -Wl,--no-as-needed -latomic -o \"\${t}/atomic_test\"
    ldd_atomic=\$(ldd \"\${t}/atomic_test\")
    grep -qF \"libatomic.so.1\" <<<\"\${ldd_atomic}\"
    \"\${t}/atomic_test\"
"' || {
    echo "ERROR: non-root runtime/toolchain checks (libatomic/venv/gcc/buildah/man/opensc/playerctl) failed as cosmic" >&2
    exit 1
}

echo "=== 7. Checking post-login SELinux AVC denials & failed units ==="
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
