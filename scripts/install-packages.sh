#!/usr/bin/env bash
set -euo pipefail

MANIFEST="${1:-/tmp/cosmic.toml}"
if [[ $# -gt 0 ]]; then
    shift
fi
if [[ $# -gt 0 ]]; then
    sections=("$@")
else
    sections=(cosmic display_manager graphics desktop_plumbing incus cli_tools browser terminal firmware)
fi

# fedora-bootc:45 maps /home -> /var/home in file_contexts.subs_dist, so keep HOME=/var/home intact.
grep -qx 'HOME=/var/home' /etc/default/useradd

parse_manifest_section() {
    python3 - "${MANIFEST}" "$@" <<'PY'
import sys
import tomllib

manifest_path = sys.argv[1]
sections = sys.argv[2:]

with open(manifest_path, "rb") as f:
    data = tomllib.load(f)

for section in sections:
    if section not in data:
        sys.exit(f"ERROR: missing [{section}] in {manifest_path}")
    pkgs = data[section].get("packages")
    if not isinstance(pkgs, list) or not pkgs:
        sys.exit(f"ERROR: [{section}].packages must be a non-empty list in {manifest_path}")
    for pkg in pkgs:
        print(pkg)
PY
}

pkg_list_raw="$(parse_manifest_section "${sections[@]}")"
mapfile -t packages <<<"${pkg_list_raw}"

forbidden_raw="$(parse_manifest_section forbidden)"
mapfile -t forbidden <<<"${forbidden_raw}"

if [[ -z "${pkg_list_raw}" || ${#packages[@]} -eq 0 ]]; then
    echo "ERROR: no packages parsed from ${MANIFEST}" >&2
    exit 1
fi
if [[ -z "${forbidden_raw}" || ${#forbidden[@]} -eq 0 ]]; then
    echo "ERROR: no forbidden packages parsed from ${MANIFEST}" >&2
    exit 1
fi

keys_before_file="$(mktemp)"
trap 'rm -f "${keys_before_file}"' EXIT
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u > "${keys_before_file}" || true
if [[ ! -f /usr/lib/gelatinous/base-gpg-pubkeys ]]; then
    install -d /usr/lib/gelatinous
    cp "${keys_before_file}" /usr/lib/gelatinous/base-gpg-pubkeys
fi

# fedora-bootc ships rpm-ostree, which is forbidden on Gelatinous OS (pure bootc + uupd).
if rpm -q --quiet rpm-ostree; then
    echo "Removing rpm-ostree from fedora-bootc base..."
    dnf5 -y remove --setopt=clean_requirements_on_remove=False rpm-ostree
fi

mkdir -p /var/opt
if [[ " ${packages[*]} " == *" google-chrome-stable "* && ! -e /etc/default/google-chrome ]]; then
    install -d /etc/default
    cat > /etc/default/google-chrome <<'EOF'
repo_add_once="false"
repo_reenable_on_distupgrade="false"
EOF
fi

echo "Installing ${#packages[@]} manifest packages (weak deps and docs disabled)..."
dnf5 -y --refresh install \
    --setopt=install_weak_deps=False \
    --setopt=tsflags=nodocs \
    --setopt=timeout=15 \
    --setopt=minrate=50000 \
    --setopt=retries=5 \
    "${packages[@]}"

missing=()
for pkg in "${packages[@]}"; do
    if ! rpm -q --quiet "${pkg}" && ! rpm -q --quiet --whatprovides "${pkg}"; then
        missing+=("${pkg}")
    fi
done
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "ERROR: requested packages missing after install: ${missing[*]}" >&2
    exit 1
fi

# Relocate Chrome to immutable /usr/lib/opt/google (fedora-bootc has a real /opt
# directory rather than /opt -> var/opt, so handle either layout).
if [[ -d /var/opt/google ]]; then
    install -d /usr/lib/opt
    mv /var/opt/google /usr/lib/opt/google
    ln -sfn /usr/lib/opt/google/chrome/google-chrome /usr/bin/google-chrome-stable
    rm -f /etc/cron.daily/google-chrome /etc/default/google-chrome
    rmdir /var/opt
elif [[ -d /opt/google && ! -L /opt/google ]]; then
    install -d /usr/lib/opt
    mv /opt/google /usr/lib/opt/google
    ln -sfn /usr/lib/opt/google /opt/google
    ln -sfn /usr/lib/opt/google/chrome/google-chrome /usr/bin/google-chrome-stable
    rm -f /etc/cron.daily/google-chrome /etc/default/google-chrome
    rmdir /var/opt 2>/dev/null || true
elif [[ -d /var/opt ]]; then
    rmdir /var/opt
fi

present_forbidden=()
for pkg in "${forbidden[@]}"; do
    if rpm -q --quiet "${pkg}"; then
        present_forbidden+=("${pkg}")
    fi
done
if [[ ${#present_forbidden[@]} -gt 0 ]]; then
    echo "ERROR: forbidden packages were installed: ${present_forbidden[*]}" >&2
    exit 1
fi

if ! rpm -q --quiet podman; then
    echo "ERROR: expected podman from base image to remain installed" >&2
    exit 1
fi

# Remove any build-only GPG pubkeys imported during this transaction.
mapfile -t new_keys < <(comm -13 "${keys_before_file}" <(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u) || true)
if [[ ${#new_keys[@]} -gt 0 ]]; then
    rpm -e "${new_keys[@]}"
fi
mapfile -t third_party_keys < <(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | grep -iE '^gpg-pubkey-(c95b321b|eb4c1bfd|2596a99e|2defb319)' || true)
if [[ ${#third_party_keys[@]} -gt 0 ]]; then
    rpm -e "${third_party_keys[@]}"
fi

# Note: /var/cache/libdnf5 is a Containerfile cache mount (never committed).
rm -rf /var/cache/dnf
rm -f /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
      /var/log/dnf5.log* \
      /var/cache/ldconfig/aux-cache
