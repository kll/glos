# Gelatinous OS

Custom **COSMIC** `bootc` OS images built on **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`) and hosted on GitLab (`registry.gitlab.com`).

See [docs/design.md](docs/design.md) for architecture, target image flavors (`work`, `gaming`, `gaming-nvidia`), and rollout milestones.

## Current Status — Milestone 1

Milestone 1 delivers a minimal, single-repo bootable COSMIC desktop prototype built directly with `podman`, `Containerfile`, RPMs, and `bootc`:

- **Base:** `quay.io/hummingbird-community/os-minimal:latest@sha256:dd49f1ee822ae315ffa4a67dd6eed4126ef8da244311e757bb4fd77aa31b619a` (`kernel-7.3.6-200.fc44.x86_64`, `systemd-261.2`, `bootc-1.17.4`, `selinux-policy-targeted-45.26-1.hum1`).
- **Desktop & Display Manager:** Fedora 44 COSMIC session (`cosmic-session`, `cosmic-comp`, `cosmic-panel`, `cosmic-applets`, `cosmic-launcher`, `pop-launcher`, `xdg-desktop-portal-cosmic`, `cosmic-wallpapers`), `greetd` + `greetd-selinux` + `cosmic-greeter` (`cosmic-greeter.service` / `cosmic-greeter-daemon.service`), Mesa/Xwayland, PipeWire + WirePlumber, `accountsservice`, `power-profiles-daemon`, `upower`, `bluez`, and `glibc-all-langpacks` — without GNOME Shell, Mutter, GDM, or `rpm-ostree`.
- **Update policy:** `bootc-fetch-apply-updates.timer` is disabled in the preset, so Milestone 1 installs do not auto-update in the background (until `uupd` is introduced in Milestone 2).
- **Validation:** Passes `bootc container lint --fatal-warnings`, installs to an `ext4` disk via `bootc install to-disk`, and boots in QEMU/KVM (OVMF UEFI, SELinux **Enforcing**, `cosmic-greeter` + COSMIC Wayland login).

## Repository Layout

- [Containerfile](Containerfile) — Multi-layer Hummingbird + COSMIC `bootc` image definition (bind-mounting build-only Fedora 44 repo/key and caching `libdnf5` so none enter committed layers).
- [packages/cosmic.toml](packages/cosmic.toml) — Milestone 1 COSMIC & plumbing package manifest and forbidden-package assertions.
- [packages/fedora-44.repo](packages/fedora-44.repo), [packages/RPM-GPG-KEY-fedora-44-primary](packages/RPM-GPG-KEY-fedora-44-primary) — Build-only Fedora 44 metalink repositories and GPG key (`priority=90`, leaving Hummingbird `priority=10` authoritative). Both the repo/key files and the imported Fedora 44 rpmdb pubkey (`gpg-pubkey-36f612dc*`) are excluded/erased from the committed image.
- [system_files/](system_files/) — Desktop systemd system/user presets (`85-gelatinous-desktop.preset`), `bootc` `kargs.d` override (`00-base.toml` removing the server `ttyS0` console), locale config, `greetd` `tmpfiles.d`, and `systemd-remount-fs` composefs drop-in.
- [scripts/](scripts/) — Build, service/SELinux setup, cleanup/lint, disk image creation, and QEMU/KVM verification scripts.
- [Justfile](Justfile) — Task shortcuts wrapping `scripts/`.

## Local Build & VM Verification

All scripts run rootlessly with `podman`, `qemu-system-x86_64`, `/dev/kvm`, and `/usr/libexec/virtiofsd`. Only [scripts/build-disk.sh](scripts/build-disk.sh) supports an opt-in rootful `sudo podman` path via `ROOTFUL=1`; all other scripts are unprivileged.

```bash
# 1. Build & lint the default image (SSH disabled, no default login user)
./scripts/build-image.sh

# 2. Build the local VM diagnostic tag (enables sshd in the test image only)
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh

# 3. Install to a bootable 20G sparse ext4 disk image (output/bootable.raw)
#    Defaults to localhost/gelatinous-cosmic:vm-test and injects a disposable
#    VM SSH key + ttyS0 serial karg. For :dev disks, no SSH key is injected
#    unless INJECT_SSH_KEY=1 is set.
./scripts/build-disk.sh localhost/gelatinous-cosmic:vm-test

# 4. Run automated QEMU/KVM boot, SELinux, greeter, and COSMIC login checks
./scripts/verify-vm.sh output/bootable.raw

# Optional: smoke-boot a :dev disk (no SSH key/sshd) to cosmic-greeter
OUT_DIR=output/dev-smoke ./scripts/build-disk.sh localhost/gelatinous-cosmic:dev
GREETER_ONLY=1 ./scripts/verify-vm.sh output/dev-smoke/bootable.raw

# Optional: boot interactively in disposable -snapshot mode (VNC on 127.0.0.1:5900,
# SSH on 127.0.0.1:2222 for :vm-test; images ship with no default desktop user)
./scripts/boot-vm.sh output/bootable.raw
```

If `just` is installed, equivalent recipes are available (`just build`, `just build-debug`, `just disk`, `just verify-vm`, `just boot-vm`).
