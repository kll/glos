# Gelatinous OS

Custom **COSMIC** `bootc` OS images built on **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`) and hosted on GitLab (`registry.gitlab.com`).

See [docs/design.md](docs/design.md) for architecture, target image flavors (`work`, `gaming`, `gaming-nvidia`), and rollout milestones.

## Current Status — Milestone 2B

Milestone 2B introduces the content-addressed kernel cache (`Containerfile.kernel`) and splits the shared COSMIC Hummingbird `bootc` base into all three target flavors:

- **Common Base (`base` stage in [Containerfile](Containerfile)):** Fedora Hummingbird (`quay.io/hummingbird-community/os-minimal:latest@sha256:3e84d368f37007499dde9b48dc4d4adede7baff4ca145ce2e677b44b64a040e4`) + Fedora 44 COSMIC session and core apps (`cosmic-session`, `cosmic-edit`, `cosmic-player`, `cosmic-store`, `cosmic-monitor`, etc.), `greetd` + `greetd-selinux` + `cosmic-greeter`, Mesa/Xwayland, PipeWire + WirePlumber, `accountsservice`, `power-profiles-daemon`, `upower`, `bluez`, `gvfs`, `udisks2`, `glibc-all-langpacks`, explicit hardware firmware + `microcode_ctl`, `btrfs-progs`, `flatpak` (Flathub remote), Podman + Distrobox, `ghcr.io/ublue-os/brew` (Homebrew), selective `ujust` recipes + generic hardware udev rules from `ghcr.io/projectbluefin/common`, and image-owned `uupd` (`v1.5.9`).
- **Kernel Cache ([Containerfile.kernel](Containerfile.kernel)):** Compiles OpenGamingCollective (`v7.3.6-ogc2`, commit `7a3cc79a446d0defb3cdf502a2a4d0fefb029e07`, seeded from Hummingbird's Fedora 7.3.6 `.config`) with the upstream btrfs `fs-verity` patch (`254e15591ee4`) and stripped, Zstd-compressed NVIDIA `620.73.04` open kernel modules (`kernel-open`, SHA-256-verified `.run`) once into a content-tagged `scratch` OCI artifact (`localhost/gelatinous-kernel-cache:<hash>`).
- **`work` flavor:** Common COSMIC base + Hummingbird's Fedora-signed kernel (`7.3.6-200.fc44.x86_64`, zero out-of-tree kmods) + kernel lockdown/sysctl/modprobe hardening ([system_files/work/](system_files/work/); note `lockdown=integrity` disables hibernation and `hfs`/`hfsplus` blacklisting disables Mac HFS/HFS+ mounts). Ordered ahead of `kernel-cache` so `work` builds independently with Secure Boot support (verified with OVMF `SECURE_BOOT=1` and `lockdown=integrity`).
- **`gaming` flavor:** Common COSMIC base + OGC `7.3.6-ogc2` kernel (`4,900` Zstd `.ko.zst` modules, `MODULE_COMPRESS_ALL=y`, compressed firmware loading, `memcg`/`psi`, `sched_ext`, `ntsync`, `binderfs`) + `x86_64` `gamescope`, `gamemode`, `mangohud`, `steam-devices`, `vulkan-tools` + Dakota-style isolated native Steam (`steam-launcher 1.0.0.87` + extracted Fedora 44 `.i686` runtime including `mangohud.i686` staged in `/usr/lib/i386-linux-gnu` and `/usr/lib/ld-linux.so.2`, registered via `/etc/ld.so.conf.d/00-i386-linux-gnu.conf`, zero `.i686` RPMs in the host rpmdb).
- **`gaming-nvidia` flavor:** `gaming-base` + stripped/Zstd NVIDIA `620.73.04` open kernel modules + NVIDIA userspace (`--no-kernel-module --no-install-libglvnd --no-libglx-indirect --no-systemd --compat32-libdir=lib/i386-linux-gnu`), `libva-nvidia-driver`, `nvidia-container-toolkit`, Vulkan/Vulkan SC/EGL/GBM/sleep units, dedicated `nvidia-device-nodes.service` + udev rule ordered before `display-manager.service`, and PCI GPU-presence `ExecCondition` guards so non-GPU VMs/hosts boot with zero failed units.
- **Validation:** Every flavor regenerates initramfs (`btrfs` + early CPU microcode), retains Hummingbird `.hum*` base packages cleanly, preserves `0555` `/usr/{bin,lib,lib64}` modes, excludes build-only `.repo`/extra GPG keys, passes `bootc container lint --fatal-warnings`, installs to `btrfs` disks via `bootc install to-disk`, and passes QEMU/KVM checks (OVMF UEFI, `SECURE_BOOT=1` on `work`, SELinux **Enforcing** with 0 AVC denials, `cosmic-greeter` + COSMIC Wayland login, `brew`, `ujust`, `uupd`, Flathub, and rootless `podman`/`distrobox`). Physical AMD/Intel/NVIDIA hardware testing is deferred to Milestone 3.

## Repository Layout

- [Containerfile](Containerfile) — Multi-stage Hummingbird + COSMIC `bootc` definition (`brew`, `common`, `base`, `work`, `kernel-cache`, `steam-runtime-i686`, `gaming-base`, `gaming`, `gaming-nvidia`).
- [Containerfile.kernel](Containerfile.kernel) — Builds OGC `v7.3.6-ogc2` + NVIDIA `620.73.04` open modules into `/gelatinous-cache` (`FROM scratch`).
- [packages/](packages/) — Package manifests ([cosmic.toml](packages/cosmic.toml), [gaming.toml](packages/gaming.toml), [gaming-nvidia.toml](packages/gaming-nvidia.toml)), build-only repo configs & GPG keys ([fedora-44.repo](packages/fedora-44.repo), [RPM-GPG-KEY-fedora-44-primary](packages/RPM-GPG-KEY-fedora-44-primary), [nvidia-container.repo](packages/nvidia-container.repo), [RPM-GPG-KEY-nvidia-container-toolkit](packages/RPM-GPG-KEY-nvidia-container-toolkit)), and [kernel-patches/](packages/kernel-patches/).
- [system_files/](system_files/) — Layered overlays for [common/](system_files/common/) (presets, `00-base.toml`, dracut, Flathub, `uupd`, `ujust`, brew UID guards, locale, `greetd` tmpfiles, composefs remount drop-in), [work/](system_files/work/) (hardening kargs, sysctls, modprobe blacklists), [gaming/](system_files/gaming/) (`00-i386-linux-gnu.conf` ldconfig path), and [gaming-nvidia/](system_files/gaming-nvidia/) (NVIDIA kargs/modprobe/presets, `nvidia-device-nodes.service` + udev rule, and GPU `ExecCondition` drop-in).
- [scripts/](scripts/) — Pin & kernel-cache tag/build ([check-pins.sh](scripts/check-pins.sh), [kernel-cache-tag.sh](scripts/kernel-cache-tag.sh), [build-kernel-cache.sh](scripts/build-kernel-cache.sh), [build-ogc-kernel.sh](scripts/build-ogc-kernel.sh), [build-nvidia-modules.sh](scripts/build-nvidia-modules.sh)), image assembly/staging ([build-image.sh](scripts/build-image.sh), [install-packages.sh](scripts/install-packages.sh), [stage-base.sh](scripts/stage-base.sh), [install-ogc-kernel.sh](scripts/install-ogc-kernel.sh), [stage-steam-i686.sh](scripts/stage-steam-i686.sh), [install-nvidia.sh](scripts/install-nvidia.sh), [rebuild-initramfs.sh](scripts/rebuild-initramfs.sh), [configure-system.sh](scripts/configure-system.sh), [clean-stage.sh](scripts/clean-stage.sh)), and VM testing ([build-disk.sh](scripts/build-disk.sh), [boot-vm.sh](scripts/boot-vm.sh), [verify-vm.sh](scripts/verify-vm.sh)).
- [Justfile](Justfile) — Task shortcuts (`build-kernel-cache`, `build`, `build-debug`, `build-all`, `disk`, `boot-vm`, `verify-vm`).

## Local Build & VM Verification

All scripts run rootlessly with `podman`, `qemu-system-x86_64`, `/dev/kvm`, and `/usr/libexec/virtiofsd`. Only [scripts/build-disk.sh](scripts/build-disk.sh) supports an opt-in rootful `sudo podman` path via `ROOTFUL=1` (its default rootless path uses `INSTALL_VM_RAM=4G` and a sparse `INSTALL_SCRATCH_SIZE=10G` disk-backed scratch drive `/dev/vdb` for `/var/tmp`, keeping host RAM requirements modest even on 16 GB machines). All other scripts are unprivileged.

```bash
# 0. Build the content-addressed kernel cache first (only needed for gaming / gaming-nvidia)
./scripts/build-kernel-cache.sh

