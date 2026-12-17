#!/usr/bin/env bash
# Run before dracut so early modules and the installed modules always match.
set -euo pipefail
[[ -n "${MOK_PAYLOAD:-}" ]] || exit 0
cd /tmp/signing/payload
sha256sum -c SHA256SUMS
echo "$MOK_PAYLOAD  SHA256SUMS" | sha256sum -c -
replace() {
    local source="$1" target="$2"
    echo "$(cat "$source.sha256")  $target" | sha256sum -c -
    cat "$source" > "$target"
    cmp "$source" "$target"
}
kernel=(/usr/lib/modules/*/vmlinuz)
[[ ${#kernel[@]} == 1 ]]
release=$(basename "$(dirname "${kernel[0]}")")
case "$1" in
    work) replace work "${kernel[0]}" ;;
    gaming|gaming-nvidia)
        replace gaming "${kernel[0]}"
        echo 'kargs = ["lockdown=integrity"]' > /usr/lib/bootc/kargs.d/10-gaming-lockdown.toml
        ;;
    *) exit 1 ;;
esac
if [[ "$1" == gaming-nvidia ]]; then
    for mod in /usr/lib/modules/"$release"/extra/nvidia/*.ko.xz; do
        replace "${mod##*/}" "$mod"
    done
    depmod -a "$release"
fi
# Bind the MOK-signed ISO GRUB binary to the RPM-owned upstream grubx64.efi
# without modifying the RPM-owned installed bootloader under /usr/lib/efi.
grubs=(/usr/lib/efi/grub2/*/EFI/*/grubx64.efi)
[[ ${#grubs[@]} == 1 ]]
echo "$(cat grubx64.efi.sha256)  ${grubs[0]}" | sha256sum -c -
install -Dm644 grubx64.efi /usr/share/gelatinous/secure-boot/grubx64.efi
cmp grubx64.efi /usr/share/gelatinous/secure-boot/grubx64.efi
install -Dm644 gelatinous.der /usr/share/gelatinous/secure-boot/gelatinous.der
