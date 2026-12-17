#!/usr/bin/env bash
# Package an ADR-0001 Gelatinous OS bootc composefs disk image into a standard
# Ventoy-compatible UEFI hybrid ISO9660 image (`EFI/BOOT` + `LiveOS/squashfs.img`).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"

IMAGE_REF="${1:-${IMAGE_REF:-localhost/gelatinous-work-installer:dev}}"
if ! podman image exists "${IMAGE_REF}"; then
    echo "ERROR: installer image '${IMAGE_REF}' not found in local podman storage" >&2
    exit 1
fi

flavor_label="$(podman inspect "${IMAGE_REF}" --format '{{ index .Config.Labels "io.gelatinous.flavor" }}' || true)"
installer_label="$(podman inspect "${IMAGE_REF}" --format '{{ index .Config.Labels "io.gelatinous.installer" }}' || true)"
if [[ "${installer_label}" != "1" ]]; then
    echo "ERROR: image '${IMAGE_REF}' missing io.gelatinous.installer=1 label; build with iso/raw/build-installer-image.sh" >&2
    exit 1
fi

FLAVOR="${flavor_label:-work}"
VM_DEBUG="${VM_DEBUG:-0}"
FROM_RAW="${FROM_RAW:-}"
SQUASHFS_LEVEL="${SQUASHFS_LEVEL:-3}"
ISO_LABEL="$(python3 "${HERE}/medium.py" iso-label "${FLAVOR}")"

if [[ -n "${2:-}" ]]; then
    OUT_ISO="$2"
elif [[ "${VM_DEBUG}" == "1" ]]; then
    OUT_ISO="${REPO_ROOT}/output/iso/gelatinous-${FLAVOR}-installer-debug.iso"
else
    OUT_ISO="${REPO_ROOT}/output/iso/gelatinous-${FLAVOR}-installer.iso"
fi

for req in xorriso mksquashfs podman python3; do
    command -v "${req}" >/dev/null 2>&1 || {
        echo "ERROR: ${req} required on PATH to build ISO" >&2
        exit 1
    }
done

OUT_ISO="$(realpath -m "${OUT_ISO}")"
OUT_DIR="$(dirname "${OUT_ISO}")"
mkdir -p "${OUT_DIR}"
SSH_KEY="${SSH_KEY:-${OUT_DIR}/vm-ssh-key}"
export SSH_KEY

TMPDIR_WORK="$(mktemp -d -p /var/tmp gelatinous-iso.XXXXXX)"
CID=""
cleanup() {
    set +e
    if [[ -n "${CID}" ]]; then
        podman rm -f "${CID}" >/dev/null 2>&1 || true
    fi
    rm -rf "${TMPDIR_WORK}"
}
trap cleanup EXIT INT TERM

if [[ -n "${FROM_RAW}" ]]; then
    RAW_PATH="$(realpath "${FROM_RAW}")"
    EVIDENCE="${RAW_EVIDENCE:-${OUT_DIR}/raw-evidence}"
    [[ -f "${RAW_PATH}" ]] || { echo "ERROR: FROM_RAW file '${RAW_PATH}' not found" >&2; exit 1; }
    [[ -f "${EVIDENCE}/efiboot.img" && -f "${EVIDENCE}/grub.cfg" ]] || {
        echo "ERROR: missing ${EVIDENCE}/{efiboot.img,grub.cfg}; rebuild raw medium first" >&2
        exit 1
    }
    raw_root_uuid="$(lsblk -rnpo UUID "${RAW_PATH}" 2>/dev/null || true)"
    if [[ -n "${raw_root_uuid}" ]]; then
        if ! grep -Fq "root=UUID=" "${EVIDENCE}/grub.cfg"; then
            echo "ERROR: ${EVIDENCE}/grub.cfg missing root=UUID=" >&2
            exit 1
        fi
        matched_uuid=0
        for u in ${raw_root_uuid}; do
            if grep -Fq "root=UUID=${u}" "${EVIDENCE}/grub.cfg"; then
                matched_uuid=1
                break
            fi
        done
        if [[ "${matched_uuid}" -ne 1 ]]; then
            echo "ERROR: ${EVIDENCE}/grub.cfg root=UUID does not match ${RAW_PATH}" >&2
            exit 1
        fi
    fi
