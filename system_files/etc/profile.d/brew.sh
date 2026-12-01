# Skip system and greeter accounts (UID < 1000, including root and cosmic-greeter
# under xdm_t): /home/linuxbrew/.linuxbrew is owned by UID 1000 and should neither
# be executed by privileged/greeter domains nor trigger SELinux xdm_t denials.
if [ "$(id -u)" -ge 1000 ] && [ -z "${HOMEBREW_PREFIX:-}" ] && [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
  case ":${PATH}:" in
    *":/home/linuxbrew/.linuxbrew/bin:"*) ;;
    *)
      eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv | grep -Ev '\bPATH=')"
      HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-/home/linuxbrew/.linuxbrew}"
      export PATH="${PATH}:${HOMEBREW_PREFIX}/bin:${HOMEBREW_PREFIX}/sbin"
      ;;
  esac
fi
