# Skip system, greeter, nobody, and DynamicUser accounts (only regular human
# UIDs 1000..59999): /home/linuxbrew/.linuxbrew is owned by UID 1000 and must
# never be executed by privileged/greeter domains or trigger SELinux xdm_t denials.
_brew_uid="$(id -u)"
if [ "${_brew_uid}" -ge 1000 ] && [ "${_brew_uid}" -lt 60000 ] && [ -z "${HOMEBREW_PREFIX:-}" ] && [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
  case ":${PATH}:" in
    *":/home/linuxbrew/.linuxbrew/bin:"*) ;;
    *)
      eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv | grep -Ev '\bPATH=')"
      HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-/home/linuxbrew/.linuxbrew}"
      export PATH="${PATH}:${HOMEBREW_PREFIX}/bin:${HOMEBREW_PREFIX}/sbin"
      ;;
  esac
fi
unset _brew_uid
