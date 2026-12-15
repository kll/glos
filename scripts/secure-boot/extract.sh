#!/usr/bin/env bash
# Copy only the pinned kernel payloads. Never execute the supplier images.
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
copy_tree BASE_IMAGE /usr/lib/modules base
cp "$tmp"/base/*/vmlinuz "$out/work"
copy_tree AKMODS_IMAGE /kernel-rpms ogc
copy_tree AKMODS_NVIDIA_IMAGE /rpms/kmods nv
version=$(sed -n 's/^ARG NVIDIA_DRIVER_VERSION=//p' Containerfile)
cd "$tmp"
shopt -s nullglob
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
