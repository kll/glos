#!/usr/bin/env bash
set -euo pipefail

IMAGE_REF="${1:-${IMAGE_REF:-localhost/gelatinous-cosmic:dev}}"
OUT_DIR="${OUT_DIR:-output}"
DISK_SIZE="${DISK_SIZE:-20G}"
TARGET_IMGREF="${TARGET_IMGREF:-registry.gitlab.com/gelatinous/os/cosmic:dev}"

if ! podman image exists "${IMAGE_REF}"; then
    echo "ERROR: image '${IMAGE_REF}' not found in local podman storage" >&2
    exit 1
fi

mkdir -p "${OUT_DIR}"
OUT_DIR_ABS="$(realpath "${OUT_DIR}")"
DISK="${OUT_DIR_ABS}/bootable.raw"
SSH_KEY="${OUT_DIR_ABS}/vm-ssh-key"

if [[ ! -f "${SSH_KEY}" || ! -f "${SSH_KEY}.pub" ]]; then
    rm -f "${SSH_KEY}" "${SSH_KEY}.pub"
    ssh-keygen -t ed25519 -N "" -C "gelatinous-vm-diag" -f "${SSH_KEY}" >/dev/null
fi

rm -f "${DISK}"
truncate -s "${DISK_SIZE}" "${DISK}"

# Rootful path when running as root or passwordless sudo is available.
if [[ "${EUID}" -eq 0 ]] || sudo -n true 2>/dev/null; then
    if [[ "${EUID}" -eq 0 ]]; then
        SUDO=()
    else
        SUDO=(sudo)
    fi

    if ! "${SUDO[@]}" podman image exists "${IMAGE_REF}"; then
        echo "Transferring rootless ${IMAGE_REF} into rootful storage..."
        archive="$(mktemp -p /var/tmp --suffix=.oci.tar)"
        trap 'rm -f "${archive}"' EXIT
        podman save --format oci-archive -o "${archive}" "${IMAGE_REF}"
        "${SUDO[@]}" podman load -i "${archive}"
        rm -f "${archive}"
        trap - EXIT
    fi

    echo "Installing ${IMAGE_REF} to ${DISK} via bootc (rootful)..."
    "${SUDO[@]}" podman run --rm --privileged --pid=host \
        -v "${OUT_DIR_ABS}:/data:Z" \
        -v "${SSH_KEY}.pub:/ssh/vm-ssh-key.pub:ro,Z" \
        --security-opt label=type:unconfined_t \
        "${IMAGE_REF}" bootc install to-disk \
        --via-loopback /data/bootable.raw \
        --filesystem ext4 \
        --wipe \
        --generic-image \
        --target-imgref "${TARGET_IMGREF}" \
        --root-ssh-authorized-keys /ssh/vm-ssh-key.pub

    loop="$("${SUDO[@]}" losetup --find --show --partscan "${DISK}")"
    esp="$(mktemp -d)"
    cleanup_loop() {
        "${SUDO[@]}" umount "${esp}" 2>/dev/null || true
        "${SUDO[@]}" losetup -d "${loop}" 2>/dev/null || true
        rm -rf "${esp}"
    }
    trap cleanup_loop EXIT
    esp_part="$("${SUDO[@]}" blkid -t TYPE=vfat -o device "${loop}"p* | head -n1)"
    "${SUDO[@]}" mount "${esp_part}" "${esp}"
    if [[ -f "${esp}/EFI/fedora/shimx64.efi" && -f "${esp}/EFI/fedora/grubx64.efi" ]]; then
        "${SUDO[@]}" install -d "${esp}/EFI/BOOT"
        "${SUDO[@]}" install -m 0644 "${esp}/EFI/fedora/shimx64.efi" "${esp}/EFI/BOOT/BOOTX64.EFI"
        "${SUDO[@]}" install -m 0644 "${esp}/EFI/fedora/grubx64.efi" "${esp}/EFI/BOOT/grubx64.efi"
    fi
    cleanup_loop
    trap - EXIT
    sync
    echo "Bootable disk ready: ${DISK}"
    exit 0
fi

