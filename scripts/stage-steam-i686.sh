#!/usr/bin/env bash
set -euo pipefail

MANIFEST="${1:-/tmp/gaming.toml}"
OUT_DIR="${2:-/out}"
STEAM_DEB_VERSION="${STEAM_DEB_VERSION:?STEAM_DEB_VERSION must be set}"
STEAM_DEB_SHA256="${STEAM_DEB_SHA256:?STEAM_DEB_SHA256 must be set}"

fedora_gpg_key="/usr/share/pki/rpm-gpg/RPM-GPG-KEY-fedora-45-primary"
if [[ ! -f /usr/share/dnf5/repos.d/fedora.repo || ! -f /usr/share/dnf5/repos.d/fedora-updates.repo ]]; then
    echo "ERROR: missing built-in Fedora 45 repo files under /usr/share/dnf5/repos.d/" >&2
    exit 1
fi
if [[ ! -f "${fedora_gpg_key}" ]]; then
    echo "ERROR: missing ${fedora_gpg_key}" >&2
    exit 1
fi

work="$(mktemp -d /tmp/steam-i686.XXXXXX)"
cleanup() {
    rm -rf "${work}"
}
trap cleanup EXIT

mkdir -p "${work}/repos" "${work}/root" "${work}/dl" "${work}/extract/usr/lib" "${work}/steam"
ln -sfn usr/lib "${work}/extract/lib"
cp /usr/share/dnf5/repos.d/fedora.repo /usr/share/dnf5/repos.d/fedora-updates.repo "${work}/repos/"

mapfile -t pkgs < <(python3 - "${MANIFEST}" <<'PY'
import sys, tomllib

with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)
pkgs = data.get("steam_i686", {}).get("packages")
if not isinstance(pkgs, list) or not pkgs:
    sys.exit("ERROR: [steam_i686].packages must be a non-empty list")
for pkg in pkgs:
    print(pkg)
PY
)

echo "Downloading ${#pkgs[@]} i686 Steam runtime packages + dependencies..."
releasever="$(. /usr/lib/os-release && echo "${VERSION_ID}")"
dnf5 -y \
    --releasever="${releasever}" \
    --installroot="${work}/root" \
    --setopt=reposdir="${work}/repos" \
    --setopt=cachedir=/var/cache/libdnf5 \
    --setopt=install_weak_deps=False \
    --setopt=timeout=15 \
    --setopt=minrate=50000 \
    --setopt=retries=5 \
    download --destdir="${work}/dl" --resolve --alldeps "${pkgs[@]}"

