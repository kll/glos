# Default user zsh configuration for Gelatinous OS.
# Presence of ~/.zshrc prevents zsh-newuser-install from prompting on first launch.

HISTFILE="${HOME}/.zsh_history"
HISTSIZE=10000
SAVEHIST=10000
setopt APPEND_HISTORY HIST_IGNORE_DUPS SHARE_HISTORY

autoload -Uz compinit
compinit

bindkey -e
# Bind common navigation keys (terminfo + standard xterm/VT sequences).
[[ -n "${terminfo[khome]-}" ]] && bindkey -- "${terminfo[khome]}" beginning-of-line
[[ -n "${terminfo[kend]-}" ]]  && bindkey -- "${terminfo[kend]}"  end-of-line
[[ -n "${terminfo[kdch1]-}" ]] && bindkey -- "${terminfo[kdch1]}" delete-char
[[ -n "${terminfo[kich1]-}" ]] && bindkey -- "${terminfo[kich1]}" overwrite-mode
[[ -n "${terminfo[kpp]-}" ]]   && bindkey -- "${terminfo[kpp]}"   up-line-or-history
[[ -n "${terminfo[knp]-}" ]]   && bindkey -- "${terminfo[knp]}"   down-line-or-history
bindkey '^[[H'    beginning-of-line
bindkey '^[[F'    end-of-line
bindkey '^[OH'    beginning-of-line
bindkey '^[OF'    end-of-line
bindkey '^[[3~'   delete-char
bindkey '^[[1;5C' forward-word
bindkey '^[[1;5D' backward-word
