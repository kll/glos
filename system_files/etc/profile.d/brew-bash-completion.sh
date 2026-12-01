#!/bin/sh
# shellcheck shell=sh disable=SC1091,SC3028,SC3054
# Skip system, greeter, nobody, and DynamicUser accounts (only regular human
# UIDs 1000..59999) so interactive root shells (sudo -i, su -, TTY) never run
# or source UID-1000-writable Homebrew binaries or completion scripts.
if [ -n "${BASH_VERSION-}" ] && [ -n "${PS1-}" ] && [ -z "${BREW_BASH_COMPLETION-}" ]; then
    _brew_uid="$(id -u)"
    if [ "${_brew_uid}" -ge 1000 ] && [ "${_brew_uid}" -lt 60000 ]; then
        if [ "${BASH_VERSINFO[0]}" -gt 4 ] ||
            { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
            if [ -O /home/linuxbrew/.linuxbrew ] && [ -w /home/linuxbrew/.linuxbrew ] && [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
                if ! test -L /home/linuxbrew/.linuxbrew/etc/bash_completion.d/brew; then
                    /home/linuxbrew/.linuxbrew/bin/brew completions link > /dev/null
                fi
            fi
            if test -d /home/linuxbrew/.linuxbrew/etc/bash_completion.d; then
                for rc in /home/linuxbrew/.linuxbrew/etc/bash_completion.d/*; do
                    if test -r "$rc"; then
                        . "$rc"
                    fi
                done
                unset rc
            fi
        fi
        BREW_BASH_COMPLETION=1
        export BREW_BASH_COMPLETION
    fi
    unset _brew_uid
fi
