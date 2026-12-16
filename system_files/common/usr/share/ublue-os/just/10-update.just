# vim: set ft=make :

set positional-arguments

alias upgrade := update

# Update system image, Flatpaks, and Homebrew packages
update:
    #!/usr/bin/bash
    set -euo pipefail
    for svc in uupd.service uupd-manual.service; do
        # Type=oneshot units report ActiveState=activating (SubState=start) while
        # ExecStart is running, so `systemctl is-active` misses them. Exclude
        # auto-restart wait states so manual updates aren't blocked during backoff.
        active_state="$(systemctl show -P ActiveState "${svc}" 2>/dev/null || true)"
        sub_state="$(systemctl show -P SubState "${svc}" 2>/dev/null || true)"
        if [[ "${active_state}" == "active" || ( "${active_state}" == "activating" && "${sub_state}" == "start" ) ]]; then
            echo "updates are currently running (${svc}), use \`journalctl -fexu ${svc}\` to see logs"
            exit 1
        fi
    done
    echo "Starting OS image update..."
    upgrade_err="$(mktemp)"
    trap 'rm -f "${upgrade_err}"' EXIT
    exec 3>&1
    set +e
    # Hold the same root-only flock as uupd.service / uupd-manual.service around
    # `bootc upgrade` so a timer run or second manual update cannot overlap with
    # composefs state creation. (Flatpak/Brew steps below run outside this lock.)
    sudo /usr/bin/flock --close --nonblock --conflict-exit-code 75 /run/gelatinous/update.lock \
        bootc upgrade 2>&1 1>&3 | tee "${upgrade_err}" >&2
    upgrade_status=${PIPESTATUS[0]}
    set -e
    if [[ "${upgrade_status}" -eq 75 ]]; then
        echo "Another OS update is already in progress (uupd.service, uupd-manual.service, or another ujust update)." >&2
        exit 1
    elif [[ "${upgrade_status}" -ne 0 ]]; then
        # Work around composefs `bootc upgrade` returning non-zero when already
        # at the target fs-verity digest (projectbluefin/common#1417, #1562).
        if grep -qF "Target image has the same fs-verity digest as the existing" "${upgrade_err}"; then
            echo "System image is already up to date."
        else
            exit "${upgrade_status}"
        fi
    fi
    if flatpak remotes --system --columns=name 2>/dev/null | grep -q .; then
        flatpak update -y
    fi
    if flatpak remotes --user --columns=name 2>/dev/null | grep -q .; then
        flatpak update --user -y
    fi
    if [[ -O /home/linuxbrew/.linuxbrew/bin/brew ]]; then
        /home/linuxbrew/.linuxbrew/bin/brew upgrade
    fi

alias auto-update := toggle-updates

# Turn automatic updates on or off (pass enable, disable, or cancel)
toggle-updates ACTION="prompt":
    #!/usr/bin/bash
    set -euo pipefail
    ACTION_VALUE="${1:-prompt}"
    case "${ACTION_VALUE,,}" in
        enable)
            SELECTED_OPTION="Enable"
            ;;
        disable)
            SELECTED_OPTION="Disable"
            ;;
        cancel)
            exit 0
            ;;
        *)
            CURRENT_STATE="disabled"
            if systemctl is-enabled --quiet uupd.timer; then
                CURRENT_STATE="enabled"
            fi
            echo "Automatic updates are currently ${CURRENT_STATE}"
            SELECTED_OPTION="$(gum choose --header="Toggle automatic updates?" "Enable" "Disable" "Cancel")"
            [[ "${SELECTED_OPTION}" == "Cancel" || -z "${SELECTED_OPTION}" ]] && exit 0
            ;;
    esac

    if [[ "${SELECTED_OPTION}" == "Enable" ]]; then
        sudo systemctl enable --now uupd.timer
        echo "Updates have been enabled"
    elif [[ "${SELECTED_OPTION}" == "Disable" ]]; then
        sudo systemctl disable --now uupd.timer
        echo "Updates have been disabled"
    fi
