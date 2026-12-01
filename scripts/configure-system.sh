#!/usr/bin/env bash
set -euo pipefail

# Drop brew image's 01-homebrew.preset so 85-gelatinous-desktop.preset owns
# brew-setup.service and keeps brew-update/brew-upgrade timers disabled.
rm -f /usr/lib/systemd/system-preset/01-homebrew.preset

# Opt-in SSH for local VM verification only (never enabled by default).
if [[ "${ENABLE_SSHD:-0}" == "1" ]]; then
    sed -i 's/^disable sshd\.service$/enable sshd.service/' \
        /usr/lib/systemd/system-preset/85-gelatinous-desktop.preset
    grep -qx 'enable sshd.service' \
        /usr/lib/systemd/system-preset/85-gelatinous-desktop.preset
fi

systemctl preset-all
systemctl set-default graphical.target

# Mask bootc's background updater in /etc so updates stay under uupd while keeping
# /usr/lib/systemd/system/ RPM-owned (rpm -V bootc clean) and preserving unmaskability.
rm -f /etc/systemd/system/*.wants/bootc-fetch-apply-updates.*
systemctl mask bootc-fetch-apply-updates.timer bootc-fetch-apply-updates.service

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
rpm -V bootc

# Verify base desktop tooling (Homebrew archive, UID guards, Flathub remote, uupd, ujust).
test -f /usr/share/homebrew.tar.zst
test -f /etc/flatpak/remotes.d/flathub.flatpakrepo
grep -qx 'DeployCollectionID=org.flathub.Stable' /etc/flatpak/remotes.d/flathub.flatpakrepo
uupd --version >/dev/null
uupd config-dump >/dev/null
ujust --list >/dev/null
ujust toggle-updates cancel

verify_brew_uid_guards() {
    if [[ -e /var/home/linuxbrew ]]; then
        echo "ERROR: unexpected /var/home/linuxbrew exists during build" >&2
        exit 1
    fi

    local guard_tmp trace_log
    guard_tmp="$(mktemp -d /tmp/brew-guard-test.XXXXXX)"
    trace_log="${guard_tmp}/trace.log"
    cleanup_brew_guard_test() {
        rm -rf /var/home/linuxbrew "${guard_tmp:-}"
    }
    trap cleanup_brew_guard_test RETURN

    chmod 0777 "${guard_tmp}"
    : > "${trace_log}"
    chmod 0666 "${trace_log}"

    mkdir -p /var/home/linuxbrew/.linuxbrew/bin \
        /var/home/linuxbrew/.linuxbrew/etc/bash_completion.d \
        /var/home/linuxbrew/.linuxbrew/Homebrew/completions/bash
    chmod 0755 /var/home /var/home/linuxbrew /var/home/linuxbrew/.linuxbrew \
        /var/home/linuxbrew/.linuxbrew/bin /var/home/linuxbrew/.linuxbrew/etc \
        /var/home/linuxbrew/.linuxbrew/etc/bash_completion.d \
        /var/home/linuxbrew/.linuxbrew/Homebrew \
        /var/home/linuxbrew/.linuxbrew/Homebrew/completions \
        /var/home/linuxbrew/.linuxbrew/Homebrew/completions/bash
    : > /var/home/linuxbrew/.linuxbrew/Homebrew/completions/bash/brew
    chmod 0644 /var/home/linuxbrew/.linuxbrew/Homebrew/completions/bash/brew

    cat > /var/home/linuxbrew/.linuxbrew/bin/brew <<EOF
#!/usr/bin/env bash
printf 'brew:%s:%s\n' "\$(id -u)" "\$*" >> "${trace_log}"
case "\${1:-}" in
    shellenv)
        echo 'export HOMEBREW_PREFIX="/home/linuxbrew/.linuxbrew"'
        echo 'export PATH="/home/linuxbrew/.linuxbrew/bin:\$PATH"'
        ;;
    completions)
        if [[ "\${2:-}" == "link" ]]; then
            ln -sf /home/linuxbrew/.linuxbrew/Homebrew/completions/bash/brew /home/linuxbrew/.linuxbrew/etc/bash_completion.d/brew
        fi
        ;;
esac
EOF
    chmod 0755 /var/home/linuxbrew/.linuxbrew/bin/brew

    cat > /var/home/linuxbrew/.linuxbrew/etc/bash_completion.d/probe.sh <<EOF
printf 'comp:%s\n' "\$(id -u)" >> "${trace_log}"
EOF
    chmod 0644 /var/home/linuxbrew/.linuxbrew/etc/bash_completion.d/probe.sh
    chown -R 1000:1000 /var/home/linuxbrew

    # UID 0 (root) and UID 65534 (nobody) must never invoke brew or source completions.
    # Set PS1 inside bash -c because non-interactive bash clears inherited PS1 on startup.
    env -i PATH=/usr/bin:/usr/sbin /bin/sh -c '. /etc/profile.d/brew.sh && test -z "${HOMEBREW_PREFIX:-}"'
    env -i PATH=/usr/bin:/usr/sbin /bin/bash -c 'PS1="$ "; . /etc/profile.d/brew-bash-completion.sh && test -z "${BREW_BASH_COMPLETION:-}"'
    setpriv --reuid=65534 --regid=65534 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/sh -c '. /etc/profile.d/brew.sh && test -z "${HOMEBREW_PREFIX:-}"'
    setpriv --reuid=65534 --regid=65534 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/bash -c 'PS1="$ "; . /etc/profile.d/brew-bash-completion.sh && test -z "${BREW_BASH_COMPLETION:-}"'
    if [[ -s "${trace_log}" ]]; then
        echo "ERROR: root/nobody triggered Homebrew profile hooks:" >&2
        cat "${trace_log}" >&2
        exit 1
    fi

    # Non-owner human UID 1001 gets PATH + completions sourced, without running completions link.
    setpriv --reuid=1001 --regid=1001 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/sh -c '
        . /etc/profile.d/brew.sh
        test "${HOMEBREW_PREFIX:-}" = "/home/linuxbrew/.linuxbrew"
        case ":${PATH}:" in
            *":/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:"*) ;;
            *) exit 1 ;;
        esac
    '
    setpriv --reuid=1001 --regid=1001 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/bash -c '
        PS1="$ "
        . /etc/profile.d/brew-bash-completion.sh
        test "${BREW_BASH_COMPLETION:-}" = "1"
    '
    grep -qx 'comp:1001' "${trace_log}"
    if grep -q 'completions' "${trace_log}"; then
        echo "ERROR: non-owner UID 1001 unexpectedly invoked brew completions link" >&2
        exit 1
    fi

    # Owner human UID 1000 runs brew completions link and sources completions.
    setpriv --reuid=1000 --regid=1000 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/bash -c '
        PS1="$ "
        . /etc/profile.d/brew-bash-completion.sh
        test "${BREW_BASH_COMPLETION:-}" = "1"
    '
    grep -qx 'brew:1000:completions link' "${trace_log}"
    grep -qx 'comp:1000' "${trace_log}"
    test -L /var/home/linuxbrew/.linuxbrew/etc/bash_completion.d/brew

    trap - RETURN
    cleanup_brew_guard_test
    echo "Homebrew UID/owner guard behavioral checks passed (UIDs 0, 65534, 1001, 1000)."
}

verify_brew_uid_guards
grep -q -- '-ge 1000' /usr/share/fish/vendor_conf.d/ublue-brew.fish
grep -q -- '-lt 60000' /usr/share/fish/vendor_conf.d/ublue-brew.fish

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