shopt -s nullglob
i686_rpms=("${work}/dl"/*.i686.rpm)
if [[ ${#i686_rpms[@]} -eq 0 ]]; then
    echo "ERROR: no i686 RPMs downloaded for Steam runtime slice" >&2
    exit 1
fi

rpm --root="${work}/root" --import "${fedora_gpg_key}"
rpm --root="${work}/root" --define '_pkgverify_level signature' --checksig "${i686_rpms[@]}"

echo "Extracting ${#i686_rpms[@]} verified i686 RPMs..."
for pkg in "${i686_rpms[@]}"; do
    rpm2cpio "${pkg}" | (cd "${work}/extract" && cpio -idmu --quiet)
done

extract_lib="${work}/extract/usr/lib"
if [[ ! -e "${extract_lib}/ld-linux.so.2" ]]; then
    echo "ERROR: extracted i686 slice is missing usr/lib/ld-linux.so.2" >&2
    exit 1
fi

rm -rf "${OUT_DIR}"
install -d -m0755 \
    "${OUT_DIR}/usr/lib/i386-linux-gnu" \
    "${OUT_DIR}/usr/lib/gelatinous" \
    "${OUT_DIR}/usr/share/vulkan/icd.d" \
    "${OUT_DIR}/usr/share/vulkan/implicit_layer.d"

# Stage ld-linux.so.2 directly under /usr/lib/ as a regular file so SELinux labels
# it ld_so_t and PT_INTERP (/lib/ld-linux.so.2) resolves directly.
install -m0755 "${extract_lib}/ld-linux.so.2" "${OUT_DIR}/usr/lib/ld-linux.so.2"

# Stage top-level 32-bit shared libraries and version symlinks (includes libLLVM.so.22.1).
find "${extract_lib}" -mindepth 1 -maxdepth 1 \( -name '*.so' -o -name '*.so.*' \) ! -name 'ld-linux.so.2' \
    -exec cp -a -t "${OUT_DIR}/usr/lib/i386-linux-gnu/" {} +
ln -sfn ../ld-linux.so.2 "${OUT_DIR}/usr/lib/i386-linux-gnu/ld-linux.so.2"
ln -sfn libbz2.so.1 "${OUT_DIR}/usr/lib/i386-linux-gnu/libbz2.so.1.0"

# Stage runtime plugin directories and record them so configure-system.sh verifies
# zero collision with the assembled gaming-base image.
plugin_dirs=(
    dri
    vdpau
    gbm
    gconv
    gio
    gdk-pixbuf-2.0
    gtk-2.0
    mangohud
    pipewire-0.3
    spa-0.2
    pulseaudio
    alsa-lib
    nss
    engines-3
    ossl-modules
    pkcs11
    krb5
)
staged_plugin_dirs=()
for dir in "${plugin_dirs[@]}"; do
    if [[ -d "${extract_lib}/${dir}" ]]; then
        if [[ -e "/usr/lib/${dir}" ]]; then
            echo "ERROR: 32-bit plugin directory /usr/lib/${dir} collides with base image" >&2
            exit 1
        fi
        cp -a "${extract_lib}/${dir}" "${OUT_DIR}/usr/lib/i386-linux-gnu/"
        ln -sfn "i386-linux-gnu/${dir}" "${OUT_DIR}/usr/lib/${dir}"
        staged_plugin_dirs+=("${dir}")
    fi
done
printf '%s\n' "${staged_plugin_dirs[@]}" > "${OUT_DIR}/usr/lib/gelatinous/steam-i686-plugin-dirs"

if [[ -d "${OUT_DIR}/usr/lib/i386-linux-gnu/pulseaudio" ]]; then
    for lib in "${OUT_DIR}/usr/lib/i386-linux-gnu/pulseaudio"/libpulse*.so*; do
        ln -sfn "pulseaudio/$(basename "${lib}")" "${OUT_DIR}/usr/lib/i386-linux-gnu/$(basename "${lib}")"
    done
fi

# Rewrite 32-bit Vulkan ICD and MangoHud implicit layer manifests to point directly into /usr/lib/i386-linux-gnu/.
icd_files=("${work}/extract/usr/share/vulkan/icd.d"/*.i686.json)
if [[ ${#icd_files[@]} -eq 0 ]]; then
    echo "ERROR: no *.i686.json Vulkan ICD manifests found in extracted slice" >&2
    exit 1
fi
mangohud_layer="${work}/extract/usr/share/vulkan/implicit_layer.d/MangoHud.x86.json"
if [[ ! -f "${mangohud_layer}" ]]; then
    echo "ERROR: MangoHud.x86.json missing in extracted i686 slice" >&2
    exit 1
fi

python3 - "${OUT_DIR}" "${mangohud_layer}" "${icd_files[@]}" <<'PY'
import json
import sys
from pathlib import Path

out_dir = Path(sys.argv[1])
mangohud_src = Path(sys.argv[2])
icd_sources = [Path(p) for p in sys.argv[3:]]

def rewrite_manifest(src: Path, section: str, dst_dir: Path) -> None:
    data = json.loads(src.read_text(encoding="utf-8"))
    obj = data.get(section)
    if not isinstance(obj, dict):
        sys.exit(f"ERROR: expected '{section}' object in {src}")
    lib_path = obj.get("library_path", "")
    if not lib_path.startswith("/usr/lib/") or lib_path.startswith("/usr/lib/i386-linux-gnu/"):
        sys.exit(f"ERROR: unexpected {section}.library_path='{lib_path}' in {src}")
    lib_path = "/usr/lib/i386-linux-gnu/" + lib_path.removeprefix("/usr/lib/")
    obj["library_path"] = lib_path
    target_in_out = out_dir / lib_path.lstrip("/")
    if not target_in_out.exists():
        sys.exit(f"ERROR: rewritten manifest {src.name} points to missing {target_in_out}")
    (dst_dir / src.name).write_text(json.dumps(data, indent=4) + "\n", encoding="utf-8")

for src in icd_sources:
    rewrite_manifest(src, "ICD", out_dir / "usr/share/vulkan/icd.d")

rewrite_manifest(mangohud_src, "layer", out_dir / "usr/share/vulkan/implicit_layer.d")
PY

# Download, verify, and stage Valve's distro-neutral Steam launcher payload.
steam_deb="${work}/steam/steam-launcher_${STEAM_DEB_VERSION}_amd64.deb"
steam_url="https://repo.steampowered.com/steam/pool/steam/s/steam/steam-launcher_${STEAM_DEB_VERSION}_amd64.deb"
curl --retry 3 --retry-all-errors -fsSL "${steam_url}" -o "${steam_deb}"
echo "${STEAM_DEB_SHA256}  ${steam_deb}" | sha256sum --check --strict

python3 - "${steam_deb}" "${work}/steam/data.tar.xz" <<'PY'
import sys

deb_path, out_path = sys.argv[1:3]
with open(deb_path, "rb") as f:
    if f.read(8) != b"!<arch>\n":
        sys.exit("ERROR: invalid ar archive header in steam deb")
    while True:
        hdr = f.read(60)
        if not hdr:
            break
        if len(hdr) != 60:
            sys.exit("ERROR: truncated ar member header")
        name = hdr[:16].decode("ascii", errors="strict").strip().rstrip("/")
        size = int(hdr[48:58].decode("ascii", errors="strict").strip())
        data = f.read(size)
        if len(data) != size:
            sys.exit("ERROR: truncated ar member payload")
        if size % 2:
            f.read(1)
        if name == "data.tar.xz":
            with open(out_path, "wb") as out:
                out.write(data)
            sys.exit(0)
sys.exit("ERROR: data.tar.xz not found in steam deb")
PY

mkdir -p "${work}/steam/root"
tar -xf "${work}/steam/data.tar.xz" -C "${work}/steam/root"
cp -a "${work}/steam/root/usr/." "${OUT_DIR}/usr/"

# Keep nodocs discipline consistent and never ship Debian apt keyrings.
rm -rf \
    "${OUT_DIR}/usr/share/keyrings/steam.gpg" \
    "${OUT_DIR}/usr/share/doc/steam" \
    "${OUT_DIR}/usr/share/doc/steam-launcher" \
    "${OUT_DIR}/usr/share/man/man6/steam.6.gz"
rmdir "${OUT_DIR}/usr/share/doc" "${OUT_DIR}/usr/share/man/man6" "${OUT_DIR}/usr/share/man" 2>/dev/null || true

cat > "${OUT_DIR}/usr/lib/steam/bin_steamdeps.py" <<'EOF'
#!/usr/bin/env sh
exit 0
EOF
chmod 0755 "${OUT_DIR}/usr/lib/steam/bin_steamdeps.py"

# Keep Valve's bin_steam.sh unmodified; /etc/ld.so.conf.d/00-i386-linux-gnu.conf exposes
# the isolated 32-bit slice globally via ld.so.cache without overriding pressure-vessel/SCOUT libs.
chmod 0755 "${OUT_DIR}/usr/lib/steam/bin_steam.sh"
ln -sfn ../../share/applications/steam.desktop "${OUT_DIR}/usr/lib/steam/steam.desktop"

# Verify 32-bit dynamic linking across graphics, MangoHud, audio, UI, and Steam bootstrap dependencies.
critical_libs=(
    libGL.so.1
    libEGL.so.1
    libGLESv2.so.2
    libvulkan.so.1
    libvulkan_radeon.so
    libvulkan_intel.so
    libvulkan_lvp.so
    libX11.so.6
    libXtst.so.6
    libXss.so.1
    libpipewire-0.3.so.0
    libpulse.so.0
    libgtk-x11-2.0.so.0
    libbz2.so.1.0
    libSDL2-2.0.so.0
    libSDL3.so.0
    libnss3.so
    libnm.so.0
    libcurl.so.4
    libva.so.2
    libvdpau.so.1
    dri/libdril_dri.so
    mangohud/libMangoHud.so
    mangohud/libMangoHud_opengl.so
    mangohud/libMangoHud_shim.so
)
for lib in "${critical_libs[@]}"; do
    target="${OUT_DIR}/usr/lib/i386-linux-gnu/${lib}"
    if [[ ! -e "${target}" ]]; then
        echo "ERROR: expected 32-bit runtime library missing: ${target}" >&2
        exit 1
    fi
    ld_out="$("${OUT_DIR}/usr/lib/ld-linux.so.2" --library-path "${OUT_DIR}/usr/lib/i386-linux-gnu" --list "${target}" 2>&1)" || {
        echo "ERROR: 32-bit dynamic link check failed for ${lib}: ${ld_out}" >&2
        exit 1
    }
    if grep -q "not found" <<<"${ld_out}"; then
        echo "ERROR: unresolved 32-bit dependencies for ${lib}:" >&2
        grep "not found" <<<"${ld_out}" >&2
        exit 1
    fi
done

# Preserve filesystem RPM 0555 modes when copied into /usr in gaming-base.
chmod 0555 "${OUT_DIR}/usr/bin" "${OUT_DIR}/usr/lib"

echo "Staged and verified isolated Steam + 32-bit runtime slice in ${OUT_DIR}"
