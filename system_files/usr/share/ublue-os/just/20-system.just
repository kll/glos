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
