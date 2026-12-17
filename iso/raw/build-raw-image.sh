#!/usr/bin/env bash
# Build an ADR-0001 raw install medium from a Gelatinous OS installer container image.
# Runs rootlessly inside a short-lived KVM guest over virtiofs (no host sudo needed).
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
if [[ "${VM_DEBUG}" == "1" ]] && ! podman run --rm --entrypoint test "${IMAGE_REF}" -f /usr/lib/systemd/system/sshd.service; then
    echo "ERROR: VM_DEBUG=1 requires an installer image with sshd (build from :vm-test, e.g. ./iso/raw/build-installer-image.sh ${FLAVOR} vm-test)" >&2
    exit 1
fi
if [[ -n "${2:-}" ]]; then
    OUT="$2"
elif [[ "${VM_DEBUG}" == "1" ]]; then
    OUT="${REPO_ROOT}/output/iso/gelatinous-${FLAVOR}-installer-debug.raw"
else
    OUT="${REPO_ROOT}/output/iso/gelatinous-${FLAVOR}-installer.raw"
fi

if [[ -z "${TARGET_IMGREF:-}" ]]; then
    case "${FLAVOR}" in
        work|gaming|gaming-nvidia)
            TARGET_IMGREF="ghcr.io/kll/glos/${FLAVOR}:latest"
            ;;
    esac
fi
RAW_SIZE="${RAW_SIZE:-24G}"
BTRFS_COMPRESS="${BTRFS_COMPRESS:-zstd}"
SHRINK="${SHRINK:-1}"
SHRINK_MARGIN_MIB="${SHRINK_MARGIN_MIB:-256}"
SHRINK_CHUNK_MIB="${SHRINK_CHUNK_MIB:-256}"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-45m}"
INSTALL_VM_RAM="${INSTALL_VM_RAM:-4G}"
INSTALL_SCRATCH_SIZE="${INSTALL_SCRATCH_SIZE:-10G}"

for req in /dev/kvm /usr/libexec/virtiofsd; do
    if [[ ! -e "${req}" ]]; then
        echo "ERROR: rootless raw medium build requires ${req}" >&2
        exit 1
    fi
done
if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
    echo "ERROR: rootless raw medium build requires qemu-system-x86_64 on PATH" >&2
    exit 1
fi

OUT="$(realpath -m "${OUT}")"
OUT_DIR="$(dirname "${OUT}")"
EVIDENCE="${RAW_EVIDENCE:-${OUT_DIR}/raw-evidence}"
mkdir -p "${OUT_DIR}" "${EVIDENCE}"

SSH_KEY="${SSH_KEY:-${OUT_DIR}/vm-ssh-key}"
if [[ "${VM_DEBUG}" == "1" ]]; then
    if [[ ! -f "${SSH_KEY}" || ! -f "${SSH_KEY}.pub" ]]; then
        rm -f "${SSH_KEY}" "${SSH_KEY}.pub"
        ssh-keygen -t ed25519 -N "" -C "gelatinous-installer-vm-diag" -f "${SSH_KEY}" >/dev/null
    fi
fi

rm -f "${OUT}"
truncate -s "${RAW_SIZE}" "${OUT}"

TMPDIR_WORK="$(mktemp -d -p /var/tmp gelatinous-raw-medium.XXXXXX)"
ROOTFS_PID=""
WORK_PID=""
CID=""

