#!/usr/bin/env bash
set -euo pipefail

prune_var_cache() {
    [ -d /var/cache ] || return 0
    find /var/cache -mindepth 1 -maxdepth 1 -type d ! -name rpm-ostree -exec rm -fr {} +
}

clear_dir() {
    local dir="$1"
    [ -d "${dir}" ] || return 0
    find "${dir}" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
}

# Strip build-time /var residue (logs, libdnf5, etc.), keeping only /var/cache/rpm-ostree.
find /var/* -maxdepth 0 -type d ! -name cache -exec rm -fr {} +
prune_var_cache

# Empty /run, /tmp, and /boot without replacing mountpoints (/run/.containerenv is bind-mounted).
clear_dir /run
clear_dir /tmp
clear_dir /boot

rm -f /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
      /var/lib/systemd/random-seed
: > /etc/machine-id

# Ensure /var/home and /efi exist as directories while preserving /home -> var/home.
mkdir -p /var/home /efi

# Rebuild system fontconfig caches into /usr/lib/fontconfig/cache and sweep any /var/cache residue.
fc_cache="$(command -v fc-cache-64 || command -v fc-cache || true)"
if [[ -n "${fc_cache}" ]]; then
    "${fc_cache}" --force --system-only
    prune_var_cache
fi

# Guard against leaking build-only Fedora repo definitions into the committed image.
if compgen -G '/etc/yum.repos.d/*fedora*' >/dev/null; then
    echo "ERROR: Fedora repo definitions leaked into /etc/yum.repos.d/" >&2
    ls -la /etc/yum.repos.d/ >&2
    exit 1
fi

bootc container lint --fatal-warnings
