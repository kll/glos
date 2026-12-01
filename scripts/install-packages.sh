#!/usr/bin/env bash
set -euo pipefail

MANIFEST="${1:-/tmp/cosmic.toml}"

# Switch useradd default from Hummingbird's /var/home to /home BEFORE any
# package %post runs semodule/genhomedircon, so /var/home keeps home_root_t
# instead of regressing to default_t (projectbluefin/utah#261).
sed -i 's|^HOME=/var/home$|HOME=/home|' /etc/default/useradd
grep -qx 'HOME=/home' /etc/default/useradd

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

pkg_list_raw="$(parse_manifest_section cosmic display_manager graphics desktop_plumbing cli_tools firmware)"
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

echo "Installing ${#packages[@]} manifest packages (weak deps and docs disabled)..."
dnf5 -y install --setopt=install_weak_deps=False --setopt=tsflags=nodocs "${packages[@]}"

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

# Guard against multilib or repo priority bugs silently replacing Hummingbird
# core packages with Fedora 44 builds.
for core_pkg in systemd glibc; do
    core_rel="$(rpm -q --qf '%{RELEASE}\n' "${core_pkg}" | sort -u)"
    if [[ "${core_rel}" != *".hum1"* ]]; then
        echo "ERROR: ${core_pkg} release '${core_rel}' is not a Hummingbird (.hum1) build" >&2
        exit 1
    fi
done
if ! rpm -q --quiet podman; then
    echo "ERROR: expected podman from Hummingbird base to remain installed" >&2
    exit 1
fi

# Remove the build-only Fedora 44 GPG pubkey from rpmdb so no build trust root ships.
mapfile -t fedora_keys < <(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | grep '^gpg-pubkey-36f612dc' || true)
if [[ ${#fedora_keys[@]} -gt 0 ]]; then
    rpm -e "${fedora_keys[@]}"
fi

# Note: /var/cache/libdnf5 is a Containerfile cache mount (never committed).
rm -rf /var/cache/dnf
rm -f /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
      /var/log/dnf5.log* \
      /var/cache/ldconfig/aux-cache
