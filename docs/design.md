# Gelatinous OS (Fedora Hummingbird + COSMIC) — Design Notes

Research notes and target architecture for a custom COSMIC `bootc` operating
system modeled on Project Bluefin's **Utahraptor** (`projectbluefin/utah` +
`projectbluefin/utah-packages`) on top of **Fedora Hummingbird**.

Research date: 2026-12-01. Upstream version pins and pre-alpha status below go
stale quickly — verify against current upstream before relying on specifics.

## Goal

- One common COSMIC base, built once, with Homebrew, `ujust`, `uupd`, and
  Flatpak/Flathub everywhere.
- Three published images:
  - **work**: base + Hummingbird's Fedora-signed kernel (`7.3.6-200.fc44+`),
    security-hardened (`btrfs` + composefs, SELinux Enforcing, upstream-signed
    Secure Boot with no custom MOK).
  - **gaming**: base + Dakota-style isolated native Steam (private 32-bit
    runtime outside the host rpmdb), `x86_64` `gamescope`/`gamemode`/`mangohud`,
    controller rules, and the OGC kernel.
  - **gaming-nvidia**: gaming + NVIDIA open kernel modules and userspace built
    from NVIDIA's pinned `.run` installer against the OGC kernel, plus
    `nvidia-container-toolkit` and `libva-nvidia-driver`.
- No hardware-specific handheld or laptop vendor extras unless they come for
  free.

## Why Utahraptor (Fedora Hummingbird) over Dakotaraptor (BuildStream)

Both are next-generation Project Bluefin tracks targeting the same four flavors
(`main`, `nvidia`, `gaming`, `nvidia-gaming`), with very different build stacks:

| Aspect | **Utahraptor** (`utah` + `utah-packages`) | **Dakotaraptor** (`dakota`) |
|---|---|---|
| Base | **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`) | **freedesktop-sdk** + **gnome-build-meta** (GNOME OS) |
| Build system | Standard **`Containerfile` + `bootc` + RPMs** | **Apache BuildStream 2** (hermetic source graph, no RPM/DNF) |
| Desktop packaging | Separate OCI RPM factory seeded from Fedora dist-git specs, built from verified upstream sources | Custom BuildStream `.bst` elements (~28+ Rust `cargo2` elements for COSMIC) |
| Build cache / infra | Container registry only (digest-pinned OCI package repo + kernel cache image + layer cache) | Self-hosted BuildStream artifact/source cache server |
| Mandatory Access Control | **SELinux Enforcing** out of the box | **AppArmor** only |
| Secure Boot | Currently **off** in pre-alpha (waiting on upstream Fedora/Hummingbird signing; avoids custom MOK) | Custom MOK chain via Fedora's Microsoft-signed shim |
| Kernel & NVIDIA caching | `Containerfile.kernel` compiles OGC kernel + NVIDIA open modules once into a content-hashed OCI cache image (only needed for `gaming` / `gaming-nvidia`; `work` uses Hummingbird's signed Fedora kernel) | BuildStream graph + `oci_append_layer.py` boot layers |
| Current maturity | **Experimental pre-alpha** (builds, boots, installs in QEMU E2E; hardware testing & signing in progress) | **Alpha** (dated `:stable` builds every couple of weeks) |

**Decision:** Follow **Utahraptor**. Standard `Containerfile`s + RPMs avoid
BuildStream's infrastructure tax, let us seed COSMIC packaging from Fedora
dist-git specs, give us **SELinux Enforcing** out of the box, keep a path to
upstream-signed Secure Boot without custom MOK on the `work` image, and allow
direct `COPY --from=` reuse of Universal Blue OCI artifacts (`ublue-os/brew`,
`projectbluefin/common`).

## Hosting & CI/CD (GitLab)

Utahraptor is hosted on GitHub (`ghcr.io` + GitHub Actions). This project is
hosted on **GitLab**:

- **Container Registry:** `registry.gitlab.com/<namespace>/<project>` using
  nested image paths under one project where convenient (e.g., `/work`,
  `/gaming`, `/gaming-nvidia`, `/kernel-cache`, `/packages`).
- **CI/CD:** `.gitlab-ci.yml` + GitLab Runners.
  - Note: GitLab.com shared SaaS runners have disk/timeout limits and no
    `/dev/kvm`. Heavy kernel builds or hardware-accelerated QEMU E2E tests may
    require local validation (`just boot-vm`) or a self-hosted runner with KVM.
- **Image & repo signing:** Keyless Cosign signing via GitLab CI OIDC
  (`id_tokens: SIGSTORE_ID_TOKEN`, issuer `https://gitlab.com`).
