#!/usr/bin/env bash
set -euo pipefail

FLAVOR="${1:-work}"
case "${FLAVOR}" in
    work|gaming|gaming-nvidia) ;;
    *)
        echo "ERROR: unknown flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
        exit 1
        ;;
esac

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

required_disabled=(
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
# fedora-bootc clamps image mtimes to the epoch, so ignore timestamp-only drift.
rpm -V --nomtime bootc

# Ensure greetd runtime, LUKS guard, OEM handoff, and TPM2 re-enroll helper scripts are executable and provision
# system users (including cosmic-initial-setup) before bootc container lint.
chmod 0755 /usr/libexec/gelatinous-apple-cinema-bind
chmod 0755 /usr/libexec/gelatinous-via-backlight
chmod 0755 /usr/libexec/gelatinous-greetd-config /usr/libexec/gelatinous-luks-guard /usr/libexec/gelatinous-migrate-f45-ids /usr/libexec/gelatinous-oem-handoff /usr/libexec/gelatinous-tailscale-operator /usr/libexec/gelatinous-tpm2-reenroll
# fedora-bootc keeps static groups like video in /usr/lib/group (nss-altfiles),
# so systemd-sysusers skips `m <user> video` unless video exists in /etc/group.
if ! grep -q '^video:' /etc/group && grep -q '^video:' /usr/lib/group; then
    grep '^video:' /usr/lib/group >> /etc/group
fi
systemd-sysusers

initial_setup_uid="$(id -u cosmic-initial-setup)"
if [[ "${initial_setup_uid}" -ge 1000 ]]; then
    echo "ERROR: expected cosmic-initial-setup UID < 1000, got '${initial_setup_uid}'" >&2
    exit 1
fi
id -nG cosmic-initial-setup | grep -qw video
id -nG cosmic-greeter | grep -qw video
getent passwd pcscd >/dev/null
getent group incus-admin >/dev/null
rpm -V cosmic-greeter
test ! -e /etc/greetd/cosmic-greeter-runtime.toml

# Verify base desktop tooling and Gelatinous OS branding assets.
cryptsetup --version >/dev/null
command -v tpm2 >/dev/null
plymouth --help >/dev/null
fastfetch --version >/dev/null
test -x /usr/lib/opt/google/chrome/google-chrome
/usr/bin/google-chrome-stable --version >/dev/null
test -f /usr/lib/tmpfiles.d/gelatinous-google-chrome.conf
grep -qF '"google-chrome"' /usr/share/cosmic/com.system76.CosmicAppList/v1/favorites
grep -qF '(appid: "^(chrome|chromium|chromium-browser|brave|msedge|vivaldi|opera)-nngceckbapebfimnlniiiahkandclblb-.*$", titles: [".*"]),' /usr/share/cosmic/com.system76.CosmicSettings.WindowRules/v1/tiling_exception_defaults
test -f /usr/lib/systemd/resolved.conf.d/10-gelatinous-mdns.conf
test -f /usr/lib/NetworkManager/conf.d/10-gelatinous-mdns.conf
test -f /usr/lib/NetworkManager/conf.d/10-gelatinous-hostname.conf
grep -qx 'MulticastDNS=resolve' /usr/lib/systemd/resolved.conf.d/10-gelatinous-mdns.conf
grep -qx 'connection\.mdns=1' /usr/lib/NetworkManager/conf.d/10-gelatinous-mdns.conf
grep -qx 'hostname-mode=none' /usr/lib/NetworkManager/conf.d/10-gelatinous-hostname.conf
grep -qx 'x-scheme-handler/https=google-chrome\.desktop' /etc/xdg/cosmic-mimeapps.list
grep -qx 'x-scheme-handler/https=google-chrome\.desktop' /etc/xdg/mimeapps.list
test -f /usr/lib/systemd/zram-generator.conf
test -f /usr/lib/tmpfiles.d/gelatinous-gssproxy.conf
test -f /usr/lib/tmpfiles.d/gelatinous-logrotate.conf
test -f /etc/mime.types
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
done
command -v hostname >/dev/null
zenity --version >/dev/null
ping -V >/dev/null
machinectl --version >/dev/null
tput -V >/dev/null
openssl version >/dev/null
test -x /usr/bin/time && /usr/bin/time --version >/dev/null
printf '%s\n' 'Gelatinous-Test-Passw0rd!' | pwscore >/dev/null
python --version >/dev/null
gcc --version >/dev/null
g++ --version >/dev/null
make --version >/dev/null
ld --version >/dev/null
patch --version >/dev/null
jq --version >/dev/null
sqlite3 --version >/dev/null
buildah --version >/dev/null
man --version >/dev/null
lvm help >/dev/null
opensc-tool -i >/dev/null
command -v pkcs11-tool >/dev/null
playerctl --version >/dev/null
update-crypto-policies --show >/dev/null
command -v nmtui >/dev/null
command -v tailscaled >/dev/null
tailscale version >/dev/null

# Verify oo7 Secret Service, XDG Secret portal, PAM login helper, and CLI.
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
test -f /usr/share/icons/hicolor/256x256/apps/glos-logo.png
test -f /usr/share/pixmaps/system-logo-white.png
test -f /usr/share/plymouth/themes/spinner/watermark.png
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f /usr/share/icons/hicolor
fi
command -v wpa_supplicant >/dev/null
command -v iw >/dev/null
test -f /usr/share/dbus-1/system-services/fi.w1.wpa_supplicant1.service
test -f /usr/lib/firmware/regulatory.db
compgen -G '/usr/lib64/NetworkManager/*/libnm-device-plugin-wifi.so' >/dev/null
compgen -G '/usr/lib64/NetworkManager/*/libnm-device-plugin-bluetooth.so' >/dev/null
compgen -G '/usr/lib64/NetworkManager/*/libnm-device-plugin-wwan.so' >/dev/null
test -f /usr/share/homebrew.tar.zst
test -f /etc/flatpak/remotes.d/flathub.flatpakrepo
grep -qx 'DeployCollectionID=org.flathub.Stable' /etc/flatpak/remotes.d/flathub.flatpakrepo
uupd --version >/dev/null
uupd config-dump >/dev/null
command -v mokutil >/dev/null
test -s /usr/share/ublue-os/etc/pki/akmods/certs/akmods-ublue.der
ujust --list | grep -qE '(^|[[:space:]])enroll-secure-boot-key([[:space:]]|$)'
ujust toggle-updates cancel
ujust --list | grep -qE '(^|[[:space:]])tailscale([[:space:]]|$)'
ujust tailscale cancel
ujust tailscale status >/dev/null
ujust --list | grep -qE '(^|[[:space:]])incus([[:space:]]|$)'
ujust incus cancel
ujust incus status >/dev/null
for bin in incus qemu-system-x86_64 qemu-img swtpm xorriso umoci virt-viewer remote-viewer; do
    command -v "${bin}" >/dev/null || { echo "ERROR: missing Incus/VM binary ${bin}" >&2; exit 1; }
done
test -x /usr/libexec/virtiofsd || { echo "ERROR: missing /usr/libexec/virtiofsd" >&2; exit 1; }

# Make zsh the default login shell for newly created users across all flavors.
test -x /usr/bin/zsh
zsh --version >/dev/null
test -f /etc/skel/.zshrc
grep -qx '/usr/bin/zsh' /etc/shells
grep -qx '/bin/zsh' /etc/shells
if grep -q '^SHELL=' /etc/default/useradd; then
    sed -i 's|^SHELL=.*|SHELL=/usr/bin/zsh|' /etc/default/useradd
else
    echo 'SHELL=/usr/bin/zsh' >> /etc/default/useradd
fi
grep -qx 'SHELL=/usr/bin/zsh' /etc/default/useradd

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
        /var/home/linuxbrew/.linuxbrew/Homebrew/completions/bash \
        /var/home/linuxbrew/.linuxbrew/share/zsh/site-functions
    chmod 0755 /var/home /var/home/linuxbrew /var/home/linuxbrew/.linuxbrew \
        /var/home/linuxbrew/.linuxbrew/bin /var/home/linuxbrew/.linuxbrew/etc \
        /var/home/linuxbrew/.linuxbrew/etc/bash_completion.d \
        /var/home/linuxbrew/.linuxbrew/Homebrew \
        /var/home/linuxbrew/.linuxbrew/Homebrew/completions \
        /var/home/linuxbrew/.linuxbrew/Homebrew/completions/bash \
        /var/home/linuxbrew/.linuxbrew/share \
        /var/home/linuxbrew/.linuxbrew/share/zsh \
        /var/home/linuxbrew/.linuxbrew/share/zsh/site-functions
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

    env -i PATH=/usr/bin:/usr/sbin /bin/sh -c '. /etc/profile.d/brew.sh && test -z "${HOMEBREW_PREFIX:-}"'
    env -i PATH=/usr/bin:/usr/sbin /bin/bash -c 'PS1="$ "; . /etc/profile.d/brew-bash-completion.sh && test -z "${BREW_BASH_COMPLETION:-}"'
    env -i HOME="${guard_tmp}" PATH=/usr/bin:/usr/sbin /usr/bin/zsh -lc 'test -z "${HOMEBREW_PREFIX:-}" && case ":${FPATH-}:" in *":/home/linuxbrew/.linuxbrew/share/zsh/site-functions:"*) exit 1 ;; esac'
    env -i HOME="${guard_tmp}" PATH=/usr/bin:/usr/sbin /usr/bin/zsh -ic 'test -z "${HOMEBREW_PREFIX:-}" && case ":${FPATH-}:" in *":/home/linuxbrew/.linuxbrew/share/zsh/site-functions:"*) exit 1 ;; esac'
    setpriv --reuid=65534 --regid=65534 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/sh -c '. /etc/profile.d/brew.sh && test -z "${HOMEBREW_PREFIX:-}"'
    setpriv --reuid=65534 --regid=65534 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/bash -c 'PS1="$ "; . /etc/profile.d/brew-bash-completion.sh && test -z "${BREW_BASH_COMPLETION:-}"'
    setpriv --reuid=65534 --regid=65534 --clear-groups env -i HOME="${guard_tmp}" PATH=/usr/bin:/usr/sbin /usr/bin/zsh -lc 'test -z "${HOMEBREW_PREFIX:-}" && case ":${FPATH-}:" in *":/home/linuxbrew/.linuxbrew/share/zsh/site-functions:"*) exit 1 ;; esac'
    setpriv --reuid=65534 --regid=65534 --clear-groups env -i HOME="${guard_tmp}" PATH=/usr/bin:/usr/sbin /usr/bin/zsh -ic 'test -z "${HOMEBREW_PREFIX:-}" && case ":${FPATH-}:" in *":/home/linuxbrew/.linuxbrew/share/zsh/site-functions:"*) exit 1 ;; esac'
    if [[ -s "${trace_log}" ]]; then
        echo "ERROR: root/nobody triggered Homebrew profile hooks:" >&2
        cat "${trace_log}" >&2
        exit 1
    fi

    setpriv --reuid=1001 --regid=1001 --clear-groups env -i PATH=/usr/bin:/usr/sbin /bin/sh -c '
        . /etc/profile.d/brew.sh
        test "${HOMEBREW_PREFIX:-}" = "/home/linuxbrew/.linuxbrew"
        case ":${PATH}:" in
            *":/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:"*) ;;
            *) exit 1 ;;
        esac
    '
    for zsh_flag in -lc -ic; do
        setpriv --reuid=1001 --regid=1001 --clear-groups env -i HOME="${guard_tmp}" PATH=/usr/bin:/usr/sbin /usr/bin/zsh "${zsh_flag}" '
            test "${HOMEBREW_PREFIX:-}" = "/home/linuxbrew/.linuxbrew"
            case ":${PATH}:" in
                *":/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:"*) ;;
                *) exit 1 ;;
            esac
            case ":${FPATH-}:" in
                *":/home/linuxbrew/.linuxbrew/share/zsh/site-functions:"*) ;;
                *) exit 1 ;;
            esac
        '
    done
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
    default.target.wants/oo7-daemon.service
    sockets.target.wants/p11-kit-server.socket
    sockets.target.wants/dbus.socket
    dbus.service
)
for rel in "${required_user_links[@]}"; do
    if [[ ! -L "/etc/systemd/user/${rel}" ]]; then
        echo "ERROR: expected global user unit symlink /etc/systemd/user/${rel}" >&2
        exit 1
    fi
