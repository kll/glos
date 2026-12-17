#!/usr/bin/env bash
# Copy only the pinned kernel and ISO bootloader payloads. Never execute the supplier images.
set -euo pipefail
out=$(realpath -m "${1:?output directory}")
mkdir "$out"
tmp=$(mktemp -d)
cid=
cleanup() {
    if [[ -n "$cid" ]]; then podman rm -f "$cid" >/dev/null; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
copy_tree() {
    local ref
    ref=$(sed -n "s/^ARG $1=//p" Containerfile)
    [[ "$ref" =~ @sha256:[a-f0-9]{64}$ ]]
    cid=$(podman create --network none --entrypoint /bin/true "$ref")
    podman cp "$cid:$2" "$tmp/$3"
    podman rm "$cid" >/dev/null
    cid=
}
shopt -s nullglob
copy_tree BASE_IMAGE /usr/lib/modules base
base_kernels=("$tmp"/base/*/vmlinuz)
if (( ${#base_kernels[@]} != 1 )); then
    echo "Expected one base vmlinuz payload" >&2
    exit 1
fi
cp "${base_kernels[0]}" "$out/work"
copy_tree BASE_IMAGE /usr/lib/efi/grub2 grub
base_grubs=("$tmp"/grub/*/EFI/*/grubx64.efi)
if (( ${#base_grubs[@]} != 1 )); then
    echo "Expected one base grubx64.efi payload" >&2
    exit 1
fi
cp "${base_grubs[0]}" "$out/grubx64.efi"
copy_tree AKMODS_IMAGE /kernel-rpms ogc
copy_tree AKMODS_NVIDIA_IMAGE /rpms/kmods nv
version=$(sed -n 's/^ARG NVIDIA_DRIVER_VERSION=//p' Containerfile)
cd "$tmp"
core=(ogc/kernel-core-[0-9]*.rpm)
driver=(nv/kmod-nvidia-*-"$version"-*.rpm)
if (( ${#core[@]} != 1 || ${#driver[@]} != 1 )); then
    echo "Expected one OGC kernel and matching NVIDIA $version RPM" >&2
    exit 1
fi
bsdtar -xf "${core[0]}" '*/modules/*/vmlinuz'
bsdtar -xf "${driver[0]}" '*/modules/*/extra/nvidia/*.ko.xz'
shopt -s globstar
cp **/modules/*/vmlinuz "$out/gaming"
cp **/modules/*/extra/nvidia/*.ko.xz "$out/"