# 1. Build & lint any flavor (work | gaming | gaming-nvidia; SSH disabled by default)
./scripts/build-image.sh work
./scripts/build-image.sh gaming
./scripts/build-image.sh gaming-nvidia

# 2. Build local VM diagnostic tags (enables sshd in :vm-test images only)
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh work
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh gaming
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh gaming-nvidia

# 3. Install a flavor image to a bootable 20G sparse btrfs disk image
OUT_DIR=output/work ./scripts/build-disk.sh localhost/gelatinous-work:vm-test
OUT_DIR=output/gaming ./scripts/build-disk.sh localhost/gelatinous-gaming:vm-test
OUT_DIR=output/gaming-nvidia ./scripts/build-disk.sh localhost/gelatinous-gaming-nvidia:vm-test

# 4. Run automated QEMU/KVM boot, SELinux, flavor, greeter, and COSMIC login checks
SECURE_BOOT=1 ./scripts/verify-vm.sh --flavor work output/work/bootable.raw
./scripts/verify-vm.sh --flavor gaming output/gaming/bootable.raw
./scripts/verify-vm.sh --flavor gaming-nvidia output/gaming-nvidia/bootable.raw

# Optional: smoke-boot a :dev disk (no SSH key/sshd) to cosmic-greeter
OUT_DIR=output/dev-smoke ./scripts/build-disk.sh localhost/gelatinous-work:dev
GREETER_ONLY=1 SECURE_BOOT=1 ./scripts/verify-vm.sh output/dev-smoke/bootable.raw

# Optional: boot interactively in disposable -snapshot mode (VNC on 127.0.0.1:5900)
./scripts/boot-vm.sh output/work/bootable.raw
```

If `just` is installed, equivalent recipes are available (`just build-kernel-cache`, `just build <flavor>`, `just build-debug <flavor>`, `just build-all`, `just disk <ref>`, `just verify-vm <disk>`, `just boot-vm <disk>`).
