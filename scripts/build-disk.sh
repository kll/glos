#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE_REF="${1:-${IMAGE_REF:-localhost/gelatinous-work:vm-test}}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/output}"
DISK_SIZE="${DISK_SIZE:-20G}"
FILESYSTEM="${FILESYSTEM:-btrfs}"
ROOTFUL="${ROOTFUL:-0}"
COMPOSEFS_BACKEND="${COMPOSEFS_BACKEND:-0}"
VM_SERIAL_KARG="${VM_SERIAL_KARG:-1}"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-45m}"
INSTALL_VM_RAM="${INSTALL_VM_RAM:-4G}"
INSTALL_SCRATCH_SIZE="${INSTALL_SCRATCH_SIZE:-10G}"

if [[ -z "${INJECT_SSH_KEY+x}" ]]; then
    if [[ "${IMAGE_REF}" == *:vm-test ]]; then
        INJECT_SSH_KEY=1
    else
        INJECT_SSH_KEY=0
    fi
fi

if ! podman image exists "${IMAGE_REF}"; then
    echo "ERROR: image '${IMAGE_REF}' not found in local podman storage" >&2
    exit 1
fi

flavor_label="$(podman inspect "${IMAGE_REF}" --format '{{ index .Config.Labels "io.gelatinous.flavor" }}' || true)"
TARGET_IMGREF="${TARGET_IMGREF:-ghcr.io/kll/glos/${flavor_label:-cosmic}:dev}"

mkdir -p "${OUT_DIR}"
OUT_DIR_ABS="$(realpath "${OUT_DIR}")"
DISK="${OUT_DIR_ABS}/bootable.raw"
SSH_KEY="${OUT_DIR_ABS}/vm-ssh-key"

if [[ "${INJECT_SSH_KEY}" == "1" ]]; then
    if [[ ! -f "${SSH_KEY}" || ! -f "${SSH_KEY}.pub" ]]; then
        rm -f "${SSH_KEY}" "${SSH_KEY}.pub"
        ssh-keygen -t ed25519 -N "" -C "gelatinous-vm-diag" -f "${SSH_KEY}" >/dev/null
    fi
fi

rm -f "${DISK}"
truncate -s "${DISK_SIZE}" "${DISK}"

# Opt-in rootful path (ROOTFUL=1) using sudo/root podman.
if [[ "${ROOTFUL}" == "1" ]]; then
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

    podman_vols=(
        -v /var/lib/containers:/var/lib/containers
        -v /dev:/dev
        -v "${OUT_DIR_ABS}:/data:Z"
    )
    bootc_args=(
        --via-loopback /data/bootable.raw
        --filesystem "${FILESYSTEM}"
        --wipe
        --generic-image
        --target-imgref "${TARGET_IMGREF}"
    )
    if [[ "${COMPOSEFS_BACKEND}" == "1" ]]; then
        bootc_args+=(--composefs-backend)
    fi
    if [[ "${VM_SERIAL_KARG}" == "1" ]]; then
        bootc_args+=(--karg=console=ttyS0,115200n8)
    fi
    if [[ "${INJECT_SSH_KEY}" == "1" ]]; then
        podman_vols+=(-v "${SSH_KEY}.pub:/ssh/vm-ssh-key.pub:ro,Z")
        bootc_args+=(--root-ssh-authorized-keys /ssh/vm-ssh-key.pub)
    fi

    echo "Installing ${IMAGE_REF} to ${DISK} via bootc (rootful)..."
    "${SUDO[@]}" podman run --rm --privileged --pid=host \
        "${podman_vols[@]}" \
        --security-opt label=type:unconfined_t \
        "${IMAGE_REF}" bootc install to-disk "${bootc_args[@]}"

    loop="$("${SUDO[@]}" losetup --find --show --partscan "${DISK}")"
    esp="$(mktemp -d)"
    cleanup_loop() {
        "${SUDO[@]}" umount "${esp}" 2>/dev/null || true
        "${SUDO[@]}" losetup -d "${loop}" 2>/dev/null || true
        rm -rf "${esp}"
    }
    trap cleanup_loop EXIT
    "${SUDO[@]}" udevadm settle
    esp_part="$("${SUDO[@]}" blkid -t TYPE=vfat -o device "${loop}"p* | head -n1 || true)"
    if [[ -z "${esp_part}" ]]; then
        echo "ERROR: could not find vfat ESP partition on ${loop}" >&2
        exit 1
    fi
    "${SUDO[@]}" mount "${esp_part}" "${esp}"
    if [[ -f "${esp}/EFI/fedora/shimx64.efi" && -f "${esp}/EFI/fedora/grubx64.efi" ]]; then
        "${SUDO[@]}" install -d "${esp}/EFI/BOOT"
        "${SUDO[@]}" install -m 0644 "${esp}/EFI/fedora/shimx64.efi" "${esp}/EFI/BOOT/BOOTX64.EFI"
        "${SUDO[@]}" install -m 0644 "${esp}/EFI/fedora/grubx64.efi" "${esp}/EFI/BOOT/grubx64.efi"
    else
        echo "ERROR: missing shimx64.efi or grubx64.efi on ESP" >&2
        find "${esp}" -maxdepth 4 >&2
        exit 1
    fi
    cleanup_loop
    trap - EXIT
    sync
    echo "Bootable disk ready: ${DISK} (FILESYSTEM=${FILESYSTEM})"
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
    for pid_file in "${TMPDIR_WORK}/rootfs-virtiofsd.pid" "${TMPDIR_WORK}/rootfs-shell.pid"; do
        if [[ -f "${pid_file}" ]]; then
            pid="$(cat "${pid_file}" 2>/dev/null || true)"
            if [[ -n "${pid}" ]]; then
                kill "${pid}" 2>/dev/null || true
            fi
        fi
    done
    if [[ -n "${WORK_PID}" ]]; then
        kill "${WORK_PID}" 2>/dev/null || true
        wait "${WORK_PID}" 2>/dev/null || true
    fi
    if [[ -n "${ROOTFS_PID}" ]]; then
        kill "${ROOTFS_PID}" 2>/dev/null || true
        wait "${ROOTFS_PID}" 2>/dev/null || true
    fi
    podman unshare podman image unmount "${IMAGE_REF}" >/dev/null 2>&1 || true
    if [[ -n "${CID}" ]]; then
        podman rm -f "${CID}" >/dev/null 2>&1 || true
    fi
    rm -rf "${TMPDIR_WORK}"
}
trap cleanup_rootless EXIT INT TERM