- **Dependency pinning:** Digest-pinned `Containerfile` `ARG`s, kept current
  with Renovate on GitLab.

## Reference architecture: how Utahraptor works

### Two-stage / two-repo split (target state)

Utah separates package compilation from OS image assembly via a digest-pinned
OCI image:

1. **Package factory (modeled on `projectbluefin/utah-packages`):**
   - Seeds RPM `.spec` files and patches from Fedora dist-git, then fetches and
     verifies upstream release archives / signed git tags (SHA-512 pinned).
   - Builds RPMs into a `createrepo_c` OCI image, signed with OIDC/Cosign.
   - Self-caching: CI pulls the previous package image, skips unchanged recipes,
     and only rebuilds changed packages plus their reverse dependencies.
   - Consumed via `RUN --mount=type=bind,from=packages,...` so the multi-GB RPM
     repo never enters a committed image layer.

2. **OS assembly (modeled on `projectbluefin/utah`):**
   - **Base:** `quay.io/hummingbird-community/os-minimal:latest@sha256:...` — a
     minimal, hardened, rolling Fedora Hummingbird bootable container base with
     no desktop (note: ships only `glibc-minimal-langpack` and minimal firmware,
     so `glibc-all-langpacks`, hardware firmware, `btrfs-progs`, and desktop
     daemons must be explicitly installed). Because `kernel-ark!4899` landed in
     Fedora `7.3.6-200.fc44`, `work` keeps Hummingbird's Fedora-signed kernel
     without a custom kernel rebuild.
   - **Kernel cache (`Containerfile.kernel`, gaming flavors only):** Compiles
     the OGC gaming kernel (`sched_ext`, `ntsync`, `binderfs`) and NVIDIA open
     kernel modules (Turing+ / GTX 16xx / RTX 20xx+, built from NVIDIA's
     SHA-256-pinned `.run` installer since UBlue `akmods` do not match
     Hummingbird/OGC kernels) once into a content-hashed OCI cache image.
     `gaming` and `gaming-nvidia` build `FROM` it and unpack prebuilt
     kernels/modules instead of recompiling.
   - **Universal Blue reuse & `uupd` ownership:** `COPY --from=` for
     `ghcr.io/ublue-os/brew` (with `01-homebrew.preset` removed so our preset
     owns timers), selective allowlist copy from `ghcr.io/projectbluefin/common`
     `/system_files/shared` (excluding GNOME/Bluefin files and
     `rechunker-group-fix.service`, which triggers a systemd boot cycle on
     Hummingbird), self-owned `uupd` binary/units/config (tracking
     `projectbluefin/utah#1783`), plus local `system_files/`.
   - **Layer discipline & linting:** Fold `RUN` steps, declare per-image `ARG`s
     late to preserve layer caching, regenerate the initramfs with `btrfs` +
     early CPU microcode, clean build-time `/var` and `/boot` residue, verify
     RPM/desktop invariants, and run `bootc container lint --fatal-warnings`.

## Target shape for COSMIC

### Desktop stack

- **Session, shell, & core COSMIC apps (host RPMs):** `cosmic-session`,
  `cosmic-comp`, `cosmic-panel`, `cosmic-applets`, `cosmic-bg`,
  `cosmic-launcher`, `cosmic-app-library`, `cosmic-notifications`, `cosmic-osd`,
  `cosmic-osk`, `cosmic-idle`, `cosmic-workspaces`, `cosmic-settings-daemon`,
  `cosmic-randr`, `cosmic-screenshot`, `xdg-desktop-portal-cosmic`,
  `cosmic-settings`, `cosmic-files`, `cosmic-term`, `cosmic-edit`,
  `cosmic-player`, `cosmic-store`, `cosmic-monitor`, `cosmic-initial-setup`,
  `cosmic-icon-theme`, `cosmic-wallpapers`, `pop-launcher`. Core COSMIC apps
  are not published on Flathub or `apt.pop-os.org/cosmic` (which only serves
  community applets), so Fedora 44 RPMs remain the source for COSMIC's core
  suite.
- **Display manager:** `greetd` + `cosmic-greeter` (replaces GDM).
- **Skip GNOME:** No GNOME Shell, Mutter, GDM, or `xdg-desktop-portal-gnome`.
- **Flatpak-first for third-party apps:** `flatpak` + `flatpak-spawn` with
  vendored `/etc/flatpak/remotes.d/flathub.flatpakrepo`
  (`DeployCollectionID=org.flathub.Stable`) for end-user apps, keeping Fedora
  Flatpak remotes disabled.
