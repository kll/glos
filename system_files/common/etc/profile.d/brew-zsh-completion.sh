#!/bin/sh
# shellcheck shell=sh disable=SC3028
# Wire Homebrew zsh completions into FPATH for regular human users (UIDs 1000..59999),
# matching the UID guard in brew.sh and brew-bash-completion.sh.
if [ -n "${ZSH_VERSION-}" ]; then
    _brew_uid="$(id -u)"
    if [ "${_brew_uid}" -ge 1000 ] && [ "${_brew_uid}" -lt 60000 ] && [ -d /home/linuxbrew/.linuxbrew/share/zsh/site-functions ]; then
        case ":${FPATH-}:" in
            *":/home/linuxbrew/.linuxbrew/share/zsh/site-functions:"*) ;;
            *)
                FPATH="/home/linuxbrew/.linuxbrew/share/zsh/site-functions${FPATH:+:${FPATH}}"
                export FPATH
                ;;
        esac
    fi
    unset _brew_uid
fi
