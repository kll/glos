#!/usr/bin/env bash
set -euo pipefail

# Opt-in SSH for local VM verification only (never enabled by default).
if [[ "${ENABLE_SSHD:-0}" == "1" ]]; then
    sed -i 's/^disable sshd\.service$/enable sshd.service/' \
        /usr/lib/systemd/system-preset/85-gelatinous-desktop.preset
    grep -qx 'enable sshd.service' \
        /usr/lib/systemd/system-preset/85-gelatinous-desktop.preset
fi

systemctl preset-all

# Mask Hummingbird's serial-getty@ttyS0 (triggered by base console=ttyS0 karg)
# in both /etc and /usr/lib so it does not spam EIO on desktop hardware.
# Run after preset-all so preset-all does not remove the /etc mask symlink.
systemctl mask serial-getty@ttyS0.service
ln -sf /dev/null /usr/lib/systemd/system/serial-getty@ttyS0.service
rm -f /usr/lib/systemd/system/*.wants/serial-getty@ttyS0.service \
      /etc/systemd/system/*.wants/serial-getty@ttyS0.service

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
)
for unit in "${required_enabled[@]}"; do
    state="$(systemctl is-enabled "${unit}" || true)"
    if [[ "${state}" != "enabled" ]]; then
        echo "ERROR: expected ${unit} to be enabled, got '${state}'" >&2
        exit 1
    fi
done

if greetd_state="$(systemctl is-enabled greetd.service 2>/dev/null)"; then
    if [[ "${greetd_state}" == "enabled" ]]; then
        echo "ERROR: greetd.service must stay disabled (cosmic-greeter.service runs greetd)" >&2
        exit 1
    fi
fi

dm_target="$(readlink -f /etc/systemd/system/display-manager.service || true)"
if [[ "${dm_target}" != "/usr/lib/systemd/system/cosmic-greeter.service" ]]; then
    echo "ERROR: display-manager.service points to '${dm_target}', expected cosmic-greeter.service" >&2
    exit 1
fi

# Enable core desktop user units globally (overrides Hummingbird 99-default-disable).
for unit in pipewire.socket pipewire-pulse.socket wireplumber.service xdg-user-dirs.service; do
    systemctl --global enable "${unit}"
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
check_ctx any /usr/bin/greetd xdm_exec_t
check_ctx any /var/lib/cosmic-greeter xdm_var_lib_t
