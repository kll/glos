# Gelatinous OS

Custom **COSMIC** `bootc` OS images built on **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`) and hosted on GitLab (`registry.gitlab.com`).

See [docs/design.md](docs/design.md) for architecture, target image flavors (`work`, `gaming`, `gaming-nvidia`), and rollout milestones.

## Current Status — Milestone 2A

Milestone 2A delivers the common COSMIC `bootc` base on Fedora Hummingbird, ready to serve as the shared foundation for the `work`, `gaming`, and `gaming-nvidia` flavors:

- **Base & Kernel:** `quay.io/hummingbird-community/os-minimal:latest@sha256:3e84d368f37007499dde9b48dc4d4adede7baff4ca145ce2e677b44b64a040e4` (`kernel-7.3.6-200.fc44.x86_64` with the `kernel-ark!4899` btrfs `fs-verity` fix, `systemd-261.2`, `bootc-1.17.4`, `selinux-policy-targeted-45.26-1.hum1`).
- **Desktop & Display Manager:** Fedora 44 COSMIC session and core apps (`cosmic-session`, `cosmic-comp`, `cosmic-panel`, `cosmic-applets`, `cosmic-launcher`, `pop-launcher`, `xdg-desktop-portal-cosmic`, `cosmic-wallpapers`, `cosmic-files`, `cosmic-settings`, `cosmic-term`, `cosmic-edit`, `cosmic-player`, `cosmic-store`, `cosmic-monitor`), `greetd` + `greetd-selinux` + `cosmic-greeter`, Mesa/Xwayland, PipeWire + WirePlumber, `accountsservice`, `power-profiles-daemon`, `upower`, `bluez`, `gvfs`, `udisks2`, and `glibc-all-langpacks` — without GNOME Shell, Mutter, GDM, or `rpm-ostree`.
- **Plumbing, Tooling & Updates:** Explicit hardware firmware + `microcode_ctl` (with initramfs regenerated for `btrfs` + early CPU microcode), `btrfs-progs`, `flatpak` configured with a vendored Flathub remote, Podman + Distrobox, `ghcr.io/ublue-os/brew` (Homebrew), selective `ujust` recipes + generic hardware udev rules from `ghcr.io/projectbluefin/common`, and image-owned `uupd` (`v1.5.9`) with `bootc-fetch-apply-updates.{timer,service}` masked in `/etc`.
- **Validation:** Passes `bootc container lint --fatal-warnings`, installs to a `btrfs` disk via `bootc install to-disk`, and boots in QEMU/KVM (OVMF UEFI, SELinux **Enforcing**, `cosmic-greeter` + COSMIC Wayland login, `brew`, `ujust`, `uupd`, Flathub, and rootless `podman`/`distrobox`).

## Repository Layout

- [Containerfile](Containerfile) — Multi-layer Hummingbird + COSMIC `bootc` image definition (digest-pinned `brew` and `common` stages, bind-mounted Fedora 44 repo/key, and `libdnf5` cache so build-only inputs never enter committed layers).
- [packages/cosmic.toml](packages/cosmic.toml) — Milestone 2A common COSMIC, firmware, CLI, and plumbing package manifest and forbidden-package assertions.
- [packages/fedora-44.repo](packages/fedora-44.repo), [packages/RPM-GPG-KEY-fedora-44-primary](packages/RPM-GPG-KEY-fedora-44-primary) — Build-only Fedora 44 metalink repositories and GPG key (`priority=90`, leaving Hummingbird `priority=10` authoritative). Both the repo/key files and the imported Fedora 44 rpmdb pubkey (`gpg-pubkey-36f612dc*`) are excluded/erased from the committed image.
- [system_files/](system_files/) — Desktop systemd system/user presets (`85-gelatinous-desktop.preset`), `bootc` `kargs.d` override (`00-base.toml` removing the server `ttyS0` console), dracut `btrfs` config, vendored Flathub remote, Homebrew profile/fish UID-guard overrides, `uupd` config/units, `ujust` recipes, locale config, `greetd` `tmpfiles.d`, and `systemd-remount-fs` composefs drop-in.
- [scripts/](scripts/) — Build, base asset/initramfs staging, service/SELinux setup, cleanup/lint, disk image creation, and QEMU/KVM verification scripts.
- [Justfile](Justfile) — Task shortcuts wrapping `scripts/`.

## Local Build & VM Verification

All scripts run rootlessly with `podman`, `qemu-system-x86_64`, `/dev/kvm`, and `/usr/libexec/virtiofsd`. Only [scripts/build-disk.sh](scripts/build-disk.sh) supports an opt-in rootful `sudo podman` path via `ROOTFUL=1`; all other scripts are unprivileged.

```bash
# 1. Build & lint the default image (SSH disabled, no default login user)
./scripts/build-image.sh

# 2. Build the local VM diagnostic tag (enables sshd in the test image only)
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh

# 3. Install to a bootable 20G sparse btrfs disk image (output/bootable.raw;
#    override with FILESYSTEM=ext4 if needed). Defaults to
#    localhost/gelatinous-cosmic:vm-test and injects a disposable VM SSH key +
#    ttyS0 serial karg. For :dev disks, no SSH key is injected unless
#    INJECT_SSH_KEY=1 is set.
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
