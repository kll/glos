#!/usr/bin/env bash
set -euo pipefail

MANIFEST="${1:-/tmp/cosmic.toml}"
if [[ $# -gt 0 ]]; then
    shift
fi
if [[ $# -gt 0 ]]; then
    sections=("$@")
else
    sections=(cosmic display_manager graphics desktop_plumbing cli_tools browser firmware)
fi

# Switch useradd default from Hummingbird's /var/home to /home BEFORE any
# package %post runs semodule/genhomedircon, so /var/home keeps home_root_t
# instead of regressing to default_t (projectbluefin/utah#261).
if grep -qx 'HOME=/var/home' /etc/default/useradd; then
    sed -i 's|^HOME=/var/home$|HOME=/home|' /etc/default/useradd
fi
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

hum_before_file="$(mktemp)"
hum_after_file="$(mktemp)"
keys_before_file="$(mktemp)"
trap 'rm -f "${hum_before_file}" "${hum_after_file}" "${keys_before_file}"' EXIT
rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' \
    | awk -F'\t' '$2 ~ /\.hum[0-9]+(\.|$)/ {print $1}' \
    | sort -u > "${hum_before_file}"
if [[ ! -s "${hum_before_file}" ]]; then
    echo "ERROR: no Hummingbird (.hum*) base packages found before dnf5 install" >&2
    exit 1
fi
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u > "${keys_before_file}" || true
if [[ ! -f /usr/lib/gelatinous/base-gpg-pubkeys ]]; then
    install -d /usr/lib/gelatinous
    grep -v '^gpg-pubkey-36f612dc' "${keys_before_file}" > /usr/lib/gelatinous/base-gpg-pubkeys || true
    if [[ ! -s /usr/lib/gelatinous/base-gpg-pubkeys ]]; then
        echo "ERROR: failed to snapshot base rpmdb GPG pubkeys" >&2
        exit 1
    fi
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

# Relocating Chrome outside RPM-recorded /opt/google causes expected `rpm -V
# google-chrome-stable` drift and labels chrome-sandbox as lib_t (0 AVCs in E2E).
if [[ -d /var/opt/google ]]; then
    install -d /usr/lib/opt
    mv /var/opt/google /usr/lib/opt/google
    ln -sfn /usr/lib/opt/google/chrome/google-chrome /usr/bin/google-chrome-stable
    rm -f /etc/cron.daily/google-chrome /etc/default/google-chrome
    rmdir /var/opt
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

# Guard against multilib or repo priority bugs silently replacing or removing
# Hummingbird (.hum*) base packages with Fedora 44 builds.
rpm -qa --qf '%{NAME}.%{ARCH}\t%{RELEASE}\n' > "${hum_after_file}"
python3 - "${hum_before_file}" "${hum_after_file}" <<'PY'
import re
import sys

hum_re = re.compile(r"\.hum[0-9]+(\.|$)")
with open(sys.argv[1], "r", encoding="utf-8") as f:
    expected_hum = [line.strip() for line in f if line.strip()]

installed_by_pkg = {}
installed_by_name = {}
with open(sys.argv[2], "r", encoding="utf-8") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        pkg, rel = line.split("\t", 1)
        name = pkg.rsplit(".", 1)[0]
        installed_by_pkg.setdefault(pkg, []).append(rel)
        installed_by_name.setdefault(name, []).append((pkg, rel))

errors = []
for pkg in expected_hum:
    rels = installed_by_pkg.get(pkg)
    if not rels:
        errors.append(f"missing expected Hummingbird package {pkg}")
        continue
    bad = [r for r in rels if not hum_re.search(r)]
    if bad:
        errors.append(f"{pkg} has non-Hummingbird release(s): {', '.join(bad)}")

for core in ("systemd", "glibc"):
    entries = installed_by_name.get(core, [])
    if not entries:
        errors.append(f"core package {core} is not installed")
        continue
    for pkg, rel in entries:
        if not hum_re.search(rel):
            errors.append(f"core sibling {pkg} has non-Hummingbird release '{rel}'")

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    sys.exit(1)

print(f"Verified all {len(expected_hum)} Hummingbird base packages retained .hum* releases.")
PY
if ! rpm -q --quiet podman; then
    echo "ERROR: expected podman from Hummingbird base to remain installed" >&2
    exit 1
fi

# Remove any build-only GPG pubkeys imported during this transaction (e.g., Fedora 44).
mapfile -t new_keys < <(comm -13 "${keys_before_file}" <(rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | sort -u) || true)
if [[ ${#new_keys[@]} -gt 0 ]]; then
    rpm -e "${new_keys[@]}"
fi
mapfile -t fedora_keys < <(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}\n' gpg-pubkey 2>/dev/null | grep -E '^gpg-pubkey-(36f612dc|eb4c1bfd|2596a99e)' || true)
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
