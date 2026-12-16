#!/bin/sh
# shellcheck shell=sh
# Common interactive shell aliases and ls colors (Hummingbird os-minimal does
# not ship Fedora's colorls.sh).
case "$-" in
    *i*)
        if [ -z "${LS_COLORS-}" ] && command -v dircolors >/dev/null 2>&1; then
            eval "$(dircolors -b)"
        fi
        alias ls='ls --color=auto'
        alias ll='ls -la'
        alias la='ls -A'
        alias l='ls -CF'
        alias l.='ls -d .* --color=auto'
        ;;
esac