- **Common plumbing:** `glibc-all-langpacks`, explicit hardware firmware
  (`linux-firmware` plus its 13 split Recommends, Intel Wi-Fi/SOF/VSC/ALSA,
  libertas, and `microcode_ctl` since `install_weak_deps=False` omits weak
  deps), `btrfs-progs`, PipeWire + WirePlumber, NetworkManager, BlueZ, UPower,
  `power-profiles-daemon`, GVFS (MTP/AFC/gphoto2/SMB/NFS), UDisks +
  `libblockdev-btrfs`, Podman + Distrobox, Homebrew, `ujust`, `uupd`.

### Image hierarchy

| Image | Base | Extra layer | Kernel |
|---|---|---|---|
| `work` | common COSMIC base | hardening config | Hummingbird / Fedora signed kernel (`7.3.6+`, Secure Boot ready) |
| `gaming` | common COSMIC base | Dakota-style isolated native Steam (private 32-bit runtime outside host rpmdb), `x86_64` `gamescope`/`gamemode`/`mangohud`, controller rules | OGC kernel (from kernel cache) |
| `gaming-nvidia` | `gaming` | NVIDIA userspace (`--no-kernel-module --install-libglvnd`), `nvidia-container-toolkit`, `libva-nvidia-driver` | OGC kernel + NVIDIA open modules (from kernel cache) |

```mermaid
flowchart LR
  hum[Fedora Hummingbird<br/>os-minimal 7.3.6+] --> base[common COSMIC base<br/>COSMIC + firmware + btrfs + brew + ujust + uupd]
  pkgs[Fedora 44 / packages OCI<br/>COSMIC RPMs bind-mounted] --> base
  base --> work[work<br/>signed Fedora kernel + SELinux + Secure Boot]
  base --> kcache[Containerfile.kernel<br/>OGC + NVIDIA open modules]
  kcache --> gaming[gaming<br/>isolated native Steam + gamescope + OGC kernel]
  gaming --> gnv[gaming-nvidia<br/>NVIDIA userspace + container-toolkit + open modules]
```

## Security hardening (`work` image)

- **SELinux Enforcing:** Inherited out of the box from Hummingbird/Fedora.
- **Secure Boot:**
  - `kernel-ark!4899` landed in `kernel-7.3.6-200.fc44.x86_64`, so **`work`
    keeps Hummingbird's Fedora-signed kernel** (`shimx64.efi` → `grubx64.efi`
    → Fedora-signed kernel) with `btrfs` + composefs and upstream-signed Secure
    Boot — no custom kernel rebuild and no custom MOK (avoiding unsigned
    out-of-tree kmods like `v4l2loopback` on `work`).
  - For **`gaming` / `gaming-nvidia`**: OGC kernel + out-of-tree NVIDIA modules
    remain unsigned (`projectbluefin/utah#1381`) and require Secure Boot off or
    a custom MOK until upstream signing is available.
- **Other hardening:** Read-only composefs `/usr` via `bootc` on `btrfs`,
  TPM2-bound LUKS2 encryption, `bootc container lint --fatal-warnings`, rootless
  Podman, Flatpak sandboxing.

## Phased rollout

1. **Milestone 1 — Minimal bootable COSMIC prototype (single repo) [Complete]:**
   - Build a minimal `Containerfile` `FROM quay.io/hummingbird-community/os-minimal`
     with COSMIC + `greetd`/`cosmic-greeter` using build-only bind-mounted
     Fedora 44 repos.
   - Pass `bootc container lint --fatal-warnings` and boot to a working COSMIC
     desktop in a local QEMU/KVM VM (`bootc install to-disk --filesystem ext4`
     + `scripts/boot-vm.sh` / `scripts/verify-vm.sh`).
2. **Milestone 2A — Common COSMIC base (single repo, `btrfs` + composefs) [Complete]:**
   - Complete host plumbing (`linux-firmware` + split firmware, `microcode_ctl`,
     `btrfs-progs`, `flatpak` + Flathub, `gvfs`, `udisks2`, `distrobox`), CLI
     tools (`just`, `gum`, `fzf`, `git-core`), and core COSMIC apps
     (`cosmic-edit`, `cosmic-player`, `cosmic-store`, `cosmic-monitor`).
   - Add `ghcr.io/ublue-os/brew`, selective `ghcr.io/projectbluefin/common`
     tooling (`ujust` and generic hardware udev rules), and
     self-owned `uupd` (`v1.5.9`).
   - Regenerate initramfs with `btrfs` + early CPU microcode and verify
     `btrfs` + composefs installs in QEMU/KVM under SELinux **Enforcing**.