else
    RAW_PATH="${TMPDIR_WORK}/os-disk.raw"
    EVIDENCE="${RAW_EVIDENCE:-${OUT_DIR}/raw-evidence}"
    RAW_EVIDENCE="${EVIDENCE}" VM_DEBUG="${VM_DEBUG}" SSH_KEY="${SSH_KEY}" \
        "${HERE}/build-raw-image.sh" "${IMAGE_REF}" "${RAW_PATH}"
    [[ -f "${EVIDENCE}/efiboot.img" && -f "${EVIDENCE}/grub.cfg" ]] || {
        echo "ERROR: build-raw-image.sh did not emit ${EVIDENCE}/{efiboot.img,grub.cfg}" >&2
        exit 1
    }
fi

mapfile -t kvers < <(podman run --rm --entrypoint /bin/bash "${IMAGE_REF}" -c \
    'find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | sort -V')
if [[ ${#kvers[@]} -ne 1 ]]; then
    echo "ERROR: expected exactly 1 kernel directory in ${IMAGE_REF}, found: ${kvers[*]:-none}" >&2
    exit 1
fi
KVER="${kvers[0]}"

shim_path="$(podman run --rm --entrypoint /bin/bash "${IMAGE_REF}" -c \
    'find /usr/lib/efi/shim -name shimx64.efi | sort | head -n1')"
[[ -n "${shim_path}" ]] || { echo "ERROR: no shimx64.efi found in ${IMAGE_REF}" >&2; exit 1; }
mm_path="$(podman run --rm --entrypoint /bin/bash "${IMAGE_REF}" -c \
    'find /usr/lib/efi/shim -name mmx64.efi | sort | head -n1')"
[[ -n "${mm_path}" ]] || { echo "ERROR: no mmx64.efi found in ${IMAGE_REF}" >&2; exit 1; }
iso_grub_path="$(podman run --rm --entrypoint /bin/bash "${IMAGE_REF}" -c \
    'if [[ -f /usr/share/gelatinous/secure-boot/grubx64.efi ]]; then echo /usr/share/gelatinous/secure-boot/grubx64.efi; elif [[ -f /usr/share/gelatinous/iso/gcdx64.efi ]]; then echo /usr/share/gelatinous/iso/gcdx64.efi; fi')"
[[ -n "${iso_grub_path}" ]] || { echo "ERROR: no ISO GRUB binary found in ${IMAGE_REF}" >&2; exit 1; }
mok_cert_path="$(podman run --rm --entrypoint /bin/bash "${IMAGE_REF}" -c \
    'if [[ -f /usr/share/gelatinous/secure-boot/gelatinous.der ]]; then echo /usr/share/gelatinous/secure-boot/gelatinous.der; fi')"

ISO_ROOT="${TMPDIR_WORK}/iso-root"
SQUASH_SRC="${TMPDIR_WORK}/squash-src"
mkdir -p \
    "${ISO_ROOT}/images/pxeboot" \
    "${ISO_ROOT}/EFI/BOOT/fonts" \
    "${ISO_ROOT}/EFI/fedora/fonts" \
    "${ISO_ROOT}/boot/grub/fonts" \
    "${ISO_ROOT}/LiveOS" \
    "${SQUASH_SRC}/LiveOS"

CID="$(podman create "${IMAGE_REF}")"
podman cp "${CID}:/usr/lib/modules/${KVER}/vmlinuz" "${ISO_ROOT}/images/pxeboot/vmlinuz"
podman cp "${CID}:/usr/lib/modules/${KVER}/initramfs.img" "${ISO_ROOT}/images/pxeboot/initrd.img"
podman cp "${CID}:${shim_path}" "${ISO_ROOT}/EFI/BOOT/BOOTX64.EFI"
podman cp "${CID}:${mm_path}" "${ISO_ROOT}/EFI/BOOT/mmx64.efi"
podman cp "${CID}:${iso_grub_path}" "${ISO_ROOT}/EFI/BOOT/grubx64.efi"
if [[ -n "${mok_cert_path}" ]]; then
    podman cp "${CID}:${mok_cert_path}" "${ISO_ROOT}/ENROLL_GELATINOUS_MOK.cer"
fi
if podman cp "${CID}:/usr/share/gelatinous/iso/unicode.pf2" "${ISO_ROOT}/EFI/BOOT/fonts/unicode.pf2" 2>/dev/null; then
    cp "${ISO_ROOT}/EFI/BOOT/fonts/unicode.pf2" "${ISO_ROOT}/EFI/fedora/fonts/unicode.pf2"
    cp "${ISO_ROOT}/EFI/BOOT/fonts/unicode.pf2" "${ISO_ROOT}/boot/grub/fonts/unicode.pf2"
fi
podman rm -f "${CID}" >/dev/null
CID=""

cp "${EVIDENCE}/grub.cfg" "${ISO_ROOT}/EFI/BOOT/grub.cfg"
cp "${EVIDENCE}/grub.cfg" "${ISO_ROOT}/EFI/fedora/grub.cfg"
cp "${EVIDENCE}/grub.cfg" "${ISO_ROOT}/boot/grub/grub.cfg"

# Keep LiveOS/os-disk.raw a regular file (never a symlink) inside squashfs.img;
# cp --reflink=auto is instant on btrfs when sharing the filesystem with /var/tmp.
cp --reflink=auto "${RAW_PATH}" "${SQUASH_SRC}/LiveOS/os-disk.raw"
test -f "${SQUASH_SRC}/LiveOS/os-disk.raw" && test ! -L "${SQUASH_SRC}/LiveOS/os-disk.raw"

echo "Compressing LiveOS/squashfs.img (zstd level ${SQUASHFS_LEVEL})..."
mksquashfs "${SQUASH_SRC}" "${ISO_ROOT}/LiveOS/squashfs.img" \
    -comp zstd \
    -Xcompression-level "${SQUASHFS_LEVEL}" \
    -b 1M \
    -noappend \
    -no-exports \
    -no-xattrs \
    -processors "$(nproc)"
rm -f "${SQUASH_SRC}/LiveOS/os-disk.raw"

echo "Mastering hybrid UEFI ISO9660 ${OUT_ISO} (label=${ISO_LABEL})..."
rm -f "${OUT_ISO}" "${OUT_ISO}.tmp"
xorriso -as mkisofs \
    -iso-level 3 \
    -volid "${ISO_LABEL}" \
    -appid "Gelatinous OS Live Installer" \
    -publisher "Gelatinous OS" \
    -rational-rock \
    -joliet -joliet-long \
    -append_partition 2 0xef "${EVIDENCE}/efiboot.img" \
    -appended_part_as_gpt \
    -eltorito-platform efi \
    -e --interval:appended_partition_2:all:: \
    -no-emul-boot \
    -o "${OUT_ISO}.tmp" \
    "${ISO_ROOT}"
mv -f "${OUT_ISO}.tmp" "${OUT_ISO}"

xorriso -indev "${OUT_ISO}" -report_el_torito plain -report_system_area plain
iso_bytes="$(du -b --apparent-size "${OUT_ISO}" | cut -f1)"
iso_sha="$(sha256sum "${OUT_ISO}" | awk '{print $1}')"
echo "ISO installer ready: ${OUT_ISO} (bytes=${iso_bytes}, sha256=${iso_sha}, vm_debug=${VM_DEBUG})"
