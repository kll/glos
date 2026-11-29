#!/usr/bin/env bash
set -euo pipefail

MANIFEST="${1:-/tmp/cosmic.toml}"

# Switch useradd default from Hummingbird's /var/home to /home BEFORE any
# package %post runs semodule/genhomedircon, so /var/home keeps home_root_t
# instead of regressing to default_t (projectbluefin/utah#261).
sed -i 's|^HOME=/var/home$|HOME=/home|' /etc/default/useradd
grep -qx 'HOME=/home' /etc/default/useradd

mapfile -t packages < <(python3 - "${MANIFEST}" <<'PY'
import sys
import tomllib

with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)

for section in ("cosmic", "display_manager", "graphics", "desktop_plumbing"):
    for pkg in data.get(section, {}).get("packages", []):
        print(pkg)
PY
)

mapfile -t forbidden < <(python3 - "${MANIFEST}" <<'PY'
import sys
import tomllib

with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)

for pkg in data.get("forbidden", {}).get("packages", []):
    print(pkg)
PY
)

if [[ ${#packages[@]} -eq 0 ]]; then
    echo "ERROR: no packages parsed from ${MANIFEST}" >&2
    exit 1
fi

echo "Installing ${#packages[@]} manifest packages (weak deps disabled)..."
dnf5 -y install --setopt=install_weak_deps=False "${packages[@]}"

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

dnf5 clean all
rm -rf /var/cache/libdnf5 /var/cache/dnf
rm -f /usr/lib/sysimage/libdnf5/transaction_history.sqlite \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-shm \
      /usr/lib/sysimage/libdnf5/transaction_history.sqlite-wal \
      /var/log/dnf5.log* \
      /var/cache/ldconfig/aux-cache
