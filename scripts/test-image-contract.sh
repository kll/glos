#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLAVOR="${1:-work}"
IMAGE_REF="${2:-localhost/gelatinous-${FLAVOR}:dev}"
ALLOW_SSHD="${ALLOW_SSHD:-0}"

case "${FLAVOR}" in
    work) ;;
    *)
        echo "ERROR: unsupported flavor '${FLAVOR}' for container contract tests (Milestone 3A tests 'work' only)" >&2
        exit 1
        ;;
esac

if ! podman image exists "${IMAGE_REF}"; then
    echo "ERROR: image '${IMAGE_REF}' not found in local Podman storage" >&2
    exit 1
fi

inspect_json="$(podman inspect --format json "${IMAGE_REF}")"
python3 - "${FLAVOR}" "${IMAGE_REF}" "${inspect_json}" <<'PY'
import json
import sys

flavor, ref, raw = sys.argv[1:4]
data = json.loads(raw)
if not isinstance(data, list) or not data:
    sys.exit(f"ERROR: unexpected podman inspect JSON for {ref}")
info = data[0]

if info.get("Os") != "linux" or info.get("Architecture") != "amd64":
    sys.exit(f"ERROR: expected linux/amd64 image for {ref}, got {info.get('Os')}/{info.get('Architecture')}")

labels = (info.get("Config") or {}).get("Labels") or {}
exact = {
    "containers.bootc": "1",
    "io.gelatinous.flavor": flavor,
    "org.opencontainers.image.source": "https://gitlab.com/gelatinous/os",
}
for k, want in exact.items():
    got = labels.get(k)
    if got != want:
        sys.exit(f"ERROR: {ref} label {k}='{got}' (expected '{want}')")

for k in (
    "org.opencontainers.image.title",
    "org.opencontainers.image.version",
    "org.opencontainers.image.revision",
    "org.opencontainers.image.created",
):
    got = labels.get(k)
    if not isinstance(got, str) or not got.strip():
        sys.exit(f"ERROR: {ref} label {k} must be non-empty (got {got!r})")

print(f"Host OCI metadata checks passed for {ref} ({labels['org.opencontainers.image.version']}).")
PY

podman run --rm -i \
    --security-opt label=disable \
    --mount "type=bind,source=${REPO_ROOT}/packages/cosmic.toml,target=/tmp/cosmic.toml,ro" \
    --entrypoint /usr/bin/bash \
    "${IMAGE_REF}" -s -- "${FLAVOR}" "${ALLOW_SSHD}" <<'EOF'
set -euo pipefail

FLAVOR="$1"
ALLOW_SSHD="$2"

# 1. Manifest RPM closure and forbidden / multilib exclusions.
mapfile -t required_pkgs < <(python3 - <<'PY'
import sys, tomllib
with open("/tmp/cosmic.toml", "rb") as f:
    data = tomllib.load(f)
for section in ("cosmic", "display_manager", "graphics", "desktop_plumbing", "cli_tools", "firmware"):
    pkgs = data.get(section, {}).get("packages") or []
    if not pkgs:
        sys.exit(f"ERROR: missing or empty [{section}].packages in /tmp/cosmic.toml")
    for p in pkgs:
        print(p)
PY
)
mapfile -t forbidden_pkgs < <(python3 - <<'PY'
import sys, tomllib
with open("/tmp/cosmic.toml", "rb") as f:
    data = tomllib.load(f)
pkgs = data.get("forbidden", {}).get("packages") or []
if not pkgs:
    sys.exit("ERROR: missing or empty [forbidden].packages in /tmp/cosmic.toml")
for p in pkgs:
    print(p)
PY
)

missing=()
for pkg in "${required_pkgs[@]}"; do
    if ! rpm -q --quiet "${pkg}" && ! rpm -q --quiet --whatprovides "${pkg}"; then
        missing+=("${pkg}")
    fi
done
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "ERROR: missing required manifest package(s): ${missing[*]}" >&2
    exit 1
fi

present_forbidden=()
for pkg in "${forbidden_pkgs[@]}"; do
    if rpm -q --quiet "${pkg}"; then
        present_forbidden+=("${pkg}")
    fi
