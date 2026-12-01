#!/usr/bin/env bash
set -euo pipefail

# Opt-in SSH for local VM verification only (never enabled by default).
if [[ "${ENABLE_SSHD:-0}" == "1" ]]; then
    sed -i 's/^disable sshd\.service$/enable sshd.service/' \
        /usr/lib/systemd/system-preset/85-gelatinous-desktop.preset
    grep -qx 'enable sshd.service' \
        /usr/lib/systemd/system-preset/85-gelatinous-desktop.preset
fi

# Mask bootc's background updater in /usr/lib as well as /etc so updates stay
# under uupd even across 3-way /etc merges.
ln -sf /dev/null /usr/lib/systemd/system/bootc-fetch-apply-updates.timer
ln -sf /dev/null /usr/lib/systemd/system/bootc-fetch-apply-updates.service
rm -f /usr/lib/systemd/system/*.wants/bootc-fetch-apply-updates.* \
      /etc/systemd/system/*.wants/bootc-fetch-apply-updates.*
systemctl mask bootc-fetch-apply-updates.timer bootc-fetch-apply-updates.service

systemctl preset-all
systemctl set-default graphical.target

# Verify system preset results.
required_enabled=(
    cosmic-greeter.service
    cosmic-greeter-daemon.service
    accounts-daemon.service
    power-profiles-daemon.service
    upower.service
    systemd-resolved.service
    NetworkManager.service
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

required_disabled=(
    greetd.service
    brew-update.timer
    brew-upgrade.timer
    flatpak-add-fedora-repos.service
)
for unit in "${required_disabled[@]}"; do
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

# Verify base desktop tooling (Homebrew archive, UID guard, Flathub remote, uupd, ujust).
test -f /usr/share/homebrew.tar.zst
grep -q 'id -u.*-ge 1000' /etc/profile.d/brew.sh
test -f /etc/flatpak/remotes.d/flathub.flatpakrepo
grep -qx 'DeployCollectionID=org.flathub.Stable' /etc/flatpak/remotes.d/flathub.flatpakrepo
uupd --version >/dev/null
ujust --list >/dev/null

dm_target="$(readlink -f /etc/systemd/system/display-manager.service || true)"
if [[ "${dm_target}" != "/usr/lib/systemd/system/cosmic-greeter.service" ]]; then
    echo "ERROR: display-manager.service points to '${dm_target}', expected cosmic-greeter.service" >&2
    exit 1
fi

# Apply desktop user presets (overrides Hummingbird 99-default-disable).
systemctl --global preset-all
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
        echo "ERROR: expected global user unit symlink /etc/systemd/user/${rel}" >&2
        exit 1
    fi
done

# Verify EFI boot chain under /usr/lib/efi (shim and package-owned GRUB must share EFI vendor).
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
        echo "ERROR: ${owned} does not carry prefix /EFI/${vendor}" >&2
        exit 1
    fi
    echo "EFI chain OK: ${shim} -> ${owned}"
done

# Rebuild and validate SELinux policy and home/greeter labels.
grep -qx 'HOME=/home' /etc/default/useradd
semodule -n -B

homedirs=/etc/selinux/targeted/contexts/files/file_contexts.homedirs
shipped="$(mktemp)"
cp -a "${homedirs}" "${shipped}"
semodule -N --refresh
if ! cmp -s "${shipped}" "${homedirs}"; then
    echo "ERROR: semodule -N --refresh changed ${homedirs}" >&2
    diff -u "${shipped}" "${homedirs}" | head -n 20 >&2 || true
    rm -f "${shipped}"
    exit 1
fi
rm -f "${shipped}"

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
    echo "SELinux label OK: ${path} -> ${got}"
}

check_ctx dir /var/home home_root_t
check_ctx dir /var/home/someone user_home_dir_t
check_ctx dir /var/home/linuxbrew user_home_dir_t
check_ctx any /usr/bin/greetd xdm_exec_t
check_ctx any /var/lib/cosmic-greeter xdm_var_lib_t
