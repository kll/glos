#!/usr/bin/fish
#shellcheck disable=all
# Skip system, greeter, nobody, and DynamicUser accounts (only regular human
# UIDs 1000..59999) so interactive root/system fish shells never run UID-1000-owned brew.
if status --is-interactive
    set -l _brew_uid (id -u)
    if test "$_brew_uid" -ge 1000 -a "$_brew_uid" -lt 60000 -a -x /home/linuxbrew/.linuxbrew/bin/brew
        /home/linuxbrew/.linuxbrew/bin/brew shellenv fish | source

        # Prioritize system binaries to prevent brew overriding things like dbus
        fish_add_path --move --append --path (brew --prefix)/bin (brew --prefix)/sbin

        if test -d (brew --prefix)/share/fish/completions
            set -ga fish_complete_path (brew --prefix)/share/fish/completions
        end
        if test -d (brew --prefix)/share/fish/vendor_completions.d
            set -ga fish_complete_path (brew --prefix)/share/fish/vendor_completions.d
        end
    end
end
