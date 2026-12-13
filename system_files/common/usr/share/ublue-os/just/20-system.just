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

# Enroll Universal Blue Secure Boot MOK (for gaming / gaming-nvidia kernels)
enroll-secure-boot-key:
    #!/usr/bin/bash
    set -euo pipefail
    CERT="/usr/share/ublue-os/etc/pki/akmods/certs/akmods-ublue.der"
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
            echo "Universal Blue Secure Boot MOK is already queued for enrollment."
            echo 'Reboot and select "Enroll MOK" in the blue MOK Manager screen to complete enrollment.'
            exit 0
        fi
        echo "Universal Blue Secure Boot MOK is already enrolled on this system."
        exit 0
    elif [[ "${test_rc}" -ne 0 ]]; then
        echo "ERROR: failed to check MOK enrollment state: ${test_out}" >&2
        exit "${test_rc}"
    fi

    sb_state="$(mokutil --sb-state 2>/dev/null || true)"
    if [[ -n "${sb_state}" ]]; then
        echo "Current Secure Boot state: ${sb_state}"
    fi
    echo "This will queue Universal Blue's 'ublue kernel' MOK (${CERT}) for UEFI Secure Boot."
    echo "It allows gaming and gaming-nvidia (OGC kernel + NVIDIA open modules) to boot with Secure Boot enabled."
    if ! gum confirm "Queue Universal Blue Secure Boot MOK for enrollment on next reboot?"; then
        exit 0
    fi

    sudo mokutil --timeout -1
    echo ""
    echo "Enter a temporary one-time password for MOK enrollment (you will enter it once in MOK Manager on next reboot; US QWERTY layout)."
    sudo mokutil --import "${CERT}"
    echo ""
    echo 'MOK enrollment queued. On next reboot, select "Enroll MOK" -> "Continue" -> "Yes", enter the password you just set, then select "Reboot".'
    echo 'If switching from work to gaming / gaming-nvidia with Secure Boot enabled, complete MOK enrollment on reboot before booting the gaming kernel.'