done
if [[ "$(systemctl --global is-enabled tailscale-systray.service 2>/dev/null || true)" == "enabled" ]]; then
    echo "ERROR: tailscale-systray.service must not be globally enabled" >&2
    exit 1
fi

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

# Verify SELinux policy home/greeter labels with fedora-bootc's HOME=/var/home default.
grep -qx 'HOME=/var/home' /etc/default/useradd
grep -qx 'SHELL=/usr/bin/zsh' /etc/default/useradd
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

# Restore filesystem RPM directory modes (0555) after image COPY overlays.
chmod 0555 /usr/bin /usr/lib /usr/lib64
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

# Verify single kernel tree and flavor-specific invariants.
mapfile -t kvers < <(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V)
if [[ ${#kvers[@]} -ne 1 ]]; then
    echo "ERROR: expected exactly 1 kernel tree under /usr/lib/modules, found: ${kvers[*]:-none}" >&2
    exit 1
fi
kver="${kvers[0]}"

if [[ "${FLAVOR}" == "work" ]]; then
    rpm -qf "/usr/lib/modules/${kver}/vmlinuz" >/dev/null
    if compgen -G "/usr/lib/modules/${kver}/extra/*.ko*" >/dev/null || \
       compgen -G "/usr/lib/modules/${kver}/extra/*/*.ko*" >/dev/null; then
        echo "ERROR: work flavor must not ship out-of-tree modules under /usr/lib/modules/${kver}/extra" >&2
        exit 1
    fi
    for req in \
        /usr/lib/bootc/kargs.d/10-work-hardening.toml \
        /usr/lib/sysctl.d/60-gelatinous-work-hardening.conf \
        /usr/lib/modprobe.d/60-gelatinous-work-hardening.conf; do
        test -f "${req}" || { echo "ERROR: missing work hardening file ${req}" >&2; exit 1; }
    done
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
        echo "ERROR: installed kernel '${kver}' does not match OGC release '${ogc_release}'" >&2
        exit 1
    fi
    for req_bin in /usr/bin/gamescope /usr/bin/gamemoderun /usr/bin/mangohud /usr/bin/steam /usr/lib/steam/bin_steam.sh; do
        test -x "${req_bin}" || { echo "ERROR: missing executable ${req_bin}" >&2; exit 1; }
    done
    check_ctx any /usr/lib/ld-linux.so.2 ld_so_t
    check_ctx dir /usr/lib/i386-linux-gnu lib_t
    check_ctx any /usr/bin/steam bin_t

    test -s /usr/lib/gelatinous/steam-i686-plugin-dirs
    while IFS= read -r dir; do
        [[ -n "${dir}" ]] || continue
        if [[ ! -L "/usr/lib/${dir}" ]] || [[ "$(readlink "/usr/lib/${dir}")" != "i386-linux-gnu/${dir}" ]]; then
            echo "ERROR: expected symlink /usr/lib/${dir} -> i386-linux-gnu/${dir}" >&2
            exit 1
        fi
        if [[ ! -d "/usr/lib/i386-linux-gnu/${dir}" ]]; then
            echo "ERROR: missing 32-bit plugin directory /usr/lib/i386-linux-gnu/${dir}" >&2
            exit 1
        fi
        if rpm -qf "/usr/lib/${dir}" >/dev/null 2>&1; then
            echo "ERROR: 32-bit plugin symlink /usr/lib/${dir} collides with host RPM ownership" >&2
            exit 1
        fi
    done < /usr/lib/gelatinous/steam-i686-plugin-dirs

    test -f /usr/share/vulkan/implicit_layer.d/MangoHud.x86.json
    grep -q '"/usr/lib/i386-linux-gnu/mangohud/' /usr/share/vulkan/implicit_layer.d/MangoHud.x86.json

    while IFS= read -r -d '' entry; do
        case "${entry}" in
            # ld-linux.so.2 is staged by steam-runtime-i686; /usr/lib/{passwd,group} are
            # nss-altfiles tables generated by fedora-bootc outside RPM ownership.
            /usr/lib/ld-linux.so.2|/usr/lib/passwd|/usr/lib/group)
                continue
                ;;
        esac
        base="$(basename "${entry}")"
        if grep -qxF "${base}" /usr/lib/gelatinous/steam-i686-plugin-dirs; then
            continue
        fi
        if ! rpm -qf "${entry}" >/dev/null 2>&1; then
            echo "ERROR: unexpected unowned top-level entry in /usr/lib: ${entry}" >&2
            exit 1
        fi
    done < <(find /usr/lib -mindepth 1 -maxdepth 1 \( -type f -o -type l \) -print0)

    ldconfig
    for lib in libGL.so.1 libEGL.so.1 libvulkan.so.1 libvulkan_radeon.so libX11.so.6 libXtst.so.6 libpipewire-0.3.so.0 libgtk-x11-2.0.so.0 libbz2.so.1.0 mangohud/libMangoHud.so mangohud/libMangoHud_opengl.so mangohud/libMangoHud_shim.so; do
        ld_out="$(/usr/lib/ld-linux.so.2 --list "/usr/lib/i386-linux-gnu/${lib}" 2>&1)"
        if grep -q "not found" <<<"${ld_out}"; then
            echo "ERROR: 32-bit dependency missing via ldconfig for ${lib}:" >&2
            grep "not found" <<<"${ld_out}" >&2
            exit 1
        fi
    done

    if [[ "${FLAVOR}" == "gaming" ]]; then
        for absent in \
            /usr/bin/nvidia-smi \
            /usr/bin/nvidia-ctk \
            /usr/lib64/libGLX_nvidia.so.0 \
            /usr/lib/gelatinous/nvidia-driver-version; do
            if [[ -e "${absent}" ]]; then
                echo "ERROR: unexpected NVIDIA artifact on gaming flavor: ${absent}" >&2
                exit 1
            fi
        done
    else
        test -f /usr/lib/udev/rules.d/60-gelatinous-nvidia-device-nodes.rules
        test -f /usr/lib/systemd/system/nvidia-device-nodes.service
        test -f /usr/lib/systemd/system/nvidia-cdi-refresh.service.d/20-gelatinous-require-gpu.conf
        test ! -e /usr/lib/systemd/system/nvidia-powerd.service.d
        test ! -e /usr/bin/nvidia-installer
        test ! -e /usr/bin/nvidia-uninstall
        test ! -e /etc/vulkansc
        test ! -e /usr/lib/libGL.so.1
        test -f /usr/share/vulkansc/icd.d/nvidia_icd_vksc.json
        if ldconfig -p | grep -qE '=> /lib/libGL\.so'; then
            echo "ERROR: unexpected 64-bit /lib/libGL entry in ldconfig cache" >&2
            ldconfig -p | grep -E '=> /lib/libGL\.so' >&2
            exit 1
        fi

        for unit in nvidia-device-nodes.service nvidia-cdi-refresh.service; do
            cond="$(systemd-analyze cat-config "systemd/system/${unit}")"
            if ! grep -q '^ExecCondition=.*0x10de' <<<"${cond}"; then
                echo "ERROR: ${unit} missing GPU ExecCondition" >&2
                echo "${cond}" >&2
                exit 1
            fi
        done
        if ! systemd-analyze cat-config "systemd/system/nvidia-device-nodes.service" | grep -q 'Before=display-manager\.service'; then
            echo "ERROR: nvidia-device-nodes.service missing Before=display-manager.service ordering" >&2
            exit 1
        fi
        for mod in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
            modinfo -k "${kver}" "${mod}" >/dev/null
        done
        /usr/bin/nvidia-ctk --version >/dev/null
        test -f /usr/lib64/dri/nvidia_drv_video.so
        for lib32 in /usr/lib/i386-linux-gnu/libGLX_nvidia.so.0 /usr/lib/i386-linux-gnu/libEGL_nvidia.so.0; do
            ld_out="$(/usr/lib/ld-linux.so.2 --list "${lib32}" 2>&1)"
            if grep -q "not found" <<<"${ld_out}"; then
                echo "ERROR: 32-bit NVIDIA dependency missing via ldconfig for ${lib32}:" >&2
                grep "not found" <<<"${ld_out}" >&2
                exit 1
            fi
        done
    fi
fi

echo "System configuration and flavor checks passed for '${FLAVOR}'."
