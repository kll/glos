# Gelatinous OS

Custom **COSMIC** `bootc` OS images built on **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`) and hosted on GitLab (`registry.gitlab.com`).

See [docs/design.md](docs/design.md) for architecture, target image flavors (`work`, `gaming`, `gaming-nvidia`), and rollout milestones.

## Current Status — Milestone 1

Milestone 1 delivers a minimal, single-repo bootable COSMIC desktop prototype built directly with `podman`, `Containerfile`, RPMs, and `bootc`:

- **Base:** `quay.io/hummingbird-community/os-minimal:latest@sha256:dd49f1ee822ae315ffa4a67dd6eed4126ef8da244311e757bb4fd77aa31b619a` (`kernel-7.3.6-200.fc44.x86_64`, `systemd-261.2`, `bootc-1.17.4`, `selinux-policy-targeted-45.26-1.hum1`).
- **Desktop & Display Manager:** Fedora 44 COSMIC session (`cosmic-session`, `cosmic-comp`, `cosmic-panel`, `cosmic-applets`, `cosmic-launcher`, `pop-launcher`, `xdg-desktop-portal-cosmic`, `cosmic-wallpapers`), `greetd` + `greetd-selinux` + `cosmic-greeter` (`cosmic-greeter.service` / `cosmic-greeter-daemon.service`), Mesa/Xwayland, PipeWire + WirePlumber, `accountsservice`, `power-profiles-daemon`, `upower`, `bluez`, and `glibc-all-langpacks` — without GNOME Shell, Mutter, GDM, or `rpm-ostree`.
- **Validation:** Passes `bootc container lint --fatal-warnings`, installs to an `ext4` disk via `bootc install to-disk`, and boots in QEMU/KVM (OVMF UEFI, SELinux **Enforcing**, `cosmic-greeter` + COSMIC Wayland login).

## Repository Layout

- [Containerfile](Containerfile) — Multi-layer Hummingbird + COSMIC `bootc` image definition (bind-mounting build-only Fedora 44 repo/key so neither enters committed layers).
- [packages/cosmic.toml](packages/cosmic.toml) — Milestone 1 COSMIC & plumbing package manifest and forbidden-package assertions.
- [packages/fedora-44.repo](packages/fedora-44.repo), [packages/RPM-GPG-KEY-fedora-44-primary](packages/RPM-GPG-KEY-fedora-44-primary) — Build-only Fedora 44 repository and GPG key (`priority=90`, leaving Hummingbird `priority=10` authoritative).
- [system_files/](system_files/) — Minimal desktop systemd presets (`85-gelatinous-desktop.preset`), locale config, `greetd` `tmpfiles.d`, and `systemd-remount-fs` / `systemd-resolved` drop-ins.
- [scripts/](scripts/) — Build, service/SELinux setup, cleanup/lint, disk image creation, and QEMU/KVM verification scripts.
- [Justfile](Justfile) — Task shortcuts wrapping `scripts/`.

## Local Build & VM Verification

All scripts work rootlessly with `podman`, `qemu-system-x86_64`, `/dev/kvm`, and `/usr/libexec/virtiofsd` (and automatically use `sudo podman` when passwordless root is available):

```bash
# 1. Build & lint the default image (SSH disabled)
./scripts/build-image.sh

# 2. Build the local VM diagnostic tag (enables sshd in the test image only)
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh

# 3. Install to a bootable 20G sparse ext4 disk image (output/bootable.raw)
./scripts/build-disk.sh localhost/gelatinous-cosmic:vm-test

# 4. Run automated QEMU/KVM boot, SELinux, greeter, and COSMIC login checks
./scripts/verify-vm.sh output/bootable.raw

# Optional: boot interactively (VNC on 127.0.0.1:5900, SSH on 127.0.0.1:2222)
./scripts/boot-vm.sh output/bootable.raw
```

If `just` is installed, equivalent recipes are available (`just build`, `just build-debug`, `just disk`, `just verify-vm`, `just boot-vm`).
