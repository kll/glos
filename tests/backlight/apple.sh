#!/usr/bin/bash
set -euo pipefail
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
sed -e "s|cd /sys/bus/usb|cd $root|" -e 's|/usr/sbin/modprobe appledisplay|touch loaded|' \
    -e '/echo .* > drivers\/usbhid\/unbind/a\        rm "$iface/driver"' \
    system_files/common/usr/libexec/gelatinous-apple-cinema-bind > "$root/bind"
cd "$root"
mkdir -p drivers/{appledisplay,usbhid} devices/1-2{,:1.0}
bash bind
test ! -e loaded
echo 05ac > devices/1-2/idVendor
echo 9226 > devices/1-2/idProduct
echo 00 > devices/1-2:1.0/bInterfaceNumber
echo 03 > devices/1-2:1.0/bInterfaceClass
ln -s "$root/drivers/usbhid" devices/1-2:1.0/driver
bash bind
grep -Fxq 1-2:1.0 drivers/usbhid/unbind
grep -Fxq 1-2:1.0 drivers/appledisplay/bind
ln -s "$root/drivers/appledisplay" devices/1-2:1.0/driver
rm loaded
bash bind
test ! -e loaded
