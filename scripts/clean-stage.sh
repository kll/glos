#!/usr/bin/env bash
set -euo pipefail

prune_var_cache() {
    [ -d /var/cache ] || return 0
    find /var/cache -mindepth 1 -maxdepth 1 -type d -exec rm -fr {} +
}

clear_dir() {
    local dir="$1" entry
    [ -d "${dir}" ] || return 0
    while IFS= read -r -d '' entry; do
        # Skip active container runtime bind mounts (including nested ones like /run/systemd/resolve/stub-resolv.conf),
        # but never follow symlinks (e.g. toolbox's /run/host -> ../ symlink would resolve to /).
        if [ ! -L "${entry}" ] && mountpoint -q "${entry}" 2>/dev/null; then
            continue
        fi
        if [ -d "${entry}" ] && [ ! -L "${entry}" ]; then
            clear_dir "${entry}"
            rmdir "${entry}" 2>/dev/null || true
        else
            rm -f "${entry}"
        fi
    done < <(find "${dir}" -mindepth 1 -maxdepth 1 -print0)
}

# Strip build-time /var residue (logs, libdnf5, nvidia-installer.log, etc.).
find /var/* -maxdepth 0 -type d ! -name cache -exec rm -fr {} +
prune_var_cache

# Empty /run, /tmp, and /boot without removing active runtime mountpoints.
clear_dir /run
clear_dir /tmp
clear_dir /boot

rm -f /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
      /var/lib/systemd/random-seed
: > /etc/machine-id

# Remove empty buildah-generated files so systemd-resolved/hostnamed can manage them
# on composefs installs (buildah#4242), skipping active runtime bind mounts.
for f in /etc/resolv.conf /etc/hostname; do
    if [ -f "${f}" ] && [ ! -L "${f}" ] && [ ! -s "${f}" ] && ! mountpoint -q "${f}" 2>/dev/null; then
        rm -f "${f}"
    fi
done

# Ensure /var/home and /efi exist as directories while preserving /home -> var/home.
mkdir -p /var/home /efi

# Rebuild system fontconfig caches into /usr/lib/fontconfig/cache and sweep any /var/cache residue.
fc_cache="$(command -v fc-cache-64 || command -v fc-cache || true)"
if [[ -n "${fc_cache}" ]]; then
    "${fc_cache}" --force --system-only
    prune_var_cache
fi

# Guard against leaking build-only repo definitions or extra GPG pubkeys into the image.
if compgen -G '/etc/yum.repos.d/*fedora*' >/dev/null || \
   compgen -G '/etc/yum.repos.d/*google*' >/dev/null || \
   compgen -G '/etc/yum.repos.d/*nvidia*' >/dev/null || \
   compgen -G '/etc/yum.repos.d/*tailscale*' >/dev/null || \
   compgen -G '/etc/yum.repos.d/*ghostty*' >/dev/null; then
    echo "ERROR: build-only repo definitions leaked into /etc/yum.repos.d/" >&2
    ls -la /etc/yum.repos.d/ >&2
    exit 1
fi
if [[ ! -f /usr/lib/gelatinous/base-gpg-pubkeys ]]; then
    echo "ERROR: /usr/lib/gelatinous/base-gpg-pubkeys snapshot missing" >&2
    exit 1
fi
keys_actual="$(mktemp)"
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u > "${keys_actual}" || true
if ! diff -u /usr/lib/gelatinous/base-gpg-pubkeys "${keys_actual}" >&2; then
    echo "ERROR: rpmdb gpg-pubkey set drifted from base snapshot" >&2
    rm -f "${keys_actual}"
    exit 1
fi
rm -f "${keys_actual}"
if [[ -e /etc/pki/rpm-gpg/RPM-GPG-KEY-tailscale ]]; then
    echo "ERROR: build-only /etc/pki/rpm-gpg/RPM-GPG-KEY-tailscale leaked into image" >&2
    exit 1
fi
if [[ -e /etc/pki/rpm-gpg/RPM-GPG-KEY-ghostty ]]; then
    echo "ERROR: build-only /etc/pki/rpm-gpg/RPM-GPG-KEY-ghostty leaked into image" >&2
    exit 1
fi
if rpm -q gpg-pubkey 2>/dev/null | grep -qiE '^gpg-pubkey-(c95b321b|eb4c1bfd|2596a99e|2defb319)'; then
    echo "ERROR: build-only Google Chrome, NVIDIA, Tailscale, or Ghostty GPG pubkey leaked into rpmdb" >&2
    rpm -q gpg-pubkey >&2
    exit 1
fi
rm -f /usr/lib/gelatinous/base-gpg-pubkeys

bootc container lint --fatal-warnings
