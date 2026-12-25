# vim: set ft=make :

# Manage opt-in Incus container/VM daemon, subuid/subgid, group membership, and firewalld bridge (status | enable | disable | cancel)
incus ACTION="prompt":
    #!/usr/bin/bash
    set -euo pipefail
    ACTION_VALUE="${1:-prompt}"
    current_user="$(id -un)"

    unit_enabled() {
        if systemctl is-enabled --quiet "$1" 2>/dev/null; then
            echo "yes"
        else
            echo "no"
        fi
    }

    unit_active() {
        if systemctl is-active --quiet "$1" 2>/dev/null; then
            echo "yes"
        else
            echo "no"
        fi
    }

    in_incus_admin() {
        if id -nG "${current_user}" 2>/dev/null | grep -qw incus-admin; then
            echo "yes"
        else
            echo "no"
        fi
    }

    firewalld_incusbr0() {
        if ! systemctl is-active --quiet firewalld.service 2>/dev/null; then
            echo "firewalld-inactive"
            return 0
        fi
        local zone
        zone="$(firewall-cmd --get-zone-of-interface=incusbr0 2>/dev/null || true)"
        if [[ -n "${zone}" ]]; then
            echo "${zone}"
        elif firewall-cmd --permanent --zone=trusted --query-interface=incusbr0 >/dev/null 2>&1; then
            echo "trusted (permanent)"
        else
            echo "unset"
        fi
    }

    print_status() {
        local sock_en sock_act start_en start_act admin subuid_ok subgid_ok fw_zone
        sock_en="$(unit_enabled incus.socket)"
        sock_act="$(unit_active incus.socket)"
        start_en="$(unit_enabled incus-startup.service)"
        start_act="$(unit_active incus-startup.service)"
        admin="$(in_incus_admin)"
        subuid_ok="no"
        subgid_ok="no"
        if grep -q '^root:' /etc/subuid 2>/dev/null; then subuid_ok="yes"; fi
        if grep -q '^root:' /etc/subgid 2>/dev/null; then subgid_ok="yes"; fi
        fw_zone="$(firewalld_incusbr0)"
        echo "incus.socket:          enabled=${sock_en}, active=${sock_act}"
        echo "incus-startup.service: enabled=${start_en}, active=${start_act}"
        echo "incus-admin group:     ${current_user}=${admin}"
        echo "root subuid/subgid:    subuid=${subuid_ok}, subgid=${subgid_ok}"
        echo "firewalld incusbr0:    ${fw_zone}"
    }

    ensure_root_subids() {
        # Reserve 1000000..1000999999 for root/Incus, disjoint from desktop users (100000..165535).
        sudo /usr/bin/bash -euo pipefail -c '
            touch /etc/subuid /etc/subgid
            chmod 0644 /etc/subuid /etc/subgid
            changed=0
            if ! grep -q "^root:" /etc/subuid; then
                usermod --add-subuids 1000000-1000999999 root
                changed=1
            fi
            if ! grep -q "^root:" /etc/subgid; then
                usermod --add-subgids 1000000-1000999999 root
                changed=1
            fi
            if [[ "${changed}" -eq 1 ]]; then
                restorecon /etc/subuid /etc/subgid 2>/dev/null || true
            fi
        '
    }

    ensure_incus_admin_group() {
        local user="$1"
        sudo /usr/bin/bash -euo pipefail -c '
            user="$1"
            if ! grep -q "^incus-admin:" /etc/group && grep -q "^incus-admin:" /usr/lib/group 2>/dev/null; then
                grep "^incus-admin:" /usr/lib/group >> /etc/group
            fi
            if ! getent group incus-admin >/dev/null 2>&1; then
                echo "ERROR: incus-admin group does not exist" >&2
                exit 1
            fi
            if ! id -nG "${user}" | grep -qw incus-admin; then
                usermod -aG incus-admin "${user}"
            fi
        ' _ "${user}"
    }

    case "${ACTION_VALUE,,}" in
        status)
            print_status
            exit 0
            ;;
        cancel)
            exit 0
            ;;
        enable)
            SELECTED_ACTION="enable"
            ;;
        disable)
            SELECTED_ACTION="disable"
            ;;
        prompt)
            print_status
            echo ""
            options=()
            if [[ "$(unit_enabled incus.socket)" != "yes" || "$(unit_active incus.socket)" != "yes" || "$(in_incus_admin)" != "yes" ]]; then
                options+=("Enable Incus (socket + startup + incus-admin + firewalld)")
            fi
            if [[ "$(unit_enabled incus.socket)" == "yes" || "$(unit_active incus.socket)" == "yes" || "$(unit_enabled incus-startup.service)" == "yes" ]]; then
                options+=("Disable Incus (keep instances & pools)")
            fi
            options+=("Cancel")
            choice="$(gum choose --header="Configure Incus" "${options[@]}")"
            case "${choice}" in
                "Enable Incus"*) SELECTED_ACTION="enable" ;;
                "Disable Incus"*) SELECTED_ACTION="disable" ;;
                *) exit 0 ;;
            esac
            ;;
        *)
            echo "ERROR: unknown action '${ACTION_VALUE}' (expected status | enable | disable | cancel)" >&2
            exit 1
            ;;
    esac

    if [[ "$(id -u)" -eq 0 ]]; then
        echo "ERROR: Run this command as your regular desktop user, not root." >&2
        exit 1
    fi

    case "${SELECTED_ACTION}" in
        enable)
            ensure_root_subids
            ensure_incus_admin_group "${current_user}"
            sudo systemctl enable --now incus.socket incus-startup.service
            if systemctl is-active --quiet firewalld.service 2>/dev/null; then
                if ! sudo firewall-cmd --permanent --zone=trusted --query-interface=incusbr0 >/dev/null 2>&1; then
                    sudo firewall-cmd --permanent --zone=trusted --add-interface=incusbr0
                    sudo firewall-cmd --reload
                fi
            fi
            echo "Incus enabled (incus.socket + incus-startup.service active, ${current_user} added to incus-admin)."
            echo "Note: log out and back in (or run 'newgrp incus-admin') for group access to take effect."
            echo "Then run 'incus admin init' once to configure storage (btrfs) and networking (incusbr0)."
            ;;
        disable)
            sudo systemctl disable --now incus-startup.service incus.socket incus.service incus-user.socket incus-user.service 2>/dev/null || true
            if systemctl is-active --quiet firewalld.service 2>/dev/null; then
                if sudo firewall-cmd --permanent --zone=trusted --query-interface=incusbr0 >/dev/null 2>&1; then
                    sudo firewall-cmd --permanent --zone=trusted --remove-interface=incusbr0
                    sudo firewall-cmd --reload
                fi
            fi
            echo "Incus services disabled (existing instances and storage pools were left intact)."
            echo "To remove ${current_user} from incus-admin: sudo gpasswd -d ${current_user} incus-admin"
            ;;
    esac
