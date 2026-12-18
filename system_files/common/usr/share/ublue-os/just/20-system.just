# vim: set ft=make :

# Boot into this device's UEFI firmware setup screen
bios:
    #!/usr/bin/bash
    set -euo pipefail
    if [[ ! -d /sys/firmware/efi ]]; then
        echo "Rebooting to legacy BIOS from OS is not supported."
        exit 1
    fi
    if gum confirm "Reboot into UEFI firmware setup?"; then
        systemctl reboot --firmware-setup
    fi

# Prune unused Podman images/volumes and unused Flatpak runtimes
clean-system:
    #!/usr/bin/bash
    set -euo pipefail
    if gum confirm "Prune unused (dangling) Podman images and volumes?"; then
        echo "Images that would be pruned:"
        /usr/bin/podman image ls --filter dangling=true 2>/dev/null || true
        echo "Volumes that would be pruned:"
        /usr/bin/podman volume ls --filter dangling=true --quiet 2>/dev/null || true
        if gum confirm "Proceed with pruning Podman images and volumes?"; then
            /usr/bin/podman image prune -f
            /usr/bin/podman volume prune -f
        fi
    fi
    flatpak uninstall --unused

# Show bootc deployment and automatic update timer status
status:
    #!/usr/bin/bash
    set -euo pipefail
    bootc status
    echo ""
    echo "uupd.timer: $(systemctl is-enabled uupd.timer 2>/dev/null || true)"

# Enroll the Secure Boot MOK shipped with this build
enroll-secure-boot-key:
    #!/usr/bin/bash
    set -euo pipefail
    CERT="/usr/share/gelatinous/secure-boot/gelatinous.der"
    authority="Gelatinous"
    if [[ ! -s "$CERT" ]]; then
        CERT="/usr/share/ublue-os/etc/pki/akmods/certs/akmods-ublue.der"
        authority="Universal Blue"
    fi
    if [[ ! -d /sys/firmware/efi ]]; then
        echo "UEFI firmware is required to enroll a Secure Boot MOK." >&2
        exit 1
    fi
    if [[ ! -f "${CERT}" ]]; then
        echo "ERROR: Secure Boot MOK certificate not found at ${CERT}" >&2
        exit 1
    fi
    if ! command -v mokutil >/dev/null 2>&1; then
        echo "ERROR: mokutil is not installed." >&2
        exit 1
    fi

    set +e
    test_out="$(mokutil --test-key "${CERT}" 2>&1)"
    test_rc=$?
    set -e
    if [[ "${test_rc}" -eq 1 ]] && grep -qE "already enrolled|already in the enrollment request|already in the built-in trusted keyring" <<<"${test_out}"; then
        if grep -q "already in the enrollment request" <<<"${test_out}"; then
            echo "${authority} Secure Boot MOK is already queued for enrollment."
            echo 'Reboot and select "Enroll MOK" in the blue MOK Manager screen to complete enrollment.'
            exit 0
        fi
        echo "${authority} Secure Boot MOK is already enrolled on this system."
        exit 0
    elif [[ "${test_rc}" -ne 0 ]]; then
        echo "ERROR: failed to check MOK enrollment state: ${test_out}" >&2
        exit "${test_rc}"
    fi

    sb_state="$(mokutil --sb-state 2>/dev/null || true)"
    if [[ -n "${sb_state}" ]]; then
        echo "Current Secure Boot state: ${sb_state}"
    fi
    echo "This will queue ${authority} MOK (${CERT}) for UEFI Secure Boot."
    echo "Verify the certificate fingerprint before enrolling this signing authority."
    sha256sum "$CERT"
    if ! gum confirm "Queue ${authority} Secure Boot MOK for enrollment on next reboot?"; then
        exit 0
    fi

    sudo mokutil --timeout -1
    echo ""
    echo "Enter a temporary one-time password for MOK enrollment (you will enter it once in MOK Manager on next reboot; US QWERTY layout)."
    sudo mokutil --import "${CERT}"
    echo ""
    echo 'MOK enrollment queued. On next reboot, select "Enroll MOK" -> "Continue" -> "Yes", enter the password you just set, then select "Reboot".'

# Show detected backlights and driver state without changing brightness
backlight-info:
    #!/usr/bin/bash
    shopt -s nullglob
    echo "Display backlights"
    for dev in /sys/bus/usb/devices/*; do
        [[ -r $dev/idVendor && $(<"$dev/idVendor") == 05ac && $(<"$dev/idProduct") == 9226 ]] || continue
        for iface in "$dev":*.0; do
            driver=$(readlink "$iface/driver")
            echo "Apple Cinema 05ac:9226 driver ${driver##*/}"
        done
    done
    for b in /sys/class/backlight/*; do
        echo "${b##*/} $(cat "$b/actual_brightness")/$(cat "$b/max_brightness")"
    done
    modinfo appledisplay >/dev/null || echo "Missing appledisplay"
    systemctl show gelatinous-apple-cinema-bind.service -p Result -p LoadState
    echo "Keyboard backlights"
    modinfo uleds >/dev/null || echo "Missing uleds"
    for b in /sys/class/leds/*kbd_backlight*; do
        echo "${b##*/} $(cat "$b/brightness")/$(cat "$b/max_brightness")"
    done
    for h in /sys/class/hidraw/*; do
        [[ $(od -An -tx1 -N7 "$h/device/report_descriptor" 2>/dev/null | tr -d " ") == 0660ff0961a101 ]] || continue
        id=$(sed -n 's/^HID_ID=0003:0000\(....\):0000\(....\)$/\1:\2/p' "$h/device/uevent")
        [[ -n $id ]] || continue
        unit="gelatinous-via-backlight@${h##*/}.service"
        echo "${h##*/} $id $(systemctl show "$unit" -p ActiveState -p Result -p StatusText --value | xargs)"
    done
    busctl --timeout=2s --auto-start=no call org.freedesktop.UPower /org/freedesktop/UPower org.freedesktop.UPower EnumerateKbdBacklights || echo "UPower enumeration unavailable"
    exit 0