# Rootless path: run bootc install to-disk inside a short-lived KVM guest over
# virtiofs (Hummingbird initramfs includes virtiofs + systemd-volatile-root).
for req in /dev/kvm /usr/libexec/virtiofsd; do
    if [[ ! -e "${req}" ]]; then
        echo "ERROR: rootless disk install requires ${req}" >&2
        exit 1
    fi
done
if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
    echo "ERROR: rootless disk install requires qemu-system-x86_64 on PATH" >&2
    exit 1
fi

TMPDIR_WORK="$(mktemp -d -p /var/tmp gelatinous-disk.XXXXXX)"
ROOTFS_PID=""
WORK_PID=""
CID=""

cleanup_rootless() {
    set +e
    if [[ -n "${WORK_PID}" ]]; then
        kill "${WORK_PID}" 2>/dev/null || true
        wait "${WORK_PID}" 2>/dev/null || true
    fi
    if [[ -n "${ROOTFS_PID}" ]]; then
        kill "${ROOTFS_PID}" 2>/dev/null || true
        wait "${ROOTFS_PID}" 2>/dev/null || true
    fi
    if [[ -n "${CID}" ]]; then
        podman rm -f "${CID}" >/dev/null 2>&1 || true
    fi
    rm -rf "${TMPDIR_WORK}"
}
trap cleanup_rootless EXIT INT TERM

mkdir -p "${TMPDIR_WORK}/work"
cp "${SSH_KEY}.pub" "${TMPDIR_WORK}/work/vm-ssh-key.pub"

echo "Exporting ${IMAGE_REF} to temporary OCI layout..."
podman save --format oci-dir -o "${TMPDIR_WORK}/work/oci" "${IMAGE_REF}"

echo "Extracting kernel and initramfs from ${IMAGE_REF}..."
CID="$(podman create "${IMAGE_REF}")"
KVER="$(podman run --rm --entrypoint /bin/bash "${IMAGE_REF}" -c 'ls -1 /usr/lib/modules | head -n1')"
podman cp "${CID}:/usr/lib/modules/${KVER}/vmlinuz" "${TMPDIR_WORK}/vmlinuz"
podman cp "${CID}:/usr/lib/modules/${KVER}/initramfs.img" "${TMPDIR_WORK}/initramfs.img"
podman rm -f "${CID}" >/dev/null
CID=""

cat > "${TMPDIR_WORK}/work/install.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
exec > >(tee -a /run/work/install.log) 2>&1

rc=1
finish() {
    echo "\${rc}" > /run/work/install.rc
    sync
}
trap finish EXIT

# Provide writable /var/tmp with generous space for OCI unpacking.
mkdir -p /var/tmp
mount -t tmpfs -o size=4G tmpfs /var/tmp

for _ in \$(seq 1 30); do
    [[ -b /dev/vda ]] && break
    sleep 0.5
done
[[ -b /dev/vda ]] || { echo "ERROR: /dev/vda did not appear" >&2; exit 1; }

echo "Installer SELinux mode: \$(getenforce 2>/dev/null || echo unknown)"
bootc install to-disk \
    --source-imgref oci:/run/work/oci \
    --target-imgref "${TARGET_IMGREF}" \
    --skip-fetch-check \
    --filesystem ext4 \
    --wipe \
    --generic-image \
    --root-ssh-authorized-keys /run/work/vm-ssh-key.pub \
    /dev/vda

blockdev --rereadpt /dev/vda 2>/dev/null || true
udevadm settle

esp_part="\$(blkid -t TYPE=vfat -o device /dev/vda* | head -n1)"
if [[ -z "\${esp_part}" ]]; then
    echo "ERROR: could not find vfat ESP partition on /dev/vda" >&2
    blkid /dev/vda* >&2 || true
    exit 1
fi

mkdir -p /run/esp
mount "\${esp_part}" /run/esp
if [[ -f /run/esp/EFI/fedora/shimx64.efi && -f /run/esp/EFI/fedora/grubx64.efi ]]; then
    install -d /run/esp/EFI/BOOT
    install -m 0644 /run/esp/EFI/fedora/shimx64.efi /run/esp/EFI/BOOT/BOOTX64.EFI
    install -m 0644 /run/esp/EFI/fedora/grubx64.efi /run/esp/EFI/BOOT/grubx64.efi
    echo "Installed removable-media UEFI fallback EFI/BOOT/{BOOTX64,grubx64}.efi"
