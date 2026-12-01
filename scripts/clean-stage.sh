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
        # Skip active container runtime bind mounts (e.g., /run/.containerenv).
        if mountpoint -q "${entry}" 2>/dev/null; then
            continue
        fi
        rm -rf "${entry}"
    done < <(find "${dir}" -mindepth 1 -maxdepth 1 -print0)
}

# Strip build-time /var residue (logs, libdnf5, etc.).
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

# Guard against leaking build-only Fedora repo definitions or GPG pubkeys into the image.
if compgen -G '/etc/yum.repos.d/*fedora*' >/dev/null; then
    echo "ERROR: Fedora repo definitions leaked into /etc/yum.repos.d/" >&2
    ls -la /etc/yum.repos.d/ >&2
    exit 1
fi
if rpm -q gpg-pubkey 2>/dev/null | grep -q '^gpg-pubkey-36f612dc'; then
    echo "ERROR: Fedora 44 GPG pubkey leaked into rpmdb" >&2
    exit 1
fi

bootc container lint --fatal-warnings
