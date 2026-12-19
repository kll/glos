# vim: set ft=make :

alias toggle-tailscale := tailscale

# Manage Tailscale service, operator access, and systray (status | enable | disable | systray-on | systray-off | cancel)
tailscale ACTION="prompt":
    #!/usr/bin/bash
    set -euo pipefail
    ACTION_VALUE="${1:-prompt}"
    config_home="${XDG_CONFIG_HOME:-${HOME}/.config}"
    systray_desktop="${config_home}/autostart/tailscale-systray.desktop"
    current_user="$(id -un)"

    service_enabled="no"
    if systemctl is-enabled --quiet tailscaled.service 2>/dev/null; then
        service_enabled="yes"
    fi
    service_active="no"
    if systemctl is-active --quiet tailscaled.service 2>/dev/null; then
        service_active="yes"
    fi
    systray_autostart="no"
    if [[ -f "${systray_desktop}" ]] || systemctl --user is-enabled --quiet tailscale-systray.service 2>/dev/null; then
        systray_autostart="yes"
    fi

    # Sets OPERATOR_QUERY_OK=1/0 and OPERATOR_VALUE to distinguish unset ("") from query failure.
    OPERATOR_QUERY_OK=0
    OPERATOR_VALUE=""
    query_operator() {
        OPERATOR_QUERY_OK=0
        OPERATOR_VALUE=""
        local prefs_json
        if prefs_json="$(/usr/bin/tailscale --socket=/run/tailscale/tailscaled.sock debug prefs 2>/dev/null)"; then
            if OPERATOR_VALUE="$(python3 -c 'import json, sys; print(json.load(sys.stdin).get("OperatorUser", ""))' <<<"${prefs_json}" 2>/dev/null)"; then
                OPERATOR_QUERY_OK=1
            fi
        fi
    }

    print_status() {
        local op="unavailable (service inactive)"
        if [[ "${service_active}" == "yes" ]]; then
            query_operator
            if [[ "${OPERATOR_QUERY_OK}" == "1" ]]; then
                op="${OPERATOR_VALUE:-none}"
            else
                op="unknown (query failed)"
            fi
        fi
        local tray_running="no"
        if pgrep -u "$(id -u)" -f '(^|/)[t]ailscale systray( |$)' >/dev/null 2>&1; then
            tray_running="yes"
        fi
        echo "tailscaled.service: enabled=${service_enabled}, active=${service_active}"
        echo "tailscale operator: ${op}"
        echo "tailscale systray:  autostart=${systray_autostart}, running=${tray_running}"
    }

    stop_systray_unit() {
        if systemctl --user is-active --quiet tailscale-systray.service 2>/dev/null; then
            systemctl --user stop tailscale-systray.service 2>/dev/null || true
        fi
        if systemctl --user is-enabled --quiet tailscale-systray.service 2>/dev/null; then
            systemctl --user disable tailscale-systray.service 2>/dev/null || true
        fi
    }

    disable_systray() {
        rm -f "${systray_desktop}"
        stop_systray_unit
        pkill -u "$(id -u)" -f '(^|/)[t]ailscale systray( |$)' 2>/dev/null || true
    }

    enable_systray() {
        # Use freedesktop autostart rather than tailscale-systray.service (which upstream
        # ties to default.target and races graphical session startup: tailscale/tailscale#20311).
        # Pre-create autostart dir and verify the file exists: tailscale 1.102.5 can create
        # ~/.config without +x and still exit 0 when mkdir autostart fails.
        mkdir -p "${config_home}/autostart"
        XDG_CONFIG_HOME="${config_home}" /usr/bin/tailscale configure systray --enable-startup=freedesktop
        if [[ ! -f "${systray_desktop}" ]]; then
            echo "ERROR: failed to create ${systray_desktop}" >&2
            exit 1
        fi
        stop_systray_unit

        if [[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]]; then
            if ! pgrep -u "$(id -u)" -f '(^|/)[t]ailscale systray( |$)' >/dev/null 2>&1; then
                setsid -f /usr/bin/tailscale systray </dev/null >/dev/null 2>&1
                sleep 0.3
            fi
            if pgrep -u "$(id -u)" -f '(^|/)[t]ailscale systray( |$)' >/dev/null 2>&1; then
                echo "Tailscale systray autostart enabled and running."
            else
                echo "Tailscale systray autostart enabled (process did not stay running; check graphical tray support)."
            fi
        else
            echo "Tailscale systray autostart enabled (will start on next graphical login)."
        fi
    }

    ensure_service_and_operator() {
        if [[ "${service_enabled}" != "yes" || "${service_active}" != "yes" ]]; then
            sudo systemctl enable --now tailscaled.service
            service_enabled="yes"
            service_active="yes"
        fi
        local ready=0
        for _ in $(seq 1 40); do
            if [[ -S /run/tailscale/tailscaled.sock ]]; then
                query_operator
                if [[ "${OPERATOR_QUERY_OK}" == "1" ]]; then
                    ready=1
                    break
                fi
            fi
            sleep 0.25
        done
        if [[ "${ready}" != "1" ]]; then
            echo "ERROR: tailscaled local API at /run/tailscale/tailscaled.sock is not responding." >&2
            exit 1
        fi
        if [[ "${OPERATOR_VALUE}" == "${current_user}" ]]; then
            return 0
        fi
        if [[ -n "${OPERATOR_VALUE}" ]]; then
            if [[ -t 0 ]]; then
                if ! gum confirm "Replace existing Tailscale operator '${OPERATOR_VALUE}' with '${current_user}'?"; then
                    echo "Keeping existing Tailscale operator '${OPERATOR_VALUE}'."
                    return 0
                fi
            else
                echo "ERROR: Tailscale operator is already set to '${OPERATOR_VALUE}' (run interactively to confirm replacing it)." >&2
                exit 1
            fi
        fi
        sudo /usr/bin/tailscale --socket=/run/tailscale/tailscaled.sock set --operator="${current_user}"
        sudo rm -f /var/lib/tailscale/gelatinous-oem-operator
        OPERATOR_VALUE="${current_user}"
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
        systray-on)
            SELECTED_ACTION="systray-on"
            ;;
        systray-off)
            SELECTED_ACTION="systray-off"
            ;;
        prompt)
            print_status
            echo ""
            options=()
            if [[ "${service_enabled}" != "yes" || "${service_active}" != "yes" || "${OPERATOR_QUERY_OK}" != "1" || "${OPERATOR_VALUE}" != "${current_user}" ]]; then
                options+=("Enable Tailscale (service + operator + systray)")
            fi
            if [[ "${systray_autostart}" != "yes" ]]; then
                options+=("Enable systray only")
            else
                options+=("Disable systray only")
            fi
            if [[ "${service_enabled}" == "yes" || "${service_active}" == "yes" || "${systray_autostart}" == "yes" ]]; then
                options+=("Disable Tailscale (service + systray)")
            fi
            options+=("Cancel")
            choice="$(gum choose --header="Configure Tailscale" "${options[@]}")"
            case "${choice}" in
                "Enable Tailscale (service + operator + systray)") SELECTED_ACTION="enable" ;;
                "Enable systray only") SELECTED_ACTION="systray-on" ;;
                "Disable systray only") SELECTED_ACTION="systray-off" ;;
                "Disable Tailscale (service + systray)") SELECTED_ACTION="disable" ;;
                *) exit 0 ;;
            esac
            ;;
        *)
            echo "ERROR: unknown action '${ACTION_VALUE}' (expected status | enable | disable | systray-on | systray-off | cancel)" >&2
            exit 1
            ;;
    esac

    if [[ "$(id -u)" -eq 0 ]]; then
        echo "ERROR: Run this command as your regular desktop user, not root." >&2
        exit 1
    fi

    case "${SELECTED_ACTION}" in
        enable)
            ensure_service_and_operator
            enable_systray
            echo "Tailscale enabled (tailscaled.service active, operator=${OPERATOR_VALUE:-none})."
            ;;
        systray-on)
            enable_systray
            if [[ "${service_active}" != "yes" ]]; then
                echo "Note: tailscaled.service is not active; run 'ujust tailscale enable' to start it and set operator access."
            else
                query_operator
                if [[ "${OPERATOR_QUERY_OK}" == "1" && "${OPERATOR_VALUE}" != "${current_user}" ]]; then
                    echo "Note: current Tailscale operator is '${OPERATOR_VALUE:-none}'; run 'ujust tailscale enable' if you need operator access."
                fi
            fi
            ;;
        systray-off)
            disable_systray
            echo "Tailscale systray autostart disabled (tailscaled.service left unchanged)."
            ;;
        disable)
            disable_systray
            if [[ "${service_enabled}" == "yes" || "${service_active}" == "yes" ]]; then
                sudo systemctl disable --now tailscaled.service
            fi
            echo "Tailscale service and systray disabled."
            echo 'To revoke operator access while the service is stopped, run: sudo systemctl start tailscaled.service && sudo tailscale set --operator="" && sudo systemctl disable --now tailscaled.service'
            ;;
    esac