else
    echo "ERROR: missing shimx64.efi or grubx64.efi on ESP" >&2
    find /run/esp -maxdepth 4 >&2
    umount /run/esp || true
    exit 1
fi
umount /run/esp
rc=0
echo "bootc install to-disk completed cleanly"
EOF
chmod 0755 "${TMPDIR_WORK}/work/install.sh"

# Start virtiofsd for the rootfs mount inside podman unshare (keeps image mount clean on exit).
podman unshare bash -c '
    set -euo pipefail
    img="$1"
    sock="$2"
    log="$3"
    mnt="$(podman image mount "${img}")"
    vp=""
    cleanup() {
        if [[ -n "${vp}" ]]; then
            kill "${vp}" 2>/dev/null || true
            wait "${vp}" 2>/dev/null || true
        fi
        podman image unmount "${img}" >/dev/null 2>&1 || true
    }
    trap cleanup EXIT INT TERM
    /usr/libexec/virtiofsd \
        --sandbox=none \
        --inode-file-handles=never \
        --readonly \
        --shared-dir="${mnt}" \
        --socket-path="${sock}" >"${log}" 2>&1 &
    vp=$!
    wait "${vp}"
' _ "${IMAGE_REF}" "${TMPDIR_WORK}/rootfs.sock" "${TMPDIR_WORK}/virtiofsd-rootfs.log" &
ROOTFS_PID=$!

# Start virtiofsd for the work share carrying the OCI layout and install script.
/usr/libexec/virtiofsd \
    --sandbox=none \
    --inode-file-handles=never \
    --shared-dir="${TMPDIR_WORK}/work" \
    --socket-path="${TMPDIR_WORK}/work.sock" >"${TMPDIR_WORK}/virtiofsd-work.log" 2>&1 &
WORK_PID=$!

for sock in "${TMPDIR_WORK}/rootfs.sock" "${TMPDIR_WORK}/work.sock"; do
    for _ in $(seq 1 50); do
        [[ -S "${sock}" ]] && break
        sleep 0.1
    done
    if [[ ! -S "${sock}" ]]; then
        echo "ERROR: virtiofsd socket did not appear: ${sock}" >&2
        exit 1
    fi
done

echo "Running rootless KVM bootc installer into ${DISK}..."
qemu-system-x86_64 \
    -machine q35,accel=kvm,memory-backend=mem \
    -cpu host \
    -smp 4 \
    -m 8G \
    -object memory-backend-memfd,id=mem,size=8G,share=on \
    -kernel "${TMPDIR_WORK}/vmlinuz" \
    -initrd "${TMPDIR_WORK}/initramfs.img" \
    -chardev "socket,id=char0,path=${TMPDIR_WORK}/rootfs.sock" \
    -device "vhost-user-fs-pci,queue-size=1024,chardev=char0,tag=rootfs" \
    -chardev "socket,id=char1,path=${TMPDIR_WORK}/work.sock" \
    -device "vhost-user-fs-pci,queue-size=1024,chardev=char1,tag=work" \
    -drive "file=${DISK},format=raw,if=virtio,cache=writeback" \
    -nographic \
    -no-reboot \
    -append "console=ttyS0 root=virtiofs:rootfs ro systemd.volatile=overlay selinux=1 enforcing=0 systemd.mask=systemd-remount-fs.service systemd.unit=kernel-command-line.target systemd.mount-extra=work:/run/work:virtiofs:defaults systemd.run=/run/work/install.sh systemd.run_success_action=poweroff systemd.run_failure_action=poweroff" \
    > "${TMPDIR_WORK}/qemu-installer.log" 2>&1 || true

if [[ ! -f "${TMPDIR_WORK}/work/install.rc" ]] || [[ "$(cat "${TMPDIR_WORK}/work/install.rc")" != "0" ]]; then
    echo "ERROR: KVM bootc install failed! Installer log follows:" >&2
    tail -n 120 "${TMPDIR_WORK}/qemu-installer.log" >&2 || true
    if [[ -f "${TMPDIR_WORK}/work/install.log" ]]; then
        echo "=== install.log ===" >&2
        cat "${TMPDIR_WORK}/work/install.log" >&2
    fi
    exit 1
fi

sync
echo "Bootable disk ready: ${DISK}"