3. **Milestone 2B — Kernel cache, flavors, & packaging architecture:**
   - Introduce `Containerfile.kernel` (OGC kernel + NVIDIA open modules only)
     and multi-stage `work`, `gaming` (Dakota-style isolated native Steam +
     private 32-bit runtime outside the host rpmdb + `x86_64`
     `gamescope`/`gamemode`/`mangohud`), and `gaming-nvidia` targets.
   - Decide whether to keep bind-mounted Fedora repos or introduce an OCI RPM
     package factory (nested under `registry.gitlab.com/gelatinous/os/packages`
     vs. a separate repo).
4. **Milestone 3 — CI, signing, and install media:**
   - Wire up `.gitlab-ci.yml` builds, OIDC/Cosign signing, Renovate digest
     pinning, contract tests, and image-based install media modeled on
     `projectbluefin/utah`'s ADR-0001 (`iso/raw/` + `gnome-setup` +
     `systemd-sysinstall` with `greetd` autologin and `cosmic-initial-setup`).

## Milestone 1 findings & remaining open questions

Verified during Milestone 1 (2026-11-29):

- **Hummingbird base & kernel:** `quay.io/hummingbird-community/os-minimal:latest@sha256:dd49f1ee822ae315ffa4a67dd6eed4126ef8da244311e757bb4fd77aa31b619a`
  ships `kernel-7.3.6-200.fc44.x86_64` (`%fedora=43` macro in `os-minimal`,
  paired with Fedora 44 repos at build time), `systemd-261.2`, `bootc-1.17.4`,
  `selinux-policy-targeted-45.26-1.hum1`, `shim-x64-16.1-7`, and
  `grub2-efi-x64-2.12-66.fc44`. Because Fedora `7.3.x` kernels still hit the
  btrfs fs-verity partial-folio bug (fixed in mainline `7.4-rc2`) and
  `os-minimal` omits `btrfs-progs`, Milestone 1 installs VMs with `--filesystem ext4`
  (deferring the patched Fedora kernel cache / btrfs composefs to Milestone 2).
- **COSMIC dependency closure on Hummingbird:** With Hummingbird at
  `priority=10`, Fedora 44 mirror metalinks at `priority=90` (unpinned in
  Milestone 1), and `--setopt=install_weak_deps=False --setopt=tsflags=nodocs`,
  the 21-package manifest in `packages/cosmic.toml` resolves cleanly in ~278 RPMs
  as of 2026-11-29 with zero GNOME Shell/Mutter/GDM packages. Explicitly
  selecting `power-profiles-daemon` satisfies `cosmic-settings`'s `ppd-service`
  dependency without pulling `tuned-ppd` -> `tuned` -> `rpm-ostree`.
- **`greetd` / `cosmic-greeter`, kargs, & SELinux Enforcing:** `cosmic-greeter`
  ships `/etc/greetd/cosmic-greeter.toml`, `cosmic-greeter.service`
  (`Alias=display-manager.service`), and `cosmic-greeter-daemon.service`;
  `greetd.service` stays disabled while `cosmic-greeter.service` is enabled.
  Overriding `/usr/lib/bootc/kargs.d/00-base.toml` to `console=tty1` prevents
  Hummingbird's `console=ttyS0,115200n8` from hijacking `/dev/console` and
  spawning `serial-getty@ttyS0`, while VM test disks re-add `ttyS0` via
  `--karg`. `systemd-resolved` works cleanly with upstream
  `PrivateTmp=disconnected`. `os-minimal`'s `HOME=/var/home` in
  `/etc/default/useradd` must be switched to `HOME=/home` *before* installing
  `greetd-selinux` (and validated with `semodule -n -B` / `semodule -N --refresh`),
  otherwise `genhomedircon` labels `/var/home` as `default_t` and blocks user
  creation. With that fix and `d /var/lib/greetd 0750 greetd greetd -` in
  `tmpfiles.d`, `cosmic-greeter`, `useradd`, and COSMIC Wayland login run under
  SELinux **Enforcing** with zero AVC denials in QEMU (`virtio-gpu-pci`).

### Upstream investigation findings (2026-12-01)