mkdir -p "${TMPDIR_WORK}/work"
if [[ "${INJECT_SSH_KEY}" == "1" ]]; then
    cp "${SSH_KEY}.pub" "${TMPDIR_WORK}/work/vm-ssh-key.pub"
fi

echo "Exporting ${IMAGE_REF} to temporary OCI layout..."
podman save --format oci-dir -o "${TMPDIR_WORK}/work/oci" "${IMAGE_REF}"

echo "Extracting kernel and initramfs from ${IMAGE_REF}..."
mapfile -t kvers < <(podman run --rm --entrypoint /bin/bash "${IMAGE_REF}" -c \
    'find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf "%f\n" | sort -V')
if [[ ${#kvers[@]} -ne 1 ]]; then
    echo "ERROR: expected exactly 1 kernel directory in ${IMAGE_REF}, found: ${kvers[*]:-none}" >&2
    exit 1
fi
KVER="${kvers[0]}"
CID="$(podman create "${IMAGE_REF}")"
podman cp "${CID}:/usr/lib/modules/${KVER}/vmlinuz" "${TMPDIR_WORK}/vmlinuz"
podman cp "${CID}:/usr/lib/modules/${KVER}/initramfs.img" "${TMPDIR_WORK}/initramfs.img"
podman rm -f "${CID}" >/dev/null
CID=""

{
    printf 'COMPOSEFS_BACKEND=%q\n' "${COMPOSEFS_BACKEND}"
    printf 'TARGET_IMGREF=%q\n' "${TARGET_IMGREF}"
    printf 'FILESYSTEM=%q\n' "${FILESYSTEM}"
    printf 'INJECT_SSH_KEY=%q\n' "${INJECT_SSH_KEY}"
    printf 'VM_SERIAL_KARG=%q\n' "${VM_SERIAL_KARG}"
} > "${TMPDIR_WORK}/work/install.env"

cat > "${TMPDIR_WORK}/work/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
exec > >(tee -a /run/work/install.log) 2>&1

source /run/work/install.env

rc=1
finish() {
    set +e
    sync
    umount /var/tmp 2>/dev/null || true
    echo "${rc}" > /run/work/install.rc
    sync
}
trap finish EXIT

# Use disk-backed scratch (/dev/vdb) for /var/tmp so large OCI images do not OOM 16 GB hosts.
for dev in /dev/vda /dev/vdb; do
    for _ in $(seq 1 30); do
        [[ -b "${dev}" ]] && break
        sleep 0.5
    done
    [[ -b "${dev}" ]] || { echo "ERROR: ${dev} did not appear" >&2; exit 1; }
done

mkdir -p /var/tmp
mkfs.ext4 -q -F /dev/vdb
mount /dev/vdb /var/tmp

echo "Installer SELinux mode: $(getenforce 2>/dev/null || echo unknown)"
bootc_args=(
    --source-imgref oci:/run/work/oci
    --target-imgref "${TARGET_IMGREF}"
    --skip-fetch-check
    --filesystem "${FILESYSTEM}"
    --wipe
    --generic-image
)
if [[ "${COMPOSEFS_BACKEND}" == "1" ]]; then
    bootc_args+=(--composefs-backend)
fi
if [[ "${VM_SERIAL_KARG}" == "1" ]]; then
    bootc_args+=(--karg=console=ttyS0,115200n8)
fi
if [[ "${INJECT_SSH_KEY}" == "1" ]]; then
    bootc_args+=(--root-ssh-authorized-keys /run/work/vm-ssh-key.pub)
fi

bootc install to-disk "${bootc_args[@]}" /dev/vda

blockdev --rereadpt /dev/vda 2>/dev/null || true
udevadm settle

esp_part="$(blkid -t TYPE=vfat -o device /dev/vda* | head -n1 || true)"
if [[ -z "${esp_part}" ]]; then
    echo "ERROR: could not find vfat ESP partition on /dev/vda" >&2
    blkid /dev/vda* >&2 || true
    exit 1
fi

mkdir -p /run/esp
mount "${esp_part}" /run/esp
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
    shell_pid_file="$4"
    virtiofs_pid_file="$5"
    echo "$$" > "${shell_pid_file}"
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
    echo "${vp}" > "${virtiofs_pid_file}"
    wait "${vp}"
' _ "${IMAGE_REF}" "${TMPDIR_WORK}/rootfs.sock" "${TMPDIR_WORK}/virtiofsd-rootfs.log" \
    "${TMPDIR_WORK}/rootfs-shell.pid" "${TMPDIR_WORK}/rootfs-virtiofsd.pid" &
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

rm -f "${TMPDIR_WORK}/scratch.raw"
truncate -s "${INSTALL_SCRATCH_SIZE}" "${TMPDIR_WORK}/scratch.raw"

echo "Running rootless KVM bootc installer into ${DISK} (ram=${INSTALL_VM_RAM}, scratch=${INSTALL_SCRATCH_SIZE}, timeout=${INSTALL_TIMEOUT}, log=${TMPDIR_WORK}/qemu-installer.log)..."
qemu_rc=0
# selinux=1 enforcing=0 loads the SELinux policy so bootc writes real target
# xattrs onto the disk without enforcing against the ephemeral virtiofs installer.
timeout --foreground "${INSTALL_TIMEOUT}" qemu-system-x86_64 \
    -machine q35,accel=kvm,memory-backend=mem \
    -cpu host \
    -smp 4 \
    -m "${INSTALL_VM_RAM}" \
    -object "memory-backend-memfd,id=mem,size=${INSTALL_VM_RAM},share=on" \
    -kernel "${TMPDIR_WORK}/vmlinuz" \
    -initrd "${TMPDIR_WORK}/initramfs.img" \
    -chardev "socket,id=char0,path=${TMPDIR_WORK}/rootfs.sock" \
    -device "vhost-user-fs-pci,queue-size=1024,chardev=char0,tag=rootfs" \
    -chardev "socket,id=char1,path=${TMPDIR_WORK}/work.sock" \
    -device "vhost-user-fs-pci,queue-size=1024,chardev=char1,tag=work" \
    -drive "file=${DISK},format=raw,if=virtio,cache=writeback" \
    -drive "file=${TMPDIR_WORK}/scratch.raw,format=raw,if=virtio,cache=writeback" \
    -nographic \
    -no-reboot \
    -append "console=ttyS0 root=virtiofs:rootfs ro systemd.volatile=overlay selinux=1 enforcing=0 systemd.mask=systemd-remount-fs.service systemd.unit=kernel-command-line.target systemd.mount-extra=work:/run/work:virtiofs:defaults systemd.run=/run/work/install.sh systemd.run_success_action=poweroff systemd.run_failure_action=poweroff rd.emergency=poweroff systemd.crash_action=poweroff" \
    > "${TMPDIR_WORK}/qemu-installer.log" 2>&1 || qemu_rc=$?

if [[ "${qemu_rc}" -eq 124 ]]; then
    echo "ERROR: KVM bootc installer timed out after ${INSTALL_TIMEOUT}" >&2
fi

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
echo "Bootable disk ready: ${DISK} (FILESYSTEM=${FILESYSTEM}, INJECT_SSH_KEY=${INJECT_SSH_KEY}, VM_SERIAL_KARG=${VM_SERIAL_KARG})"
