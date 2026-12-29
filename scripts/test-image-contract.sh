#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLAVOR="${1:-work}"
IMAGE_REF="${2:-localhost/gelatinous-${FLAVOR}:dev}"
ALLOW_SSHD="${ALLOW_SSHD:-0}"

case "${FLAVOR}" in
    work|gaming|gaming-nvidia) ;;
    *)
        echo "ERROR: unsupported flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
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
    "org.opencontainers.image.source": "https://github.com/kll/glos",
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

mount_args=(
    --mount "type=bind,source=${REPO_ROOT}/packages/cosmic.toml,target=/tmp/cosmic.toml,ro"
)
if [[ "${FLAVOR}" == "gaming" || "${FLAVOR}" == "gaming-nvidia" ]]; then
    mount_args+=(--mount "type=bind,source=${REPO_ROOT}/packages/gaming.toml,target=/tmp/gaming.toml,ro")
fi
if [[ "${FLAVOR}" == "gaming-nvidia" ]]; then
    mount_args+=(--mount "type=bind,source=${REPO_ROOT}/packages/gaming-nvidia.toml,target=/tmp/gaming-nvidia.toml,ro")
fi

if [[ "${MOK_SIGNED:-0}" == 1 ]]; then
    mount_args+=(--mount "type=bind,source=${REPO_ROOT}/signing/payload,target=/tmp/signed,ro")
fi

podman run --rm -i \
    --security-opt label=disable \
    "${mount_args[@]}" \
    --entrypoint /usr/bin/bash \
    "${IMAGE_REF}" -s -- "${FLAVOR}" "${ALLOW_SSHD}" <<'EOF'
set -euo pipefail

FLAVOR="$1"
ALLOW_SSHD="$2"
signed=0
if [[ -d /tmp/signed ]]; then
    signed=1
    (cd /tmp/signed && sha256sum -c SHA256SUMS)
    cmp /tmp/signed/gelatinous.der /usr/share/gelatinous/secure-boot/gelatinous.der
    cmp /tmp/signed/grubx64.efi /usr/share/gelatinous/secure-boot/grubx64.efi
    cmp "/tmp/signed/${FLAVOR%-nvidia}" /usr/lib/modules/*/vmlinuz
    if [[ "$FLAVOR" != work ]]; then
        grep -Fx 'kargs = ["lockdown=integrity"]' /usr/lib/bootc/kargs.d/10-gaming-lockdown.toml
    fi
    if [[ "$FLAVOR" == gaming-nvidia ]]; then
        for module in /tmp/signed/*.ko.xz; do
            cmp "$module" /usr/lib/modules/*/extra/nvidia/"${module##*/}"
        done
    fi
fi