- **Kernel btrfs `fs-verity` fix & Secure Boot:** `kernel-ark!4899` (*"btrfs:
  fix the fsverity callback where unexpected range is verified"*) merged on
  2026-11-23 into `fedora-7.3` and landed in **`kernel-7.3.6-200.fc44.x86_64`**,
  confirmed in `quay.io/hummingbird-community/os-minimal:latest@sha256:3e84d368...`
  (`projectbluefin/utah#1678`). `work` keeps Hummingbird's Fedora-signed kernel
  and gets `btrfs` + composefs + upstream-signed Secure Boot without a custom
  kernel rebuild. (`os-minimal`'s stock initramfs omits the `btrfs` dracut
  module/userspace tools and early microcode, so the base image regenerates
  the initramfs via `dracut` after installing `btrfs-progs` and microcode
  packages.)
- **Gaming `i686` multilib constraint & Option 2 decision:** Hummingbird
  (`public-hummingbird-x86_64-rpms`) ships zero `i686` packages. Dry-running
  `dnf5 install glibc.i686 mesa-dri-drivers.i686 mesa-vulkan-drivers.i686`
  against Fedora 44 downgrades **21 core `.hum1` packages** back to `.fc44`
  (including `systemd` `261.2-1.1.hum1` → `259.10-1.fc44` and `glibc`). `utah`
  itself does not ship Steam/`gamescope`/`i686` yet (`utah-gaming` only adds
  the OGC kernel `v7.1.8-ogc1`). Therefore `gaming` adopts **Option 2
  (Dakota-style isolated native Steam)**: extract Valve's versioned
  `steam-launcher` `.deb` plus a private 32-bit runtime prefix outside the
  host rpmdb (injected via `LD_LIBRARY_PATH` in `bin_steam.sh`, modeled on
  `projectbluefin/dakota`'s `elements/gaming/steam-native.bst`), alongside host
  `x86_64` `gamescope`, `gamemode`, `mangohud`, controller rules, and OGC.
- **Universal Blue reuse & `uupd` ownership:** `ghcr.io/ublue-os/brew` is
  DE-agnostic (only `01-homebrew.preset` is dropped so our preset keeps
  `brew-update.timer` / `brew-upgrade.timer` disabled). `ghcr.io/projectbluefin/common`
  must be allowlist-copied from `/system_files/shared/` only (never
  `/system_files/bluefin/` and never `rechunker-group-fix.service`, which
  creates a `local-fs.target`/`systemd-sysusers.service` cycle on Hummingbird).
  Per `projectbluefin/utah#1783`, `common` is dropping `uupd`, so images own
  their own `uupd` binary, systemd units, and `/etc/uupd/config.json` (with
  `distrobox.disable: true` configured centrally in `config.json`).
- **COSMIC apps & firmware packaging:** `cosmic-edit`, `cosmic-term`,
  `cosmic-player`, `cosmic-store`, and `cosmic-monitor` are not on Flathub or
  `https://apt.pop-os.org/cosmic/` (which hosts `BaseApp` and community
  applets), and all ship cleanly in Fedora 44 (`cosmic-session` already pulls
  `cosmic-term`, `cosmic-files`, `cosmic-settings`, `cosmic-initial-setup`).
  `linux-firmware` only `Requires: linux-firmware-whence`, so all 13 split
  firmware `Recommends` plus Intel Wi-Fi/SOF/VSC/ALSA, libertas, and
  `microcode_ctl` are listed explicitly under `--setopt=install_weak_deps=False`.
- **Installer direction (`dakota-iso` / `gnome-setup`):** `utah` retired
  `fisherman` / `bootc-installer` ISOs (`projectbluefin/utah#1578`) in favor of
  ADR-0001 image-based block-copy install media (`iso/raw/` + `dakota-iso` +
  `gnome-setup` + `systemd-sysinstall` + `systemd-cryptenroll`). `gnome-setup`
  is a standalone Rust GTK 4 / libadwaita app talking only to D-Bus/Varlink
  with no GNOME Shell/Mutter dependency, making it viable for COSMIC live
  install media paired with `greetd` autologin and `cosmic-initial-setup`.

### Verified during Milestone 2A (2026-12-01)

- **Image footprint & package closure:** Both `localhost/gelatinous-cosmic:dev`
  and `:vm-test` pass `bootc container lint --fatal-warnings` at **3.71 GB**
  with **626** installed RPMs (all Hummingbird `.hum*` base packages verified
  to retain `.hum*` builds; `podman 6.2.1` retained; zero forbidden GNOME/ostree
  RPMs).
- **`btrfs` composefs & built-in kernel config:** `kernel-7.3.6-200.fc44.x86_64`
  builds `CONFIG_BTRFS_FS=y` and `CONFIG_FS_VERITY=y` directly into `vmlinuz`
  (no separate `btrfs.ko` module file), so `scripts/stage-base.sh` verifies
  the `btrfs` dracut module and `/usr/bin/btrfs` inside the regenerated
  `initramfs.img` alongside `bootc`, `ostree`, `virtiofs`,
  `systemd-volatile-root`, and early AMD/Intel CPU microcode. Both `:vm-test`
  and `:dev` (`GREETER_ONLY=1`) boot cleanly on `btrfs` (`findmnt` `/sysroot`
  `btrfs`) with zero `FILE CORRUPTED` / `fs-verity` errors.
- **Homebrew + `greetd` SELinux Enforcing & single-owner trust model:**
  `brew-setup.service` creates `/var/home/linuxbrew` as `init_t`, leaving it
  labeled `home_root_t` without a relabel; a
  `brew-setup.service.d/10-gelatinous-selinux.conf` drop-in runs
  `ExecStartPost=/usr/sbin/restorecon -RF /var/home/linuxbrew` so it gets
  `user_home_dir_t` / `user_home_t`. Because `ublue-os/brew`'s profile and
  shell hooks run unconditionally (including `root` in `sudo -i`/`su -` and
  `cosmic-greeter` under `xdm_t`), our overrides for `/etc/profile.d/brew.sh`,
  `/etc/profile.d/brew-bash-completion.sh`, and
  `/usr/share/fish/vendor_conf.d/ublue-brew.fish` restrict Homebrew execution
  and completion sourcing to regular human accounts (`1000 <= uid < 60000`,
  excluding `root`, `cosmic-greeter`, `nobody`, and `DynamicUser`), and
  `brew-bash-completion.sh` requires prefix ownership (`-O /home/linuxbrew/.linuxbrew`)
  before running `brew completions link`. On multi-user machines, Homebrew uses
  a single-owner UID 1000 model: `/home/linuxbrew/.linuxbrew` is owned by
  UID 1000 and appended after system `PATH` for UIDs `1000..59999`, so
  secondary human accounts should treat Homebrew-installed binaries as
  UID-1000-managed.
- **Verified desktop & runtime tooling (`scripts/verify-vm.sh`):** QEMU/KVM
  run passes `systemd` `running` (0 failed units), SELinux **Enforcing** with
  0 AVC denials pre- and post-login, `cosmic-greeter` + COSMIC Wayland login
  (94.9% pixel diff, PipeWire/WirePlumber user units active), `Homebrew 7.0.17`,
  `ujust` (`update`, `toggle-updates`, `clean-system`, `bios`, `status`),
  `uupd version 1.5.9` (`uupd.timer` active, `bootc-fetch-apply-updates.{timer,service}`
  masked in `/etc` with `rpm -V bootc` clean, `brew-update.timer` /
  `brew-upgrade.timer` disabled), `flathub` remote (no `fedora` remote),
  `distrobox 1.8.2.5`, and rootless `podman 6.2.1` (`rootless=true`).

Still open for Milestones 2B & 3:

- Exact build/extraction recipe for the private 32-bit runtime slice in
  **Option 2** (Fedora 44/FDSDK `i686` extraction stage + Mesa/Vulkan/GL
  symlink verification for native Steam on Hummingbird).
- Whether to keep bind-mounted Fedora 44 repos or introduce an OCI RPM package
  factory (nested under `registry.gitlab.com/gelatinous/os/packages` vs. a
  separate repo).
- End-to-end validation of ADR-0001 `gnome-setup` + `systemd-sysinstall` +
  `cosmic-initial-setup` on COSMIC live install media.

## Upstream references

- [projectbluefin/utah](https://github.com/projectbluefin/utah): `README.md`,
  `Containerfile`, `Containerfile.kernel`, `packages/utah.toml`,
  `docs/building.md`
- [projectbluefin/utah-packages](https://github.com/projectbluefin/utah-packages):
  `README.md`
- [Fedora Hummingbird Linux (Fedora Magazine)](https://fedoramagazine.org/fedora-hummingbird-linux-taking-the-hummingbird-model-to-the-full-os/)
- [Fedora Hummingbird Wiki](https://fedoraproject.org/wiki/Hummingbird)
