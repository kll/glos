#!/usr/bin/env bash
# Rewrite /usr/lib/os-release in place with Gelatinous OS branding while
# preserving Hummingbird's base scanner/bootloader keys (ID, ID_LIKE,
# VERSION_ID, CPE_NAME). Run late in each Containerfile flavor target so
# changing VERSION/SHA_HEAD never invalidates initramfs or SELinux layers.
set -euo pipefail

STATIC_ONLY=0
if [[ "${1:-}" == "--static" ]]; then
    STATIC_ONLY=1
    shift
fi

FLAVOR="${1:-work}"
case "${FLAVOR}" in
    work)
        VARIANT="COSMIC Work"
        ;;
    gaming)
        VARIANT="COSMIC Gaming"
        ;;
    gaming-nvidia)
        VARIANT="COSMIC Gaming NVIDIA"
        ;;
    *)
        echo "ERROR: unknown flavor '${FLAVOR}' (expected work, gaming, or gaming-nvidia)" >&2
        exit 1
        ;;
esac

VERSION="${VERSION:-dev}"
SHA_HEAD="${SHA_HEAD:-unknown}"
if [[ -z "${SHA_HEAD}" || "${SHA_HEAD}" == "unknown" ]]; then
    BUILD_ID="unknown"
else
    BUILD_ID="${SHA_HEAD:0:12}"
fi

python3 - "${FLAVOR}" "${VARIANT}" "${VERSION}" "${BUILD_ID}" "${STATIC_ONLY}" <<'PY'
import pathlib
import sys

flavor, variant, version, build_id, static_only = sys.argv[1:6]
os_release = pathlib.Path("/usr/lib/os-release")
lines = os_release.read_text(encoding="utf-8").splitlines()

updates = {
    "NAME": "Gelatinous OS",
    "PRETTY_NAME": f"Gelatinous OS ({variant})",
    "VARIANT": variant,
    "VARIANT_ID": flavor,
    "IMAGE_ID": f"gelatinous-{flavor}",
    "HOME_URL": "https://gitlab.com/gelatinous/os",
    "BUG_REPORT_URL": "https://gitlab.com/gelatinous/os/-/issues",
    "VENDOR_NAME": "Gelatinous OS",
    "VENDOR_URL": "https://gitlab.com/gelatinous/os",
    "DEFAULT_HOSTNAME": "gelatinous",
    "LOGO": "glos-logo",
}
if static_only != "1":
    updates.update(
        {
            "VERSION": f"{version} (Hummingbird)",
            "IMAGE_VERSION": version,
            "BUILD_ID": build_id,
        }
    )

seen = set()
out = []
for raw in lines:
    stripped = raw.strip()
    if stripped and not stripped.startswith("#") and "=" in raw:
        key, _ = raw.split("=", 1)
        if key in updates:
            out.append(f'{key}="{updates[key]}"')
            seen.add(key)
            continue
    out.append(raw)

for key, val in updates.items():
    if key not in seen:
        out.append(f'{key}="{val}"')

# Overwrite directly in place because /usr/lib is mode 0555.
with os_release.open("w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
PY

# Validate /etc/os-release symlink, directory/file modes, and required keys.
test -L /etc/os-release
test "$(readlink /etc/os-release)" = "../usr/lib/os-release"
if [[ "${STATIC_ONLY}" == "0" ]]; then
    test "$(stat -c '%a' /usr/lib)" = "555"
fi
test "$(stat -c '%a' /usr/lib/os-release)" = "644"

python3 - "${VARIANT}" "${FLAVOR}" "${STATIC_ONLY}" <<'PY'
import pathlib
import sys

variant, flavor, static_only = sys.argv[1:4]
parsed = {}
for line in pathlib.Path("/etc/os-release").read_text(encoding="utf-8").splitlines():
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    parsed[k] = v.strip().strip('"')

expected = {
    "NAME": "Gelatinous OS",
    "PRETTY_NAME": f"Gelatinous OS ({variant})",
    "VARIANT": variant,
    "VARIANT_ID": flavor,
    "IMAGE_ID": f"gelatinous-{flavor}",
    "ID": "hummingbird",
    "ID_LIKE": "fedora rhel",
    "CPE_NAME": "cpe:/a:redhat:hummingbird:1",
    "DEFAULT_HOSTNAME": "gelatinous",
    "LOGO": "glos-logo",
}
for k, want in expected.items():
    got = parsed.get(k)
    if got != want:
        sys.exit(f"ERROR: /usr/lib/os-release {k}={got!r} (expected {want!r})")

if not parsed.get("VERSION_ID", "").isdigit():
    sys.exit(f"ERROR: expected numeric VERSION_ID in /usr/lib/os-release, got {parsed.get('VERSION_ID')!r}")

mode = "static " if static_only == "1" else ""
print(f"Verified /usr/lib/os-release {mode}branding: {parsed['PRETTY_NAME']} (ID={parsed['ID']}, VERSION_ID={parsed['VERSION_ID']})")
PY