cleanup() {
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
trap cleanup EXIT INT TERM

mkdir -p "${TMPDIR_WORK}/work/evidence"
cp "${HERE}/medium.py" "${TMPDIR_WORK}/work/medium.py"
if [[ "${VM_DEBUG}" == "1" ]]; then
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

ISO_LABEL="$(python3 "${HERE}/medium.py" iso-label "${FLAVOR}")"

{
    printf 'TARGET_IMGREF=%q\n' "${TARGET_IMGREF}"
    printf 'ISO_LABEL=%q\n' "${ISO_LABEL}"
    printf 'VM_DEBUG=%q\n' "${VM_DEBUG}"
    printf 'BTRFS_COMPRESS=%q\n' "${BTRFS_COMPRESS}"
    printf 'SHRINK=%q\n' "${SHRINK}"
    printf 'SHRINK_MARGIN_MIB=%q\n' "${SHRINK_MARGIN_MIB}"
    printf 'SHRINK_CHUNK_MIB=%q\n' "${SHRINK_CHUNK_MIB}"
} > "${TMPDIR_WORK}/work/build.env"

cat > "${TMPDIR_WORK}/work/build-raw-guest.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
exec > >(tee -a /run/work/build.log) 2>&1

source /run/work/build.env

rc=1
finish() {
    set +e
    sync
    for m in /run/trim-mnt /run/efi-iso-mnt /target/boot/efi /target/boot /target /var/tmp; do
        mountpoint -q "$m" && umount -R "$m"
    done
    echo "${rc}" > /run/work/build.rc
    sync
}
trap finish EXIT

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

python3 /run/work/medium.py layout | sfdisk --quiet /dev/vda
blockdev --rereadpt /dev/vda 2>/dev/null || true
udevadm settle || true
for part in /dev/vda2 /dev/vda3 /dev/vda4; do
    for _ in $(seq 1 30); do
        [[ -b "${part}" ]] && break
        sleep 0.2
    done
    [[ -b "${part}" ]] || { echo "ERROR: ${part} did not appear" >&2; exit 1; }
done

mkfs.fat -F 32 -n EFI-SYSTEM /dev/vda2 >/dev/null
mkfs.ext4 -q -L boot /dev/vda3
mkfs.btrfs -q -L root /dev/vda4

mkdir -p /target
mount_opts=()
if [[ -n "${BTRFS_COMPRESS}" ]]; then
    mount_opts=(-o "compress=${BTRFS_COMPRESS}")
fi
mount "${mount_opts[@]}" /dev/vda4 /target
mkdir -p /target/boot
mount /dev/vda3 /target/boot
mkdir -p /target/boot/efi
mount /dev/vda2 /target/boot/efi

install_args=(
    --composefs-backend
    --source-imgref oci:/run/work/oci
    --target-imgref "${TARGET_IMGREF}"
    --skip-fetch-check
    --generic-image
)
mapfile -t kargs < <(python3 /run/work/medium.py install-kargs)
for karg in "${kargs[@]}"; do
    install_args+=(--karg "${karg}")
done
if [[ "${VM_DEBUG}" == "1" ]]; then
    # Keep serial logging alongside graphical Plymouth DRM prompts during VM debug E2E.
    install_args+=(--karg console=ttyS0,115200n8 --karg plymouth.ignore-serial-consoles --root-ssh-authorized-keys /run/work/vm-ssh-key.pub)
fi

start=$(date +%s)
bootc install to-filesystem "${install_args[@]}" /target
install_seconds=$(( $(date +%s) - start ))
echo "${install_seconds}" > /run/work/install_seconds

# bootc install to-filesystem finalizes /target and /target/boot read-only; remount rw
# for live BLS/grubenv, ESP layout, SELinux labeling, and btrfs balance/shrink.
mount -o remount,rw /target
mount -o remount,rw /target/boot
mount -o remount,rw /target/boot/efi

bootdir=/target/boot
mapfile -t entries < <(find "${bootdir}/loader/entries" -maxdepth 1 -name '*.conf' ! -name 'gelatinous-live.conf')
[[ ${#entries[@]} -eq 1 ]] || { echo "ERROR: expected 1 BLS entry, found ${#entries[@]}" >&2; exit 1; }

live_kargs="gelatinous.live.installer=gnome-setup"
if [[ "${VM_DEBUG}" == "1" ]]; then
    live_kargs="${live_kargs} gelatinous.live.debug"
fi
python3 /run/work/medium.py live-entry "${entries[0]}" "${bootdir}/loader/entries/gelatinous-live.conf" "${live_kargs}"
python3 /run/work/medium.py grubenv "${bootdir}/grub2/grubenv" "gelatinous-live"
cp "${entries[0]}" /run/work/evidence/entry-installed.conf
cp "${bootdir}/loader/entries/gelatinous-live.conf" /run/work/evidence/entry-live.conf
grep -av '^#' "${bootdir}/grub2/grubenv" > /run/work/evidence/grubenv.txt || true

# Removable-media Secure Boot ESP layout without shim fallback fbx64.efi so live
# boots do not write stray NVRAM boot entries or reset mid-boot.
vendor=""
for cand in "${bootdir}"/efi/EFI/*/shimx64.efi; do
    [[ "${cand}" == */EFI/BOOT/* ]] && continue
    if [[ -f "${cand}" ]]; then
        vendor="$(dirname "${cand}")"
        break
    fi
done
[[ -n "${vendor}" ]] || { echo "ERROR: no shimx64.efi found on ESP" >&2; exit 1; }
install -d "${bootdir}/efi/EFI/BOOT"
install -m 0644 "${vendor}/shimx64.efi" "${bootdir}/efi/EFI/BOOT/BOOTX64.EFI"
install -m 0644 "${vendor}/grubx64.efi" "${bootdir}/efi/EFI/BOOT/grubx64.efi"
find "${bootdir}/efi/EFI/BOOT" -maxdepth 1 -iname 'fbx64.efi' -print -delete

# Keep bootupd-state.json intact: live boots skip bootloader-update.service
# (ConditionKernelCommandLine=!gelatinous.live), and gelatinous-sysinstall-post
# restores /EFI/BOOT/fbx64.efi on the installed target ESP so first-boot
# bootupctl update is a clean no-op with zero SELinux AVCs.
bootupd_state="${bootdir}/bootupd-state.json"
[[ -f "${bootupd_state}" ]] || { echo "ERROR: missing ${bootupd_state}" >&2; exit 1; }
cp "${bootupd_state}" /run/work/evidence/bootupd-state.json
find "${bootdir}/efi" -type f | sed "s|^${bootdir}/efi||" | sort > /run/work/evidence/esp-files.txt
if grep -qix '/EFI/BOOT/fbx64.efi' /run/work/evidence/esp-files.txt; then
    echo "ERROR: shim fallback fbx64.efi still present on live ESP" >&2
    exit 1
fi
grep -qix '/EFI/BOOT/grubx64.efi' /run/work/evidence/esp-files.txt || {
    echo "ERROR: missing /EFI/BOOT/grubx64.efi" >&2
    exit 1
}

iso_grub=""
iso_grub_flags=()
if [[ -f /usr/share/gelatinous/secure-boot/grubx64.efi ]]; then
    # MOK-signed GRUB triggers shim -> MokManager automatically on unenrolled
    # machines (matching Ventoy UX). Because shim verifies GRUB via MokList
    # instead of its embedded vendor cert, live PCR 7 differs from installed
    # boot; gelatinous.live.pcr7-reenroll upgrades temporary PCR 0 -> PCR 7.
    iso_grub="/usr/share/gelatinous/secure-boot/grubx64.efi"
    iso_grub_flags+=(--pcr7-reenroll)
elif [[ -f /usr/share/gelatinous/iso/gcdx64.efi ]]; then
    iso_grub="/usr/share/gelatinous/iso/gcdx64.efi"
fi

if [[ -n "${iso_grub}" ]]; then
    mm_efi=""
    if [[ -f "${vendor}/mmx64.efi" ]]; then
        mm_efi="${vendor}/mmx64.efi"
    else
        for cand in /usr/lib/efi/shim/*/EFI/*/mmx64.efi; do
            if [[ -f "${cand}" ]]; then
                mm_efi="${cand}"
                break
            fi
        done
    fi
    [[ -n "${mm_efi}" ]] || { echo "ERROR: no mmx64.efi found for ISO efiboot.img" >&2; exit 1; }

    mok_cert=""
    if [[ -f /usr/share/gelatinous/secure-boot/gelatinous.der ]]; then
        mok_cert="/usr/share/gelatinous/secure-boot/gelatinous.der"
        iso_grub_flags+=(--mok-menu)
    fi

    iso_timeout=5
    if [[ "${VM_DEBUG}" == "1" ]]; then
        iso_timeout=2
    fi
    python3 /run/work/medium.py iso-grub-cfg \
        /run/work/evidence/entry-live.conf "${ISO_LABEL}" "${iso_timeout}" "${iso_grub_flags[@]}" \
        > /run/work/evidence/grub.cfg
    rm -f /run/work/evidence/efiboot.img
    mkfs.fat -C -F 16 -n GLOS-EFI /run/work/evidence/efiboot.img 24576 >/dev/null
    mkdir -p /run/efi-iso-mnt
    mount -o loop /run/work/evidence/efiboot.img /run/efi-iso-mnt
    install -d /run/efi-iso-mnt/EFI/BOOT/fonts /run/efi-iso-mnt/EFI/fedora/fonts
    install -m 0644 "${vendor}/shimx64.efi" /run/efi-iso-mnt/EFI/BOOT/BOOTX64.EFI
    install -m 0644 "${mm_efi}" /run/efi-iso-mnt/EFI/BOOT/mmx64.efi
    install -m 0644 "${iso_grub}" /run/efi-iso-mnt/EFI/BOOT/grubx64.efi
    install -m 0644 /run/work/evidence/grub.cfg /run/efi-iso-mnt/EFI/BOOT/grub.cfg
    install -m 0644 /run/work/evidence/grub.cfg /run/efi-iso-mnt/EFI/fedora/grub.cfg
    if [[ -f /usr/share/gelatinous/iso/unicode.pf2 ]]; then
        install -m 0644 /usr/share/gelatinous/iso/unicode.pf2 /run/efi-iso-mnt/EFI/BOOT/fonts/unicode.pf2
        install -m 0644 /usr/share/gelatinous/iso/unicode.pf2 /run/efi-iso-mnt/EFI/fedora/fonts/unicode.pf2
    fi
    if [[ -n "${mok_cert}" ]]; then
        install -m 0644 "${mok_cert}" /run/efi-iso-mnt/ENROLL_GELATINOUS_MOK.cer
    fi
    find /run/efi-iso-mnt -type f | sed 's|^/run/efi-iso-mnt||' | sort > /run/work/evidence/efiboot-files.txt
    sync
    umount /run/efi-iso-mnt
    fsck.fat -n /run/work/evidence/efiboot.img
fi

# Unmount vfat ESP before running setfiles so setfiles never walks vfat (EOPNOTSUPP)
# and labels the ext4 /boot/efi mountpoint directory along with /boot and live BLS entries.
sync
umount /target/boot/efi

. /etc/selinux/config
setfiles -F -r /target "/etc/selinux/${SELINUXTYPE}/contexts/files/file_contexts" /target/boot
python3 - <<'PY' > /run/work/evidence/boot-labels.txt
import os
for p in ("/target/boot", "/target/boot/efi", "/target/boot/loader/entries"):
    if os.path.exists(p):
        ctx = os.getxattr(p, "security.selinux").rstrip(b"\x00").decode()
        print(f"{p.removeprefix('/target')}: {ctx}")
PY
grep -q '^/boot: .*:boot_t:' /run/work/evidence/boot-labels.txt || {
    echo "ERROR: /boot missing boot_t SELinux label:" >&2
    cat /run/work/evidence/boot-labels.txt >&2
    exit 1
}

deployments=(/target/state/deploy/*)
[[ ${#deployments[@]} -eq 1 && -d "${deployments[0]}/etc" ]] || {
    echo "ERROR: expected 1 composefs deployment, found: ${deployments[*]}" >&2
    exit 1
}
dep="${deployments[0]}"
mid="$(cat "${dep}/etc/machine-id" 2>/dev/null || true)"
[[ -z "${mid}" || "${mid}" == "uninitialized" ]] || {
    echo "ERROR: deployment /etc/machine-id is not pristine ('${mid}')" >&2
    exit 1
}
for f in "${dep}/etc/resolv.conf" "${dep}/etc/hostname"; do
    if [[ -f "$f" && ! -L "$f" && ! -s "$f" ]]; then
        rm -f "$f"
    fi
done
if [[ "${VM_DEBUG}" == "1" ]]; then
    install -d "${dep}/etc/systemd/system/graphical.target.wants"
    ln -sfn /usr/lib/systemd/system/sshd.service "${dep}/etc/systemd/system/graphical.target.wants/sshd.service"
    setfiles -F -r "${dep}" "/etc/selinux/${SELINUXTYPE}/contexts/files/file_contexts" "${dep}/etc/systemd/system"
fi

verify_composefs_verity() {
    local stage="$1" objects verity
    objects="$(find /target/composefs/objects -type f | wc -l)"
    verity="$(find /target/composefs/objects -type f -print0 | xargs -0r lsattr 2>/dev/null | awk '$1 ~ /V/' | wc -l)"
    printf '{"stage": "%s", "objects": %s, "verity_objects": %s}\n' "${stage}" "${objects}" "${verity}" \
        | tee /run/work/evidence/composefs-verity.json
    if [[ "${objects}" -le 0 || "${verity}" -ne "${objects}" ]]; then
        echo "ERROR: composefs objects without fs-verity at stage '${stage}': ${verity}/${objects}" >&2
        exit 1
    fi
}
verify_composefs_verity "post-install"

sfdisk --json /dev/vda > /run/work/evidence/partitions-before-shrink.json
sfdisk --dump /dev/vda > /run/work/evidence/partitions-before-shrink.dump

sync
umount /target/boot

if [[ "${SHRINK}" == "1" ]]; then
    mkdir -p /run/trim-mnt
    for part in /dev/vda2 /dev/vda3; do
        mount "${part}" /run/trim-mnt
        fstrim -v /run/trim-mnt || true
        umount /run/trim-mnt
    done

    root_uuid="$(blkid -p -s UUID -o value /dev/vda4)"
    chunk_bytes=$(( SHRINK_CHUNK_MIB * 1024 * 1024 ))
    margin_bytes=$(( SHRINK_MARGIN_MIB * 1024 * 1024 ))
    set_chunks() {
        for kind in data metadata; do
            local p="/sys/fs/btrfs/${root_uuid}/allocation/${kind}/chunk_size"
            if [[ -w "${p}" ]]; then
                echo "${chunk_bytes}" > "${p}" || true
            fi
        done
    }

    set_chunks
    btrfs balance start -dusage=100 -musage=100 /target
    fstrim -v /target || true

    dev_bytes="$(btrfs filesystem usage -b /target | awk '/Device size:/ {print $3}')"
    alloc_bytes="$(btrfs filesystem usage -b /target | awk '/Device allocated:/ {print $3}')"
    target_bytes=$(( (alloc_bytes + margin_bytes + 1048575) / 1048576 * 1048576 ))
    echo "btrfs allocated=${alloc_bytes} dev=${dev_bytes}, shrinking to ${target_bytes}"
    until btrfs filesystem resize "${target_bytes}" /target; do
        umount /target
        mount "${mount_opts[@]}" /dev/vda4 /target
        set_chunks
        target_bytes=$(( target_bytes + 268435456 ))
        (( target_bytes < dev_bytes )) || { echo "ERROR: cannot shrink below ${dev_bytes}" >&2; exit 1; }
        echo "Retrying btrfs resize at ${target_bytes}..."
    done
    fstrim -v /target || true
    verify_composefs_verity "post-shrink"
    umount /target
    btrfs inspect-internal dump-super /dev/vda4 | awk '$1 == "dev_item.total_bytes" {print $2}' > /run/work/fs_bytes
else
    umount /target
fi

rc=0
echo "Raw medium guest build finished cleanly."
EOF
chmod 0755 "${TMPDIR_WORK}/work/build-raw-guest.sh"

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
    cleanup_u() {
        if [[ -n "${vp}" ]]; then
            kill "${vp}" 2>/dev/null || true
            wait "${vp}" 2>/dev/null || true
        fi
        podman image unmount "${img}" >/dev/null 2>&1 || true
    }
    trap cleanup_u EXIT INT TERM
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

echo "Building ADR-0001 raw medium ${OUT} inside rootless KVM (ram=${INSTALL_VM_RAM}, vm_debug=${VM_DEBUG}, target_imgref=${TARGET_IMGREF}; first bootc upgrade switches installed system to this ref)..."
qemu_rc=0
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
    -drive "file=${OUT},format=raw,if=virtio,cache=writeback" \
    -drive "file=${TMPDIR_WORK}/scratch.raw,format=raw,if=virtio,cache=writeback" \
    -nographic \
    -no-reboot \
    -append "console=ttyS0 root=virtiofs:rootfs ro systemd.volatile=overlay selinux=1 enforcing=0 systemd.mask=systemd-remount-fs.service systemd.unit=kernel-command-line.target systemd.mount-extra=work:/run/work:virtiofs:defaults systemd.run=/run/work/build-raw-guest.sh systemd.run_success_action=poweroff systemd.run_failure_action=poweroff rd.emergency=poweroff systemd.crash_action=poweroff" \
    > "${TMPDIR_WORK}/qemu-raw-builder.log" 2>&1 || qemu_rc=$?

if [[ "${qemu_rc}" -eq 124 ]]; then
    echo "ERROR: KVM raw medium builder timed out after ${INSTALL_TIMEOUT}" >&2
fi

if [[ ! -f "${TMPDIR_WORK}/work/build.rc" ]] || [[ "$(cat "${TMPDIR_WORK}/work/build.rc")" != "0" ]]; then
    echo "ERROR: KVM raw medium build failed!" >&2
    tail -n 120 "${TMPDIR_WORK}/qemu-raw-builder.log" >&2 || true
    if [[ -f "${TMPDIR_WORK}/work/build.log" ]]; then
        echo "=== build.log ===" >&2
        cat "${TMPDIR_WORK}/work/build.log" >&2
    fi
    exit 1
fi

cp -a "${TMPDIR_WORK}/work/evidence/." "${EVIDENCE}/"
cp "${TMPDIR_WORK}/work/build.log" "${EVIDENCE}/build.log"
install_seconds="$(cat "${TMPDIR_WORK}/work/install_seconds" 2>/dev/null || echo 0)"

if [[ "${SHRINK}" == "1" ]]; then
    fs_bytes="$(cat "${TMPDIR_WORK}/work/fs_bytes")"
    [[ "${fs_bytes}" =~ ^[0-9]+$ ]] || { echo "ERROR: invalid fs_bytes '${fs_bytes}'" >&2; exit 1; }
    read -r partno sectors image_bytes < <(python3 "${HERE}/medium.py" shrink-plan \
        "${EVIDENCE}/partitions-before-shrink.json" "${fs_bytes}")
    python3 "${HERE}/medium.py" shrunk-dump \
        "${EVIDENCE}/partitions-before-shrink.dump" "${partno}" "${sectors}" \
        > "${EVIDENCE}/partitions-shrunk.dump"
    truncate -s "${image_bytes}" "${OUT}"
    sfdisk --quiet --no-reread --wipe never --wipe-partitions never "${OUT}" < "${EVIDENCE}/partitions-shrunk.dump"
    sfdisk --verify "${OUT}"
fi
sfdisk --dump "${OUT}" > "${EVIDENCE}/partitions.txt"
grep -qx 'label: gpt' "${EVIDENCE}/partitions.txt" || { echo "ERROR: raw medium missing GPT label" >&2; exit 1; }

apparent_bytes="$(du -b --apparent-size "${OUT}" | cut -f1)"
allocated_bytes="$(( $(du -k "${OUT}" | cut -f1) * 1024 ))"
python3 - "${EVIDENCE}/medium.json" "${apparent_bytes}" "${allocated_bytes}" "${install_seconds}" "${TARGET_IMGREF}" "${VM_DEBUG}" <<'PY'
import json, sys
out, apparent, alloc, secs, imgref, dbg = sys.argv[1:7]
with open(out, "w", encoding="utf-8") as f:
    json.dump({
        "backend": "composefs",
        "target_imgref": imgref,
        "vm_debug": dbg == "1",
        "bootc_install_seconds": int(secs),
        "raw_apparent_bytes": int(apparent),
        "raw_allocated_bytes": int(alloc),
    }, f, indent=2)
    f.write("\n")
PY

sync
echo "ADR-0001 raw medium ready: ${OUT} (apparent=$(du -h --apparent-size "${OUT}" | cut -f1), allocated=$(du -h "${OUT}" | cut -f1), vm_debug=${VM_DEBUG})"