done
if [[ ${#present_forbidden[@]} -gt 0 ]]; then
    echo "ERROR: forbidden package(s) present: ${present_forbidden[*]}" >&2
    exit 1
fi

i686_pkgs="$(rpm -qa --qf '%{NAME}.%{ARCH}\n' | grep '\.i686$' || true)"
if [[ -n "${i686_pkgs}" ]]; then
    echo "ERROR: unexpected .i686 RPMs in host rpmdb:" >&2
    echo "${i686_pkgs}" >&2
    exit 1
fi
echo "Contract check 1/6 OK: manifest closure (${#required_pkgs[@]} entries), zero forbidden/i686 RPMs."

# 2. Hummingbird .hum* base preservation.
python3 - <<'PY'
import re
import subprocess
import sys

hum_re = re.compile(r"\.hum[0-9]+(\.|$)")
all_rels = subprocess.check_output(
    ["rpm", "-qa", "--qf", "%{RELEASE}\n"], text=True
).splitlines()
hum_count = sum(1 for r in all_rels if hum_re.search(r))
if hum_count < 100:
    sys.exit(f"ERROR: expected >= 100 .hum* packages, found {hum_count}")

for core in ("systemd", "glibc", "podman", "bootc"):
    out = subprocess.check_output(
        ["rpm", "-q", "--qf", "%{NAME}.%{ARCH}\t%{RELEASE}\n", core], text=True
    ).splitlines()
    if not out:
        sys.exit(f"ERROR: core package {core} is not installed")
    for line in out:
        pkg, rel = line.split("\t", 1)
        if not hum_re.search(rel):
            sys.exit(f"ERROR: core package {pkg} has non-Hummingbird release '{rel}'")

print(f"Contract check 2/6 OK: {hum_count} .hum* packages preserved (systemd/glibc/podman/bootc verified).")
PY

# 3. Desktop, systemd, and tooling invariants.
required_enabled=(
    cosmic-greeter.service
    cosmic-greeter-daemon.service
    accounts-daemon.service
    power-profiles-daemon.service
    upower.service
    systemd-resolved.service
    NetworkManager.service
    firewalld.service
    brew-setup.service
    uupd.timer
)
for unit in "${required_enabled[@]}"; do
    state="$(systemctl is-enabled "${unit}" || true)"
    if [[ "${state}" != "enabled" ]]; then
        echo "ERROR: expected ${unit} to be enabled, got '${state}'" >&2
        exit 1
    fi
done

dm_target="$(readlink -f /etc/systemd/system/display-manager.service || true)"
if [[ "${dm_target}" != "/usr/lib/systemd/system/cosmic-greeter.service" ]]; then
    echo "ERROR: display-manager.service points to '${dm_target}', expected cosmic-greeter.service" >&2
    exit 1
fi

required_not_enabled=(
    greetd.service
    brew-update.timer
    brew-upgrade.timer
    flatpak-add-fedora-repos.service
)
if [[ "${ALLOW_SSHD}" != "1" ]]; then
    required_not_enabled+=(sshd.service)
fi
for unit in "${required_not_enabled[@]}"; do
    state="$(systemctl is-enabled "${unit}" 2>/dev/null || true)"
    if [[ "${state}" == "enabled" ]]; then
        echo "ERROR: expected ${unit} not to be enabled, got '${state}'" >&2
        exit 1
    fi
done

for unit in bootc-fetch-apply-updates.timer bootc-fetch-apply-updates.service; do
    state="$(systemctl is-enabled "${unit}" 2>/dev/null || true)"
    if [[ "${state}" != "masked" ]]; then
        echo "ERROR: expected ${unit} to be masked, got '${state}'" >&2
        exit 1
    fi
done
rpm -V bootc

required_user_links=(
    sockets.target.wants/pipewire.socket
    sockets.target.wants/pipewire-pulse.socket
    pipewire.service.wants/wireplumber.service
    graphical-session-pre.target.wants/xdg-user-dirs.service
    sockets.target.wants/dbus.socket
    dbus.service
)
for rel in "${required_user_links[@]}"; do
    if [[ ! -L "/etc/systemd/user/${rel}" ]]; then
        echo "ERROR: missing global user unit symlink /etc/systemd/user/${rel}" >&2
        exit 1
    fi
done

test -f /usr/share/homebrew.tar.zst
test ! -e /usr/lib/systemd/system-preset/01-homebrew.preset
grep -q '1000' /etc/profile.d/brew.sh
grep -q '60000' /etc/profile.d/brew.sh
grep -q '1000' /etc/profile.d/brew-bash-completion.sh
grep -q '\-O /home/linuxbrew/.linuxbrew' /etc/profile.d/brew-bash-completion.sh
grep -q -- '-ge 1000' /usr/share/fish/vendor_conf.d/ublue-brew.fish
grep -q -- '-lt 60000' /usr/share/fish/vendor_conf.d/ublue-brew.fish

test -f /etc/flatpak/remotes.d/flathub.flatpakrepo
grep -qx 'DeployCollectionID=org.flathub.Stable' /etc/flatpak/remotes.d/flathub.flatpakrepo
fedora_flatpaks="$(find /etc/flatpak/remotes.d -iname '*fedora*' || true)"
if [[ -n "${fedora_flatpaks}" ]]; then
    echo "ERROR: unexpected Fedora flatpak remote(s): ${fedora_flatpaks}" >&2
    exit 1
fi

uupd --version >/dev/null
uupd config-dump >/dev/null
ujust --list >/dev/null
python3 - <<'PY'
import json, sys, tomllib
with open("/etc/uupd/config.json", "r", encoding="utf-8") as f:
    cfg = json.load(f)
if cfg.get("modules", {}).get("distrobox", {}).get("disable") is not True:
    sys.exit("ERROR: /etc/uupd/config.json must set modules.distrobox.disable = true")
with open("/usr/lib/bootc/kargs.d/00-base.toml", "rb") as f:
    kargs = tomllib.load(f).get("kargs") or []
if "console=tty1" not in kargs:
    sys.exit(f"ERROR: 00-base.toml missing console=tty1 (got {kargs!r})")
PY
echo "Contract check 3/6 OK: systemd presets, brew UID guards, Flathub, uupd, ujust, and base kargs verified."

# 4. SELinux policy labels and /usr/{bin,lib,lib64} modes.
grep -qx 'HOME=/home' /etc/default/useradd
check_ctx() {
    local mode="$1" path="$2" want="$3" got
    if [[ "${mode}" == "dir" ]]; then
        got="$(matchpathcon -m dir "${path}" | awk '{print $2}')"
    else
        got="$(matchpathcon -n "${path}")"
    fi
    if [[ "${got}" != *":${want}:"* ]]; then
        echo "ERROR: ${path} labels as '${got}', expected ':${want}:'" >&2
        exit 1
    fi
}
check_ctx dir /var/home home_root_t
check_ctx dir /var/home/someone user_home_dir_t
check_ctx dir /var/home/linuxbrew user_home_dir_t
check_ctx any /usr/bin/greetd xdm_exec_t
check_ctx any /var/lib/cosmic-greeter xdm_var_lib_t

for sysdir in /usr/bin /usr/lib /usr/lib64; do
    mode="$(stat -c '%a' "${sysdir}")"
    if [[ "${mode}" != "555" ]]; then
        echo "ERROR: expected ${sysdir} mode 555, got '${mode}'" >&2
        exit 1
    fi
done
bad_fs_modes="$((rpm -V filesystem || true) | awk '$1 ~ /^.M/ && $NF ~ /^\/usr\/(bin|lib|lib64)$/ {print}')"
if [[ -n "${bad_fs_modes}" ]]; then
    echo "ERROR: filesystem directory mode drift detected:" >&2
    echo "${bad_fs_modes}" >&2
    exit 1
fi
world_writable="$(find /etc /usr -xdev ! -type l -perm -0002 || true)"
if [[ -n "${world_writable}" ]]; then
    echo "ERROR: unexpected world-writable path(s) under /etc or /usr:" >&2
    echo "${world_writable}" >&2
    exit 1
fi
echo "Contract check 4/6 OK: SELinux file contexts, 0555 /usr/{bin,lib,lib64}, and zero world-writable paths verified."

# 5. Kernel, EFI Secure Boot chain, initramfs, and work hardening.
mapfile -t kvers < <(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V)
if [[ ${#kvers[@]} -ne 1 ]]; then
    echo "ERROR: expected exactly 1 kernel tree under /usr/lib/modules, found: ${kvers[*]:-none}" >&2
    exit 1
fi
kver="${kvers[0]}"
vmlinuz="/usr/lib/modules/${kver}/vmlinuz"
kconfig="/usr/lib/modules/${kver}/config"
initramfs="/usr/lib/modules/${kver}/initramfs.img"

test -f "${vmlinuz}"
test -f "${kconfig}"
test -f "${initramfs}"

modules="$(lsinitrd -m "${initramfs}")"
for mod in btrfs ostree bootc virtiofs; do
    if ! grep -qx "${mod}" <<<"${modules}"; then
        echo "ERROR: ${initramfs} missing dracut module '${mod}'" >&2
        exit 1
    fi
done

listing="$(lsinitrd "${initramfs}")"
if grep -qx 'CONFIG_BTRFS_FS=y' "${kconfig}"; then
    grep -Eq '(^| )usr/(s)?bin/btrfs$' <<<"${listing}" || {
        echo "ERROR: ${initramfs} missing btrfs userspace binary" >&2
        exit 1
    }
elif grep -qx 'CONFIG_BTRFS_FS=m' "${kconfig}"; then
    grep -Eq 'kernel/fs/btrfs/btrfs\.ko(\.(xz|zst|gz))?$' <<<"${listing}" || {
        echo "ERROR: ${initramfs} missing btrfs.ko" >&2
        exit 1
    }
else
    echo "ERROR: ${kconfig} lacks CONFIG_BTRFS_FS=y|m" >&2
    exit 1
fi
grep -Eq '(^| )usr/lib/systemd/systemd-volatile-root$' <<<"${listing}" || {
    echo "ERROR: ${initramfs} missing systemd-volatile-root" >&2
    exit 1
}
for vendor in AuthenticAMD GenuineIntel; do
    grep -q "kernel/x86/microcode/${vendor}\.bin" <<<"${listing}" || {
        echo "ERROR: ${initramfs} missing ${vendor} early microcode" >&2
        exit 1
    }
done

mapfile -t shims < <(find /usr/lib/efi -mindepth 5 -maxdepth 5 -path '/usr/lib/efi/*/*/EFI/*/shimx64.efi' | sort)
if [[ ${#shims[@]} -eq 0 ]]; then
    echo "ERROR: no shimx64.efi found under /usr/lib/efi/*/*/EFI/*/" >&2
    exit 1
fi
for shim in "${shims[@]}"; do
    vendor="$(basename "$(dirname "${shim}")")"
    mapfile -t grubs < <(find /usr/lib/efi -mindepth 5 -maxdepth 5 -path "/usr/lib/efi/*/*/EFI/${vendor}/grubx64.efi" | sort)
    if [[ ${#grubs[@]} -eq 0 ]]; then
        echo "ERROR: ${shim} has no matching EFI/${vendor}/grubx64.efi" >&2
        exit 1
    fi
    owned=""
    for grub in "${grubs[@]}"; do
        if rpm -qf "${grub}" >/dev/null 2>&1; then
            owned="${grub}"
            break
        fi
    done
    if [[ -z "${owned}" ]]; then
        echo "ERROR: EFI/${vendor}/grubx64.efi is not owned by any RPM (${grubs[*]})" >&2
        exit 1
    fi
    if ! grep -aqF "/EFI/${vendor}" "${owned}"; then
        echo "ERROR: ${owned} missing /EFI/${vendor} prefix" >&2
        exit 1
    fi
done

if [[ "${FLAVOR}" == "work" ]]; then
    krpm="$(rpm -qf "${vmlinuz}")"
    if [[ "${krpm}" != kernel-core-* ]]; then
        echo "ERROR: expected vmlinuz owned by kernel-core-*, got '${krpm}'" >&2
        exit 1
    fi
    rpm -V "${krpm}"
    rpm -qi "${krpm}" | grep -Eq '^Vendor\s*:\s*Fedora Project$' || {
        echo "ERROR: ${krpm} Vendor is not Fedora Project" >&2
        exit 1
    }

    python3 - "${vmlinuz}" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
if data[:2] != b"MZ":
    sys.exit("ERROR: vmlinuz missing MZ header")
pe_off = struct.unpack_from("<I", data, 0x3C)[0]
if data[pe_off:pe_off + 4] != b"PE\0\0":
    sys.exit("ERROR: vmlinuz missing PE signature")
opt_off = pe_off + 24
magic = struct.unpack_from("<H", data, opt_off)[0]
if magic != 0x20B:
    sys.exit(f"ERROR: vmlinuz is not PE32+ (magic={hex(magic)})")
sec_off, sec_size = struct.unpack_from("<II", data, opt_off + 112 + 4 * 8)
if sec_off == 0 or sec_size == 0:
    sys.exit("ERROR: vmlinuz PE security directory is empty (unsigned kernel)")
PY

    for cfg in CONFIG_BTRFS_FS=y CONFIG_FS_VERITY=y CONFIG_SECURITY_SELINUX=y CONFIG_SECURITY_LOCKDOWN_LSM=y CONFIG_MODULE_SIG=y; do
        grep -qx "${cfg}" "${kconfig}" || {
            echo "ERROR: ${kconfig} missing ${cfg}" >&2
            exit 1
        }
    done

    extra_mods="$(find "/usr/lib/modules/${kver}" -path '*/extra/*' -name '*.ko*' 2>/dev/null || true)"
    if [[ -n "${extra_mods}" ]]; then
        echo "ERROR: work flavor must not ship out-of-tree modules under /usr/lib/modules/${kver}/extra:" >&2
        echo "${extra_mods}" >&2
        exit 1
    fi

    python3 - <<'PY'
import sys, tomllib
with open("/usr/lib/bootc/kargs.d/10-work-hardening.toml", "rb") as f:
    kargs = tomllib.load(f).get("kargs") or []
if "lockdown=integrity" not in kargs:
    sys.exit(f"ERROR: 10-work-hardening.toml missing lockdown=integrity (got {kargs!r})")
PY
    grep -qx 'kernel.kptr_restrict = 2' /usr/lib/sysctl.d/60-gelatinous-work-hardening.conf
    grep -qx 'net.ipv4.conf.all.rp_filter = 2' /usr/lib/sysctl.d/60-gelatinous-work-hardening.conf
    grep -qx 'kernel.kexec_load_disabled = 1' /usr/lib/sysctl.d/60-gelatinous-work-hardening.conf
    grep -qx 'install sctp /bin/false' /usr/lib/modprobe.d/60-gelatinous-work-hardening.conf
    grep -qx 'install hfs /bin/false' /usr/lib/modprobe.d/60-gelatinous-work-hardening.conf
    grep -qx 'install hfsplus /bin/false' /usr/lib/modprobe.d/60-gelatinous-work-hardening.conf

    for absent in \
        /usr/bin/steam \
        /usr/lib/i386-linux-gnu \
        /usr/lib/gelatinous/ogc-kernel-release \
        /usr/bin/nvidia-smi \
        /usr/bin/nvidia-ctk; do
        if [[ -e "${absent}" ]]; then
            echo "ERROR: unexpected gaming/NVIDIA artifact on work flavor: ${absent}" >&2
            exit 1
        fi
    done
fi
echo "Contract check 5/6 OK: signed kernel (${kver}), initramfs, EFI chain, and work hardening verified."

# 6. Build-residue / leak gates and bootc lint.
repos="$(find /etc/yum.repos.d -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)"
if [[ "${repos}" != "hummingbird.repo" ]]; then
    echo "ERROR: unexpected /etc/yum.repos.d contents:" >&2
    echo "${repos}" >&2
    exit 1
fi
leaked_keys="$(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | grep -iE '^gpg-pubkey-(36f612dc|c95b321b)' || true)"
if [[ -n "${leaked_keys}" ]]; then
    echo "ERROR: leaked build-only GPG pubkey(s) in rpmdb: ${leaked_keys}" >&2
    exit 1
fi
test ! -e /usr/lib/gelatinous/base-gpg-pubkeys

boot_entries="$(find /boot -mindepth 1 -maxdepth 1)"
if [[ -n "${boot_entries}" ]]; then
    echo "ERROR: /boot is not empty:" >&2
    echo "${boot_entries}" >&2
    exit 1
fi
test -f /etc/machine-id
if [[ "$(stat -c '%s' /etc/machine-id)" -ne 0 ]]; then
    echo "ERROR: /etc/machine-id is non-empty" >&2
    exit 1
fi
if compgen -G '/var/log/dnf5.log*' >/dev/null || compgen -G '/usr/lib/sysimage/libdnf5/transaction_history.sqlite*' >/dev/null; then
    echo "ERROR: build-time libdnf5 logs or transaction history leaked into image" >&2
    exit 1
fi

bootc container lint --fatal-warnings
echo "Contract check 6/6 OK: repo/pubkey hygiene, /boot & /etc/machine-id cleanup, and bootc lint passed."
EOF

echo "All container contract tests passed for ${IMAGE_REF} (${FLAVOR})."