# 1. Manifest RPM closure and forbidden / multilib exclusions.
mapfile -t required_pkgs < <(python3 - "${FLAVOR}" <<'PY'
import sys, tomllib

flavor = sys.argv[1]
def load_sections(path, sections):
    with open(path, "rb") as f:
        data = tomllib.load(f)
    for section in sections:
        pkgs = data.get(section, {}).get("packages") or []
        if not pkgs:
            sys.exit(f"ERROR: missing or empty [{section}].packages in {path}")
        for p in pkgs:
            print(p)

load_sections("/tmp/cosmic.toml", ("cosmic", "display_manager", "graphics", "desktop_plumbing", "incus", "cli_tools", "browser", "terminal", "firmware"))
if flavor in ("gaming", "gaming-nvidia"):
    load_sections("/tmp/gaming.toml", ("gaming",))
if flavor == "gaming-nvidia":
    load_sections("/tmp/gaming-nvidia.toml", ("nvidia_fedora", "nvidia_toolkit"))
PY
)
mapfile -t forbidden_pkgs < <(python3 - "${FLAVOR}" <<'PY'
import sys, tomllib

flavor = sys.argv[1]
paths = ["/tmp/cosmic.toml"]
if flavor in ("gaming", "gaming-nvidia"):
    paths.append("/tmp/gaming.toml")
if flavor == "gaming-nvidia":
    paths.append("/tmp/gaming-nvidia.toml")

seen = set()
for path in paths:
    with open(path, "rb") as f:
        data = tomllib.load(f)
    pkgs = data.get("forbidden", {}).get("packages") or []
    if not pkgs:
        sys.exit(f"ERROR: missing or empty [forbidden].packages in {path}")
    for p in pkgs:
        if p not in seen:
            seen.add(p)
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

# 2. Core Fedora base packages present.
python3 - <<'PY'
import subprocess
import sys

for core in ("systemd", "glibc", "podman", "bootc", "kernel-core"):
    out = subprocess.check_output(
        ["rpm", "-q", "--qf", "%{NAME}.%{ARCH}\t%{RELEASE}\n", core], text=True
    ).splitlines()
    if not out:
        sys.exit(f"ERROR: core package {core} is not installed")
    for line in out:
        pkg, rel = line.split("\t", 1)
        if ".fc45" not in rel:
            print(f"Note: core package {pkg} has release '{rel}'")

print("Contract check 2/6 OK: core base packages (systemd, glibc, podman, bootc, kernel-core) present.")
PY

grep -Fxq 'RequiresMountsFor=/tmp' /usr/lib/systemd/system/bootc-finalize-staged.service.d/90-keep-tmp.conf

# 3. Desktop, systemd, and tooling invariants.
required_enabled=(
    gelatinous-migrate-f45-ids.service
    cosmic-greeter.service
    cosmic-greeter-daemon.service
    gelatinous-oem-handoff.path
    gelatinous-luks-guard.service
    gelatinous-tpm2-reenroll.service
    accounts-daemon.service
    power-profiles-daemon.service
    upower.service
    gelatinous-apple-cinema-bind.service
    bluetooth.service
    ModemManager.service
    systemd-resolved.service
    NetworkManager.service
    tailscaled.service
    gelatinous-tailscale-operator.service
    avahi-daemon.socket
    avahi-daemon.service
    cups.socket
    cups.path
    cups-browsed.service
    pcscd.socket
    fwupd-refresh.timer
    switcheroo-control.service
    thermald.service
    uresourced.service
    systemd-oomd.service
    firewalld.service
    brew-setup.service
    uupd.timer
    lvm2-monitor.service
    lvm2-lvmpolld.socket
    dm-event.socket
    logrotate.timer
    machines.target
    systemd-mountfsd.socket
    systemd-nsresourced.socket
)
if [[ "${FLAVOR}" == "gaming-nvidia" ]]; then
    required_enabled+=(
        nvidia-device-nodes.service
        nvidia-suspend.service
        nvidia-resume.service
        nvidia-hibernate.service
        nvidia-suspend-then-hibernate.service
        nvidia-cdi-refresh.path
        nvidia-cdi-refresh.service
    )
fi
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
    incus.service
    incus.socket
    incus-startup.service
    incus-user.service
    incus-user.socket
    dnsmasq.service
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
# fedora-bootc clamps image mtimes to the epoch, so ignore timestamp-only drift.
rpm -V --nomtime bootc

required_user_links=(
    sockets.target.wants/pipewire.socket
    sockets.target.wants/pipewire-pulse.socket
    pipewire.service.wants/wireplumber.service
    graphical-session-pre.target.wants/xdg-user-dirs.service
    default.target.wants/oo7-daemon.service
    sockets.target.wants/p11-kit-server.socket
    sockets.target.wants/dbus.socket
    dbus.service
)
for rel in "${required_user_links[@]}"; do
    if [[ ! -L "/etc/systemd/user/${rel}" ]]; then
        echo "ERROR: missing global user unit symlink /etc/systemd/user/${rel}" >&2
        exit 1
    fi
done
if [[ "$(systemctl --global is-enabled tailscale-systray.service 2>/dev/null || true)" == "enabled" ]]; then
    echo "ERROR: tailscale-systray.service must not be globally enabled" >&2
    exit 1
fi

test -f /usr/share/homebrew.tar.zst
test ! -e /usr/lib/systemd/system-preset/01-homebrew.preset
grep -q '1000' /etc/profile.d/brew.sh
grep -q '60000' /etc/profile.d/brew.sh
grep -q '1000' /etc/profile.d/brew-bash-completion.sh
grep -q '\-O /home/linuxbrew/.linuxbrew' /etc/profile.d/brew-bash-completion.sh
grep -q '1000' /etc/profile.d/brew-zsh-completion.sh
grep -q '60000' /etc/profile.d/brew-zsh-completion.sh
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
test -x /usr/bin/flock
grep -qx 'd /run/gelatinous 0700 root root -' /usr/lib/tmpfiles.d/gelatinous-update.conf
grep -qE '^ExecStart=/usr/bin/flock .*--close .*--nonblock .*--conflict-exit-code 0 /run/gelatinous/update\.lock /usr/bin/uupd ' /usr/lib/systemd/system/uupd.service
grep -qE '^ExecStart=/usr/bin/flock .*--close .*--nonblock .*--conflict-exit-code 75 /run/gelatinous/update\.lock /usr/bin/uupd ' /usr/lib/systemd/system/uupd-manual.service
grep -qx 'RestartPreventExitStatus=75' /usr/lib/systemd/system/uupd-manual.service
grep -qE 'sudo /usr/bin/flock --close --nonblock --conflict-exit-code 75 /run/gelatinous/update\.lock' /usr/share/ublue-os/just/10-update.just
flock_test_file="$(mktemp)"
/usr/bin/flock --close "${flock_test_file}" sleep 2 &
flock_holder_pid=$!
sleep 0.2
set +e
/usr/bin/flock --close --nonblock --conflict-exit-code 75 "${flock_test_file}" true
flock_rc=$?
set -e
wait "${flock_holder_pid}" || true
rm -f "${flock_test_file}"
if [[ "${flock_rc}" -ne 75 ]]; then
    echo "ERROR: expected flock contention exit code 75, got ${flock_rc}" >&2
    exit 1
fi
command -v mokutil >/dev/null
test -s /usr/share/ublue-os/etc/pki/akmods/certs/akmods-ublue.der
ujust --list | grep -qE '(^|[[:space:]])enroll-secure-boot-key([[:space:]]|$)'
ujust --list | grep -qE '(^|[[:space:]])tailscale([[:space:]]|$)'
ujust tailscale cancel
ujust tailscale status | grep -qE '^tailscale state:[[:space:]]+[^[:space:]]+$'
ujust --list | grep -qE '(^|[[:space:]])incus([[:space:]]|$)'
ujust incus cancel
ujust incus status | grep -qE '^incus\.socket:[[:space:]]+enabled=no, active=no$'
getent group incus-admin >/dev/null
for bin in incus qemu-system-x86_64 qemu-img swtpm xorriso umoci virt-viewer remote-viewer; do
    command -v "${bin}" >/dev/null || { echo "ERROR: missing Incus/VM binary ${bin}" >&2; exit 1; }
done
test -x /usr/libexec/virtiofsd || { echo "ERROR: missing /usr/libexec/virtiofsd" >&2; exit 1; }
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

test -x /usr/libexec/gelatinous-greetd-config
test -x /usr/libexec/gelatinous-luks-guard
test -x /usr/libexec/gelatinous-migrate-f45-ids
test -x /usr/libexec/gelatinous-oem-handoff
test -x /usr/libexec/gelatinous-tpm2-reenroll
test -x /usr/bin/start-cosmic
test -f /etc/xdg/autostart/com.system76.CosmicInitialSetup.desktop
test -f /usr/lib/systemd/system/cosmic-greeter.service.d/10-gelatinous-session-config.conf
rpm -V cosmic-greeter
test ! -e /etc/greetd/cosmic-greeter-runtime.toml

cis_entry="$(getent passwd cosmic-initial-setup)"
IFS=: read -r cis_name _ cis_uid _ _ cis_home cis_shell <<<"${cis_entry}"
if [[ "${cis_name}" != "cosmic-initial-setup" || "${cis_uid}" -ge 1000 || "${cis_home}" != "/run/cosmic-initial-setup" || "${cis_shell}" != "/usr/bin/bash" ]]; then
    echo "ERROR: unexpected cosmic-initial-setup passwd entry '${cis_entry}'" >&2
    exit 1
fi
id -nG cosmic-initial-setup | grep -qw video
cryptsetup --version >/dev/null
command -v tpm2 >/dev/null
plymouth --help >/dev/null
fastfetch --version >/dev/null
/usr/bin/google-chrome-stable --version >/dev/null
test -x /usr/lib/opt/google/chrome/chrome
test -f /usr/lib/tmpfiles.d/gelatinous-google-chrome.conf
grep -qF '"google-chrome"' /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites
if grep -qF '"org.mozilla.firefox"' /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites; then
    echo "ERROR: CosmicAppList favorites still references missing org.mozilla.firefox" >&2
    exit 1
fi
tiling_defaults="/usr/share/cosmic/com.system76.CosmicSettings.WindowRules/v1/tiling_exception_defaults"
grep -qF '(appid: "^(chrome|chromium|chromium-browser|brave|msedge|vivaldi|opera)-nngceckbapebfimnlniiiahkandclblb-.*$", titles: [".*"]),' "${tiling_defaults}"
grep -qF 'com.system76.CosmicFilesDialog' "${tiling_defaults}"
grep -qF '"Steam"' "${tiling_defaults}"
python3 - "${tiling_defaults}" <<'PY'
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip()
if not (text.startswith("[") and text.endswith("]")):
    sys.exit(f"ERROR: {sys.argv[1]} must be a RON list enclosed in [...]")
PY
grep -qx 'MulticastDNS=resolve' /usr/lib/systemd/resolved.conf.d/10-gelatinous-mdns.conf
grep -qx 'connection\.mdns=1' /usr/lib/NetworkManager/conf.d/10-gelatinous-mdns.conf
grep -qx 'hostname-mode=none' /usr/lib/NetworkManager/conf.d/10-gelatinous-hostname.conf
grep -qx 'x-scheme-handler/https=google-chrome\.desktop' /etc/xdg/cosmic-mimeapps.list
grep -qx 'x-scheme-handler/https=google-chrome\.desktop' /etc/xdg/mimeapps.list
test -f /usr/lib/systemd/zram-generator.conf
test -f /usr/lib/tmpfiles.d/gelatinous-gssproxy.conf
command -v hostname >/dev/null
zenity --version >/dev/null
ping -V >/dev/null
test -L /usr/lib/systemd/system/sockets.target.wants/systemd-machined.socket
test -L /usr/lib/systemd/system/sockets.target.wants/systemd-importd.socket
test -L /usr/lib/systemd/user/sockets.target.wants/systemd-machined.socket
test -L /usr/lib/systemd/user/sockets.target.wants/systemd-importd.socket
grep -qE '^Q[[:space:]]+/var/lib/machines[[:space:]]+0700([[:space:]]|$)' /usr/lib/tmpfiles.d/systemd-nspawn.conf
test ! -e /var/lib/machines
test -f /usr/share/bash-completion/completions/machinectl
test -f /usr/share/zsh/site-functions/_machinectl
machinectl --version >/dev/null
systemd-nspawn --version >/dev/null
systemd-dissect --version >/dev/null
importctl --version >/dev/null
portablectl --version >/dev/null
TERM=xterm-256color clear >/dev/null
tput -T xterm-256color cols >/dev/null
ghostty +version >/dev/null
test -f /usr/share/terminfo/x/xterm-ghostty
test -f /usr/share/terminfo/g/ghostty
rpm -qf /usr/share/terminfo/x/xterm-ghostty | grep -q '^ghostty-'
test "$(env -i HOME=/nonexistent PATH=/usr/bin TERM=xterm-ghostty tput colors)" -eq 256
test "$(env -i HOME=/nonexistent PATH=/usr/bin TERM=ghostty tput colors)" -eq 256
infocmp -x -A /usr/share/terminfo xterm-ghostty | grep -q 'Sync='
openssl version >/dev/null
test -x /usr/bin/time && /usr/bin/time --version >/dev/null
for bin in getfattr setfattr avahi-browse avahi-resolve compsize ethtool bc tree mtr whois nc ncat parted; do
    command -v "${bin}" >/dev/null || { echo "ERROR: missing CLI tool ${bin}" >&2; exit 1; }
done
mtr_packet="$(command -v mtr-packet)"
getcap "${mtr_packet}" | grep -q 'cap_net_raw'
compgen -G '/usr/share/cracklib/pw_dict.pwd*' >/dev/null
printf '%s\n' 'Gelatinous-Test-Passw0rd!' | pwscore >/dev/null
test -f /usr/lib/tmpfiles.d/gelatinous-logrotate.conf
test -f /etc/mime.types
compgen -G '/usr/lib64/sane/libsane-*.so*' >/dev/null
test -f /usr/lib64/spa-0.2/libcamera/libspa-libcamera.so
test -f /usr/lib64/libcamera/ipa/ipa_soft_simple.so
getent passwd pcscd >/dev/null
ldconfig_cache_64="$(ldconfig -p)"
for lib in \
    libatomic.so.1 \
    libcrypt.so.1 \
    libnsl.so.1 \
    libquadmath.so.0 \
    libitm.so.1 \
    libGLESv2.so.2 \
    libaio.so.1 \
    liburing.so.2 \
    libnuma.so.1 \
    libdw.so.1 \
    libXss.so.1 \
    libtinfo.so.5 \
    libGLU.so.1; do
    test -e "/usr/lib64/${lib}" || { echo "ERROR: missing runtime library /usr/lib64/${lib}" >&2; exit 1; }
    grep -qF "${lib}" <<<"${ldconfig_cache_64}" || {
        echo "ERROR: ${lib} missing from ldconfig cache" >&2
        exit 1
    }
done
python --version >/dev/null
g++ --version >/dev/null
make --version >/dev/null
ld --version >/dev/null
patch --version >/dev/null
buildah --version >/dev/null
jq --version >/dev/null
sqlite3 --version >/dev/null
man --version >/dev/null
opensc-tool -i >/dev/null
command -v pkcs11-tool >/dev/null
playerctl --version >/dev/null
update-crypto-policies --show >/dev/null
command -v nmtui >/dev/null
command -v tailscaled >/dev/null
tailscale version >/dev/null
ts_ver="$(rpm -q --qf '%{VERSION}\n' tailscale)"
ts_rel="$(rpm -q --qf '%{RELEASE}\n' tailscale)"
if [[ "${ts_rel}" == *.fc[0-9]* ]]; then
    echo "ERROR: tailscale must be installed from upstream pkgs.tailscale.com, got ${ts_ver}-${ts_rel}" >&2
    exit 1
fi
python3 - "${ts_ver}" <<'PY'
import sys

def parse_ver(v: str) -> tuple[int, ...]:
    return tuple(int(part) for part in v.split("."))

actual = parse_ver(sys.argv[1])
minimum = (1, 106, 6)
if actual < minimum:
    sys.exit(f"ERROR: tailscale {sys.argv[1]} is older than minimum patched version 1.106.6")
PY
command -v lvm >/dev/null
lvm help >/dev/null

dev_tmp="$(mktemp -d)"
cat > "${dev_tmp}/atomic_test.c" <<'C'
#include <stdatomic.h>
int main(void) {
    _Atomic __int128 x = 0;
    return (int)atomic_fetch_add(&x, 1);
}
C
gcc -O2 "${dev_tmp}/atomic_test.c" -Wl,--no-as-needed -latomic -o "${dev_tmp}/atomic_test"
ldd_atomic="$(ldd "${dev_tmp}/atomic_test")"
grep -qF 'libatomic.so.1' <<<"${ldd_atomic}" || {
    echo "ERROR: atomic_test did not resolve libatomic.so.1:" >&2
    echo "${ldd_atomic}" >&2
    exit 1
}
"${dev_tmp}/atomic_test"
python3 -m venv "${dev_tmp}/venv"
"${dev_tmp}/venv/bin/pip" --version >/dev/null
rm -rf "${dev_tmp}"
for f in \
    /usr/libexec/oo7-daemon \
    /usr/libexec/oo7-daemon-login \
    /usr/libexec/oo7-portal \
    /usr/lib64/security/pam_oo7.so \
    /usr/bin/oo7-cli \
    /usr/bin/git-credential-oo7 \
    /usr/share/xdg-desktop-portal/portals/oo7-portal.portal \
    /usr/share/dbus-1/services/org.freedesktop.secrets.service \
    /usr/lib/systemd/user/dbus-org.freedesktop.secrets.service \
    /usr/lib/systemd/user/dbus-org.freedesktop.impl.portal.desktop.oo7.service \
    /usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.oo7.service \
    /usr/lib/systemd/user/oo7-daemon.service \
    /usr/lib/systemd/user/oo7-portal.service; do
    test -e "${f}" || { echo "ERROR: missing oo7 artifact ${f}" >&2; exit 1; }
done
oo7-cli --version >/dev/null
grep -q 'pam_oo7\.so' /etc/pam.d/greetd
test ! -e /etc/cron.daily/google-chrome
test -f /etc/fastfetch/config.jsonc
test -f /usr/share/glos/fastfetch-logo.txt
for sz in 48x48 96x96 256x256; do
    test -f "/usr/share/icons/hicolor/${sz}/apps/glos-logo.png"
done
test -f /usr/share/pixmaps/system-logo-white.png
test -f /usr/share/pixmaps/faces/pop-robot.png
test -f /usr/share/plymouth/themes/spinner/watermark.png
grep -q '/run/cosmic-initial-setup/.config/cosmic/com.system76.CosmicComp/v1/autotile' /usr/lib/tmpfiles.d/gelatinous-cosmic-initial-setup.conf
grep -qF 'tailscale configure systray --enable-startup=freedesktop' /usr/libexec/gelatinous-oem-handoff
grep -qE 'tailscale .*set --operator=' /usr/libexec/gelatinous-oem-handoff
command -v wpa_supplicant >/dev/null
command -v iw >/dev/null
test -f /usr/share/dbus-1/system-services/fi.w1.wpa_supplicant1.service
test -f /usr/lib/firmware/regulatory.db
compgen -G '/usr/lib64/NetworkManager/*/libnm-device-plugin-wifi.so' >/dev/null
compgen -G '/usr/lib64/NetworkManager/*/libnm-device-plugin-bluetooth.so' >/dev/null
compgen -G '/usr/lib64/NetworkManager/*/libnm-device-plugin-wwan.so' >/dev/null

test -L /etc/os-release
test "$(readlink /etc/os-release)" = "../usr/lib/os-release"
python3 - "${FLAVOR}" <<'PY'
import pathlib, sys
flavor = sys.argv[1]
parsed = {}
for line in pathlib.Path("/usr/lib/os-release").read_text(encoding="utf-8").splitlines():
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    parsed[k] = v.strip().strip('"')
variant = {
    "work": "COSMIC Work",
    "gaming": "COSMIC Gaming",
    "gaming-nvidia": "COSMIC Gaming NVIDIA",
}[flavor]
want = {
    "NAME": "Gelatinous OS",
    "PRETTY_NAME": f"Gelatinous OS ({variant})",
    "VARIANT_ID": flavor,
    "IMAGE_ID": f"gelatinous-{flavor}",
    "HOME_URL": "https://github.com/kll/glos",
    "BUG_REPORT_URL": "https://github.com/kll/glos/issues",
    "VENDOR_URL": "https://github.com/kll/glos",
    "DEFAULT_HOSTNAME": "gelatinous",
    "LOGO": "glos-logo",
    "ID": "fedora",
    "VERSION_ID": "45",
    "CPE_NAME": "cpe:/o:fedoraproject:fedora:45",
}
for k, v in want.items():
    if parsed.get(k) != v:
        sys.exit(f"ERROR: /usr/lib/os-release {k}={parsed.get(k)!r} (expected {v!r})")
if not parsed.get("VERSION_ID", "").isdigit():
    sys.exit(f"ERROR: /usr/lib/os-release VERSION_ID must be numeric, got {parsed.get('VERSION_ID')!r}")
PY
echo "Contract check 3/6 OK: systemd presets, initial-setup/Wi-Fi/LUKS/TPM2 plumbing, os-release branding, brew UID guards, Flathub, uupd, ujust, and base kargs verified."

# 4. SELinux policy labels and /usr/{bin,lib,lib64} modes.
test -x /usr/bin/zsh
zsh --version >/dev/null
test -f /etc/skel/.zshrc
test -f /etc/profile.d/gelatinous-aliases.sh
test -f /etc/profile.d/nano-default-editor.sh
test -f /etc/profile.d/bash-color-prompt.sh
env -i HOME=/nonexistent PATH=/usr/bin:/usr/sbin /usr/bin/zsh -ic 'alias ll' | grep -q 'ls -la'
env -i HOME=/nonexistent PATH=/usr/bin:/usr/sbin /usr/bin/zsh -lc 'test "${EDITOR:-}" = "/usr/bin/nano"'
grep -qx '/usr/bin/zsh' /etc/shells
grep -qx '/bin/zsh' /etc/shells
grep -qx 'HOME=/var/home' /etc/default/useradd
grep -qx 'SHELL=/usr/bin/zsh' /etc/default/useradd
test ! -e /etc/default/useradd-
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
check_ctx dir /var/lib/machines systemd_machined_var_lib_t
check_ctx dir /var/lib/logrotate logrotate_var_lib_t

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
verify_kernel_rpm() {
    local drift rc=0
    # fedora-bootc clamps image mtimes to the epoch, so ignore timestamp-only drift.
    drift=$(rpm -V --nomtime "$krpm") || rc=$?
    if (( rc != 0 )) && [[ -z "$drift" ]]; then return "$rc"; fi
    # OGC omits %ghost on the removed /boot HMAC. Only the byte-verified
    # replacement vmlinuz may otherwise change in size, digest and mtime.
    drift=$(awk -v k="/lib/modules/$kver/vmlinuz" -v signed="$signed" -v flavor="$FLAVOR" '
        flavor != "work" && $1 == "missing" && $2 ~ /^\/boot\/\.vmlinuz-.*\.hmac$/ {next}
        signed && $1 ~ /^[S.][.]5[.][.][.][.][T.][.]$/ && ($2 == k || $2 == "/usr" k) {next}
        {print}
    ' <<< "$drift")
    if [[ -n "$drift" ]]; then
        echo "ERROR: unexpected $krpm RPM drift: $drift" >&2
        exit 1
    fi
}

vmlinuz="/usr/lib/modules/${kver}/vmlinuz"
kconfig="/usr/lib/modules/${kver}/config"
initramfs="/usr/lib/modules/${kver}/initramfs.img"

test -f "${vmlinuz}"
test -f "${kconfig}"
grep -Eq "^CONFIG_USB_APPLEDISPLAY=[ym]$" "$kconfig"
for sym in VHOST_NET VHOST_VSOCK BRIDGE VETH MACVLAN TUN IO_URING KVM KVM_AMD KVM_INTEL NF_TABLES NFT_CT NFT_NAT NFT_MASQ BTRFS_FS FS_VERITY USER_NS; do
    grep -Eq "^CONFIG_${sym}=[ym]$" "$kconfig" || {
        echo "ERROR: ${kconfig} missing CONFIG_${sym}=y|m" >&2
        exit 1
    }
done
modinfo -k "$kver" appledisplay >/dev/null
grep -Eq "^CONFIG_LEDS_USER=[ym]$" "$kconfig"
grep -qx CONFIG_HIDRAW=y "$kconfig"
modinfo -k "$kver" uleds >/dev/null
test -x /usr/bin/python3
test -x /usr/libexec/gelatinous-via-backlight
test -s /usr/lib/udev/rules.d/90-gelatinous-via-backlight.rules
grep -qx uleds /usr/lib/modules-load.d/gelatinous-via.conf
test -x /usr/libexec/gelatinous-apple-cinema-bind
test -s /usr/lib/udev/rules.d/90-gelatinous-apple-cinema.rules
ujust --list | grep -w backlight-info
test -f "${initramfs}"

modules="$(lsinitrd -m "${initramfs}")"
for mod in btrfs ostree bootc virtiofs crypt systemd-cryptsetup tpm2-tss plymouth; do
    if ! grep -qx "${mod}" <<<"${modules}"; then
        echo "ERROR: ${initramfs} missing dracut module '${mod}'" >&2
        exit 1
    fi
done
if grep -qxE 'lvm|lvmmerge|lvmthinpool-monitor' <<<"${modules}"; then
    echo "ERROR: ${initramfs} unexpectedly includes LVM dracut module(s)" >&2
    exit 1
fi

listing="$(lsinitrd "${initramfs}")"
for pat in '(^| )usr/lib64/cryptsetup/libcryptsetup-token-systemd-tpm2\.so$' '(^| )usr/lib64/libtss2-esys\.so'; do
    if ! grep -Eq "${pat}" <<<"${listing}"; then
        echo "ERROR: ${initramfs} missing expected TPM2 library pattern '${pat}'" >&2
        exit 1
    fi
done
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
grep -Eq '(^| )usr/share/plymouth/themes/spinner/watermark\.png$' <<<"${listing}" || {
    echo "ERROR: ${initramfs} missing Gelatinous OS Plymouth watermark" >&2
    exit 1
}
for vendor in AuthenticAMD GenuineIntel; do
    grep -q "kernel/x86/microcode/${vendor}\.bin" <<<"${listing}" || {
        echo "ERROR: ${initramfs} missing ${vendor} early microcode" >&2
        exit 1
    }
done
# Capture lsinitrd output first so grep -q closing the pipe early cannot trigger SIGPIPE under pipefail.
initrd_release="$(lsinitrd -f usr/lib/initrd-release "${initramfs}")"
grep -qxF 'DEFAULT_HOSTNAME="gelatinous"' <<<"${initrd_release}" || {
    echo "ERROR: ${initramfs} usr/lib/initrd-release missing DEFAULT_HOSTNAME=\"gelatinous\"" >&2
    printf '%s\n' "${initrd_release}" >&2
    exit 1
}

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
    verify_kernel_rpm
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
else
    test -s /usr/lib/gelatinous/ogc-kernel-release
    ogc_release="$(cat /usr/lib/gelatinous/ogc-kernel-release)"
    if [[ "${kver}" != "${ogc_release}" ]]; then
        echo "ERROR: /usr/lib/modules tree '${kver}' does not match ogc-kernel-release '${ogc_release}'" >&2
        exit 1
    fi
    if [[ ! "${kver}" =~ -ogc[0-9]+(\.[0-9]+)?\.fc45\.x86_64$ ]]; then
        echo "ERROR: expected OGC kernel version matching *-ogc*.fc45.x86_64, got '${kver}'" >&2
        exit 1
    fi

    krpm="$(rpm -qf "${vmlinuz}")"
    if [[ "${krpm}" != kernel-core-* ]]; then
        echo "ERROR: expected vmlinuz owned by kernel-core-*, got '${krpm}'" >&2
        exit 1
    fi
    verify_kernel_rpm
    rpm -qi "${krpm}" | grep -Eq '^Vendor\s*:.*OGC' || {
        echo "ERROR: ${krpm} Vendor does not identify OGC" >&2
        exit 1
    }

    expected_cert=/usr/share/ublue-os/etc/pki/akmods/certs/akmods-ublue.der
    if [[ "$signed" == 1 ]]; then expected_cert=/tmp/signed/gelatinous.der; fi
    python3 - "${vmlinuz}" "$expected_cert" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
cert_der = open(sys.argv[2], "rb").read()
if cert_der[:2] != b"\x30\x82":
    sys.exit(f"ERROR: {sys.argv[2]} is not a valid DER X.509 certificate")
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
if sec_size <= 8 or cert_der not in data[sec_off + 8:sec_off + sec_size]:
    sys.exit(f"ERROR: vmlinuz PE signature does not embed {sys.argv[2]}")
PY

    for sym in \
        FW_LOADER_COMPRESS FW_LOADER_COMPRESS_XZ FW_LOADER_COMPRESS_ZSTD \
        MODULE_COMPRESS MODULE_COMPRESS_XZ \
        SCHED_CLASS_EXT NTSYNC ANDROID_BINDERFS IA32_EMULATION \
        BPF_LSM MEMCG PSI TRANSPARENT_HUGEPAGE LRU_GEN AMD_PMC ZRAM \
        BTRFS_FS FS_VERITY EROFS_FS VIRTIO_FS \
        SECURITY_SELINUX SECURITY_YAMA SECURITY_LANDLOCK SECURITY_LOCKDOWN_LSM \
        NF_TABLES NFT_CT NFT_NAT NFT_MASQ NFT_REJECT NFT_COMPAT WIREGUARD \
        DRM_SIMPLEDRM DRM_I915 DRM_AMDGPU DRM_XE \
        SND_HDA_GENERIC SND_HDA_CODEC_REALTEK SND_HDA_CODEC_HDMI SND_SOC_SOF_PCI SND_SOC_AMD_ACP6x \
        I2C_HID_ACPI HID_MULTITOUCH \
        MT7921E RTW88_CORE RTW89_CORE ATH10K_PCI ATH11K ATH12K BT_MTK \
        KVM_AMD KVM_INTEL USB4 CGROUP_BPF USER_NS; do
        grep -Eq "^CONFIG_${sym}=(y|m)$" "${kconfig}" || {
            echo "ERROR: ${kconfig} missing CONFIG_${sym}" >&2
            exit 1
        }
    done
    if grep -qx 'CONFIG_CGROUP_DEBUG=y' "${kconfig}"; then
        echo "ERROR: ${kconfig} unexpectedly has CONFIG_CGROUP_DEBUG=y" >&2
        exit 1
    fi

    for req_bin in /usr/bin/gamescope /usr/bin/gamemoderun /usr/bin/mangohud /usr/bin/steam /usr/bin/vulkaninfo; do
        test -x "${req_bin}" || { echo "ERROR: missing gaming executable ${req_bin}" >&2; exit 1; }
    done
    test -f /usr/share/vulkan/implicit_layer.d/MangoHud.x86.json
    test -x /usr/lib/steam/bin_steamdeps.py
    test -f /etc/ld.so.conf.d/00-i386-linux-gnu.conf
    ldconfig_cache="$(ldconfig -p)"
    grep -q '/usr/lib/i386-linux-gnu/' <<<"${ldconfig_cache}" || {
        echo "ERROR: /usr/lib/i386-linux-gnu missing from ldconfig cache" >&2
        exit 1
    }
    for lib in libGL.so.1 libEGL.so.1 libvulkan.so.1 libvulkan_radeon.so libX11.so.6 libXtst.so.6 libpipewire-0.3.so.0 libgtk-x11-2.0.so.0 libbz2.so.1.0 mangohud/libMangoHud.so; do
        ld_out="$(/usr/lib/ld-linux.so.2 --list "/usr/lib/i386-linux-gnu/${lib}" 2>&1)"
        if grep -q "not found" <<<"${ld_out}"; then
            echo "ERROR: unresolved 32-bit dependencies for ${lib}:" >&2
            grep "not found" <<<"${ld_out}" >&2
            exit 1
        fi
    done

    if [[ "${FLAVOR}" == "gaming" ]]; then
        for absent in \
            /usr/bin/nvidia-smi \
            /usr/bin/nvidia-ctk \
            /usr/lib/gelatinous/nvidia-driver-version \
            "/usr/lib/modules/${kver}/extra/nvidia"; do
            if [[ -e "${absent}" ]]; then
                echo "ERROR: unexpected NVIDIA artifact on gaming flavor: ${absent}" >&2
                exit 1
            fi
        done
    else
        test -s /usr/lib/gelatinous/nvidia-driver-version
        nv_ver="$(cat /usr/lib/gelatinous/nvidia-driver-version)"
        if compgen -G "/usr/lib/modules/${kver}/extra/nvidia/*.ko" >/dev/null; then
            echo "ERROR: unexpected uncompressed .ko modules under /usr/lib/modules/${kver}/extra/nvidia" >&2
            exit 1
        fi
        for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
            test -f "/usr/lib/modules/${kver}/extra/nvidia/${mod}.ko.xz" || {
                echo "ERROR: missing /usr/lib/modules/${kver}/extra/nvidia/${mod}.ko.xz" >&2
                exit 1
            }
            vermagic="$(modinfo -k "${kver}" -F vermagic "${mod}")"
            if [[ "${vermagic}" != "${kver} "* ]]; then
                echo "ERROR: ${mod} vermagic '${vermagic}' does not match '${kver}'" >&2
                exit 1
            fi
            got_nv_ver="$(modinfo -k "${kver}" -F version "${mod}")"
            if [[ "${got_nv_ver}" != "${nv_ver}" ]]; then
                echo "ERROR: ${mod} version '${got_nv_ver}' does not match '${nv_ver}'" >&2
                exit 1
            fi
            got_signer="$(modinfo -k "${kver}" -F signer "${mod}")"
            if [[ -z "$got_signer" || ( "$signed" == 0 && "$got_signer" != "ublue kernel" ) ]]; then
                echo "ERROR: ${mod} unexpected signer '${got_signer}'" >&2
                exit 1
            fi
        done
        modprobe_mode="$(stat -c '%a' /usr/bin/nvidia-modprobe)"
        if [[ "${modprobe_mode}" != "755" ]]; then
            echo "ERROR: expected /usr/bin/nvidia-modprobe mode 755 (non-setuid), got '${modprobe_mode}'" >&2
            exit 1
        fi
        test -x /usr/bin/nvidia-smi
        test -x /usr/bin/nvidia-ctk
        nvidia-ctk --version >/dev/null
        for req_nv in \
            /usr/lib64/dri/nvidia_drv_video.so \
            /usr/lib64/libGLX_nvidia.so.0 \
            /usr/lib64/libEGL_nvidia.so.0 \
            /usr/share/glvnd/egl_vendor.d/10_nvidia.json \
            /usr/share/vulkan/icd.d/nvidia_icd.json \
            /usr/share/vulkan/implicit_layer.d/nvidia_layers.json \
            /usr/share/vulkansc/icd.d/nvidia_icd_vksc.json \
            /usr/share/dbus-1/system.d/nvidia-dbus.conf; do
            test -f "${req_nv}" || { echo "ERROR: missing NVIDIA artifact ${req_nv}" >&2; exit 1; }
        done
        compgen -G "/usr/lib/firmware/nvidia/${nv_ver}/*.bin" >/dev/null || {
            echo "ERROR: missing NVIDIA GSP firmware under /usr/lib/firmware/nvidia/${nv_ver}" >&2
            exit 1
        }
        rpm -V libglvnd libglvnd-egl libglvnd-glx libglvnd-gles mesa-libGL
        test ! -e /usr/lib/libGL.so.1
        if grep -qE '=> /lib/libGL[.]so' <<<"${ldconfig_cache}"; then
            echo "ERROR: unexpected /lib/libGL.so* entry in ldconfig cache" >&2
            exit 1
        fi
        for lib32 in /usr/lib/i386-linux-gnu/libGLX_nvidia.so.0 /usr/lib/i386-linux-gnu/libEGL_nvidia.so.0; do
            ld_out="$(/usr/lib/ld-linux.so.2 --list "${lib32}" 2>&1)"
            if grep -q "not found" <<<"${ld_out}"; then
                echo "ERROR: unresolved 32-bit dependencies for ${lib32}:" >&2
                grep "not found" <<<"${ld_out}" >&2
                exit 1
            fi
        done
    fi
fi
echo "Contract check 5/6 OK: kernel (${kver}), initramfs, EFI chain, and ${FLAVOR} flavor invariants verified."

# 6. Build-residue / leak gates and bootc lint.
repos="$(find /etc/yum.repos.d -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)"
if [[ -n "${repos}" ]]; then
    echo "ERROR: unexpected /etc/yum.repos.d contents:" >&2
    echo "${repos}" >&2
    exit 1
fi
if [[ -e /etc/pki/rpm-gpg/RPM-GPG-KEY-tailscale ]]; then
    echo "ERROR: build-only /etc/pki/rpm-gpg/RPM-GPG-KEY-tailscale leaked into image" >&2
    exit 1
fi
if [[ -e /etc/pki/rpm-gpg/RPM-GPG-KEY-ghostty ]]; then
    echo "ERROR: build-only /etc/pki/rpm-gpg/RPM-GPG-KEY-ghostty leaked into image" >&2
    exit 1
fi
leaked_keys="$(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | grep -iE '^gpg-pubkey-(c95b321b|eb4c1bfd|2596a99e|2defb319)' || true)"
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
# Unit verification creates /run/systemd state in this disposable container.
systemd-analyze verify --man=no bootc-finalize-staged.service tmp.mount gelatinous-migrate-f45-ids.service
systemd-analyze verify gelatinous-apple-cinema-bind.service gelatinous-via-backlight@hidraw0.service
echo "Contract check 6/6 OK: repo/pubkey hygiene, /boot & /etc/machine-id cleanup, and bootc lint passed."
EOF

echo "All container contract tests passed for ${IMAGE_REF} (${FLAVOR})."
