set allow-duplicate-recipes
set ignore-comments

_default:
    #!/usr/bin/bash
    ujust --list --list-heading $'Available commands:\n' --list-prefix $' - '

import "/usr/share/ublue-os/just/10-update.just"
import "/usr/share/ublue-os/just/20-system.just"
import "/usr/share/ublue-os/just/30-tailscale.just"
import "/usr/share/ublue-os/just/40-incus.just"
import? "/usr/share/ublue-os/just/60-custom.just"
