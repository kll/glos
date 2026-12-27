# Gelatinous OS — Design Notes

> [!NOTE]
> **Current base (updated 2026-12-23):** Gelatinous OS now builds directly on
> **Fedora 45 `bootc`** (`registry.fedoraproject.org/fedora-bootc:45`) with matching
> `ghcr.io/ublue-os/akmods:ogc-45` / `akmods-nvidia-open:ogc-45`, native Fedora
> 45 `oo7` packages, `firewalld`, and `registry.fedoraproject.org/fedora:45` as
> the installer builder. Hummingbird-specific workarounds (`oo7-builder`,
> `gelatinous-hummingbird-fixes.cil`, `.hum*` guards, `fedora-44.repo`, and the
> `gnome-setup` `libxml2.so.16` `patchelf` patch) have been removed. The
> sections below document the original architecture and Milestones 1–3B
> historical findings on Fedora Hummingbird + Fedora 44.

Research notes and target architecture for a custom COSMIC `bootc` operating
system modeled on Project Bluefin's **Utahraptor** (`projectbluefin/utah` +
`projectbluefin/utah-packages`) on top of **Fedora Hummingbird**.

Research date: 2026-12-01. Upstream version pins and pre-alpha status below go
stale quickly — verify against current upstream before relying on specifics.

## Goal

- One common COSMIC base, built once, with Homebrew, `ujust`, `uupd`, and
  Flatpak/Flathub everywhere.
- Three published images:
  - **work**: base + Hummingbird's Fedora kernel (`7.3.6-200.fc44+`),
    security-hardened (`btrfs` + composefs, SELinux Enforcing, Gelatinous MOK
    for Secure Boot releases).
  - **gaming**: base + Dakota-style isolated native Steam (private 32-bit
    runtime outside the host rpmdb), `x86_64` `gamescope`/`gamemode`/`mangohud`,
    controller rules, and the OGC kernel.
  - **gaming-nvidia**: gaming + prebuilt NVIDIA open kernel modules
    (`ghcr.io/ublue-os/akmods-nvidia-open:ogc-44`) and userspace from NVIDIA's
    pinned `.run` installer, plus `nvidia-container-toolkit` and
    `libva-nvidia-driver`.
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
| Build cache / infra | Container registry only (digest-pinned OCI packages / upstream `akmods` + layer cache) | Self-hosted BuildStream artifact/source cache server |
| Mandatory Access Control | **SELinux Enforcing** out of the box | **AppArmor** only |
| Secure Boot | Currently **off** in pre-alpha (waiting on upstream Fedora/Hummingbird signing; avoids custom MOK) | Custom MOK chain via Fedora's Microsoft-signed shim |
| Kernel & NVIDIA modules | `work` uses Hummingbird's Fedora-signed kernel; `gaming` / `gaming-nvidia` consume prebuilt `ublue-os/akmods*` (`ogc-44` `7.3.8-ogc1.1+`) directly without compiling a kernel cache | BuildStream graph + `oci_append_layer.py` boot layers |
| Current maturity | **Experimental pre-alpha** (builds, boots, installs in QEMU E2E; hardware testing & signing in progress) | **Alpha** (dated `:stable` builds every couple of weeks) |

**Decision:** Follow **Utahraptor**. Standard `Containerfile`s + RPMs avoid
BuildStream's infrastructure tax, let us seed COSMIC packaging from Fedora
dist-git specs, give us **SELinux Enforcing** out of the box, keep a path to
a common Secure Boot authority across flavors, and allow
direct `COPY --from=` reuse of Universal Blue OCI artifacts (`ublue-os/brew`,
`projectbluefin/common`).

## Hosting & CI/CD (GitHub)

Utahraptor is hosted on GitHub (`ghcr.io` + GitHub Actions), and this project is
likewise hosted on **GitHub** (`github.com/kll/glos`):

- **Container Registry:** `ghcr.io/kll/glos/<flavor>` using nested package paths
  under the `kll` namespace (e.g., `/work`, `/gaming`, `/gaming-nvidia`, and
  optionally `/packages`) so they do not collide with any flat
  `ghcr.io/kll/glos*` legacy packages.
- **CI/CD:** `.github/workflows/build.yml` + GitHub Actions `ubuntu-26.04` runners.
  - Note: Public GitHub-hosted `ubuntu-26.04` runners provide 4 vCPU and 16 GB RAM
    with unlimited minutes (observed ~85 GB free disk initially, ~115 GB after
    toolchain cleanup). A single `build` job runs `scripts/ci-build-image.sh`
    inside pinned `quay.io/podman/stable:v6.2.1-immutable` with host
    `/var/tmp/podman-storage` mounted at `/var/lib/containers` for kernel
    `overlay` storage and Podman 6.2.1 parity with local Fedora hosts (reclaiming
    runner toolchains automatically when free disk drops below 45 GB). Building
    `work` -> `gaming` -> `gaming-nvidia` sequentially in one Podman store keeps
    `base` (`oo7-builder` + COSMIC/Hummingbird base) and `gaming-base`
    (`steam-runtime-i686` + OGC kernel swap) cached across flavors, producing
    shared OCI layer digests before contract-testing and pushing all flavors to
    GHCR. `workflow_dispatch` on non-`main` branches also supports publishing
    signed `:test-<slug>` prerelease images for bare-metal validation before
    merge. Full QEMU E2E tests (`just verify-vm`, `just verify-installer-iso`)
    remain local.
- **Image & repo signing:** Keyless Cosign v3 signing via GitHub Actions OIDC
  (`id-token: write`, issuer `https://token.actions.githubusercontent.com`),
  installed via `sigstore/cosign-installer` (`cosign` v3.1.5). Because `ghcr.io`
  supports OCI 1.1 manifest `subject` fields while returning `404` on
  `/v2/.../referrers/<digest>`, Cosign v3's `WriteReferrer` -> `commitManifest`
  automatically falls back to OCI 1.1 referrers tags (`sha256-<hex>`), and
  `cosign verify` auto-discovers the signature when given an immutable
  `@sha256:...` digest.
- **Dependency pinning:** Digest-pinned `Containerfile` `ARG`s and workflow
  container images plus full 40-hex commit-SHA-pinned GitHub Actions in
  `.github/workflows/*.yml`, kept current via Mend Renovate (`renovate.json`) with
  daily `platformAutomerge: true` updates for `work` base/helper images and
  `uupd`.

### One-Time GitHub & Renovate Setup

1. **Public GHCR package visibility:** After the first workflow run pushes
   each `ghcr.io/kll/glos/<flavor>` (`work`, `gaming`, `gaming-nvidia`), flip
   package visibility from **Private** to **Public** in GitHub Packages settings
   so `bootc` and anonymous `podman pull` work without authentication.
2. **Daily schedule (`main`):** Configured in `.github/workflows/build.yml`
   (`0 7 * * *` UTC, after Renovate's `before 6am` UTC window) so
   `ghcr.io/kll/glos/<flavor>:latest` picks up daily Fedora 44 RPM updates even
   when no image pins change.
3. **Mend Renovate GitHub App:** Enable `kll/glos` in the Mend Renovate GitHub
   App (`github.com/apps/renovate`) so `renovate.json` runs without maintaining
   an in-repo `RENOVATE_TOKEN` or runner job.
4. **Branch ruleset, auto-merge, & secret scanning:** Under *Settings → General*,
   enable **Allow auto-merge**; under *Settings → Rules → Rulesets*, require
   `Static checks` and `Build & test images` before merging into `main` so
   Renovate's `platformAutomerge` only lands green PRs; under *Settings → Code
   security*, enable **Secret scanning** and **Push protection**.

### End-User Sigstore Verification

Resolve the current `work:latest` digest (or pin a dated tag) and verify its
keyless Sigstore signature against the `main` branch workflow identity:

```bash
DIGEST="$(skopeo inspect --format '{{.Digest}}' docker://ghcr.io/kll/glos/work:latest)"
cosign verify "ghcr.io/kll/glos/work@${DIGEST}" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --certificate-identity "https://github.com/kll/glos/.github/workflows/build.yml@refs/heads/main"
```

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
     Fedora `7.3.6-200.fc44`, `work` can use the upstream Fedora kernel. CI
     replaces its PE signature without a kernel rebuild.
   - **Prebuilt OGC kernel & NVIDIA modules (gaming flavors):** In Milestone 2B,
     `Containerfile.kernel` compiled OGC and NVIDIA modules from source while
     waiting for the upstream btrfs `fs-verity` fix (`dcf8811f63af`). Once
     `OpenGamingCollective/linux` `v7.3.8-ogc1` (`7.3.8-ogc1.1.fc44`) landed
     that fix, `Containerfile` switched `gaming` and `gaming-nvidia` to
     prebuilt `ghcr.io/ublue-os/akmods:ogc-44` and
     `ghcr.io/ublue-os/akmods-nvidia-open:ogc-44` (eliminating
     `Containerfile.kernel` entirely).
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
- **Flatpak-first for third-party apps (with native Google Chrome exception):** `flatpak` +
  `flatpak-spawn` with vendored `/etc/flatpak/remotes.d/flathub.flatpakrepo`
  (`DeployCollectionID=org.flathub.Stable`) for end-user apps, keeping Fedora
  Flatpak remotes disabled. **`google-chrome-stable`** (from Google's GPG-signed
  RPM repo, updated via daily scheduled GitHub Actions image rebuilds and applied on
  installed hosts by `uupd`) is installed natively on the host as an explicit
  exception so both live boot and the installed desktop have a working browser on
  the dock with direct `.local` mDNS resolution (Flatpak browser sandboxes
  block direct NSS/mDNS `.local` access unless exposed via an extra
  host socket/resolver). Its payload is relocated from `/var/opt/google` to
  `/usr/lib/opt/google` during image build and exposed at `/opt/google` via
  `/usr/lib/tmpfiles.d/gelatinous-google-chrome.conf`
  (`L+ /var/opt/google - - - - /usr/lib/opt/google` — targeting `/var/opt`
  directly so `systemd-tmpfiles` orders it after `/var/opt` creation),
  `/usr/share/cosmic/com.system76.CosmicAppList/v1/favorites` pins
  `"google-chrome"` in place of the unshipped `"org.mozilla.firefox"` slot,
  `/etc/xdg/{cosmic-,}mimeapps.list` set `google-chrome.desktop` as the default
  browser, and `avahi-daemon` owns mDNS responder / DNS-SD advertisement while
  `/usr/lib/systemd/resolved.conf.d/10-gelatinous-mdns.conf` (`MulticastDNS=resolve`)
  and `/usr/lib/NetworkManager/conf.d/10-gelatinous-mdns.conf`
  (`connection.mdns=1`) handle resolve-only `.local` lookups alongside
  `10-gelatinous-hostname.conf` (`hostname-mode=none`), `DEFAULT_HOSTNAME="gelatinous"`,
  and `firewalld`'s default `mdns` rule.
- **Host compiler toolchain exception:** Alongside runtime/compatibility shared
  libraries (`libatomic`, `libxcrypt-compat`, `ncurses-compat-libs`, `libquadmath`,
  `libitm`, `libnsl`, `libaio`, `liburing`, `numactl-libs`, `elfutils-libs`,
  `libglvnd-gles`, `mesa-libGLU`, `libXScrnSaver`), `gcc`, `gcc-c++`, `make`,
  `binutils`, and `patch` (~280 MiB installed, matching `projectbluefin/utah`'s
  `packages/base.toml`) are installed on the host as an explicit exception to the
  Flatpak-first rule so `node-gyp`, native linking against host runtime libraries,
  and self-contained Homebrew builds work directly on the host. System `*-devel`
  headers (`python3-devel`, `openssl-devel`, etc.) remain excluded so general
  source builds stay inside Distrobox or Homebrew; overall Tiers 1–4 runtime,
  plumbing, and toolchain additions add roughly 0.5 GB to the base OS and live
  ISO footprint.
- **Common plumbing:** `glibc-all-langpacks`, `cracklib-dicts`, runtime/compat
  shared libraries listed above, `python-pip-wheel`, `python-unversioned-command`,
  `man-db` (`man-pages` omitted under `tsflags=nodocs`), explicit hardware firmware
  (`linux-firmware` plus its 13 split Recommends, Intel Wi-Fi/SOF/VSC/NPU/ALSA,
  libertas, and `microcode_ctl` since `install_weak_deps=False` omits weak
  deps), `btrfs-progs` + `lvm2` (omitted from initramfs via `50-gelatinous-btrfs.conf`
  and masked from auto-activation on `gelatinous.live` install media via
  `/run/udev/rules.d/69-dm-lvm.rules` + `lvm2-monitor.service.d`), PipeWire
  (`pipewire-plugin-libcamera` + `libcamera-ipa`) + WirePlumber, NetworkManager,
  BlueZ, UPower, `power-profiles-daemon`, the `oo7` Secret Service stack
  (`oo7-daemon`, `oo7-portal`, `pam_oo7.so` in `/etc/pam.d/greetd`, `oo7-cli`,
  `git-credential-oo7`; `gnome-keyring` forbidden), smartcard/PKCS#11 stack
  (`pcsc-lite`, `pcsc-lite-ccid`, `opensc`, `gnupg2-scdaemon`, `p11-kit-server`;
  `pkcs11-provider` ships inert/commented-out matching Fedora), `avahi`, CUPS/SANE
  printing and scanning (including `bluez-cups`, `cups-filters-driverless`,
  `cups-ipptool`, and SANE scanner/camera drivers), `zram-generator` + `systemd-oomd`
  + `uresourced`, hardware daemons (`fwupd` with UEFI capsule & ModemManager
  plugins, `bolt`, `switcheroo-control`, `thermald`, `iio-sensor-proxy`, `colord`),
  Intel media runtimes (`libva-intel-media-driver`, `intel-vpl-gpu-rt`,
  `intel-mediasdk`), GTK4/libadwaita, Qt5/Qt6 Wayland, GStreamer codecs,
  core/emoji/CJK/mono/serif fonts, GVFS (MTP/AFC/gphoto2/SMB/NFS), UDisks +
  `libblockdev-btrfs`, `logrotate`, Podman + Buildah + Distrobox +
  `systemd-container` (`machinectl`/`systemd-nspawn`), Homebrew, `ujust`, `uupd`.
  Note that `elfutils-libs` pulls `elfutils-debuginfod-client`, which exports
  `DEBUGINFOD_URLS=https://debuginfod.project-hummingbird.io/` in login shells
  (matching upstream Hummingbird; Fedora 44 RPM build-IDs will miss on
  Hummingbird's debuginfod server).

### Image hierarchy

| Image | Base | Extra layer | Kernel |
|---|---|---|---|
| `work` | common COSMIC base | hardening config (kargs, sysctl, modprobe) | Fedora kernel signed with the Gelatinous MOK in CI |
| `gaming` | common COSMIC base | Dakota-style isolated native Steam (`steam-launcher` + private 32-bit runtime outside host rpmdb via `ld.so.conf.d`), `x86_64` `gamescope`/`gamemode`/`mangohud` + `mangohud.i686`, controller rules | Prebuilt OGC kernel (`ublue-os/akmods:ogc-44`) |
| `gaming-nvidia` | `gaming-base` | NVIDIA userspace (`--no-kernel-module --no-install-libglvnd --no-libglx-indirect --no-systemd --compat32-libdir=lib/i386-linux-gnu`), `nvidia-device-nodes.service`, `nvidia-container-toolkit`, `libva-nvidia-driver` | Prebuilt OGC kernel + NVIDIA open modules (`ublue-os/akmods-nvidia-open:ogc-44`) |

```mermaid
flowchart LR
  hum[Fedora Hummingbird<br/>os-minimal 7.3.6+] --> base[common COSMIC base<br/>COSMIC + firmware + btrfs + brew + ujust + uupd]
  pkgs[Fedora 44 / packages OCI<br/>COSMIC RPMs bind-mounted] --> base
  base --> work[work<br/>Gelatinous-signed Fedora kernel + SELinux + Secure Boot]
  akmods[ublue-os/akmods:ogc-44] --> gbase
  base --> gbase[gaming-base<br/>OGC kernel + gaming RPMs + Steam/i686 slice]
  gbase --> gaming[gaming<br/>finalized OGC + isolated native Steam]
  gbase --> gnv[gaming-nvidia<br/>NVIDIA userspace + container-toolkit + open modules]
  akmodsnv[ublue-os/akmods-nvidia-open:ogc-44<br/>kmod-nvidia .ko.xz] --> gnv
```

## Security hardening (`work` image)

- **SELinux Enforcing:** Inherited out of the box from Hummingbird/Fedora.
- **Secure Boot (Milestone 3C)** keeps the upstream shim and installed GRUB.
  Release kernels, external NVIDIA modules, and the ISO-only `grubx64.efi` copy
  (`/usr/share/gelatinous/secure-boot/grubx64.efi`) share one Gelatinous MOK so
  unenrolled machines automatically enter `MokManager` on ISO boot. Upstream
  in-tree modules retain their kernel-native signatures. The full path and
  migration requirements are in [Secure Boot signing](secure-boot.md).
- **Other hardening:** Read-only composefs `/usr` via `bootc` on `btrfs`, kernel
  `lockdown=integrity` (note: this disables hibernation on `work`), loose
  reverse-path filtering (`rp_filter=2`) + kernel/network sysctl hardening,
  modprobe blacklisting of unused legacy protocols/filesystems (including `hfs` /
  `hfsplus`, which disables mounting legacy Mac media on `work`),
  `bootc container lint --fatal-warnings`, rootless Podman, and Flatpak
  sandboxing. TPM2-bound LUKS2 encryption (`cryptsetup`, `tpm2-tools`,
  `tpm2-tss` dracut support, `gelatinous-luks-guard.service`, and
  `gelatinous-tpm2-reenroll.service`) is wired into both the base OS images and
  ADR-0001 install media.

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
3. **Milestone 2B — Kernel cache, flavors, & packaging architecture [Complete (QEMU/KVM verified; physical hardware testing in Milestone 3)]:**
   - Introduce `Containerfile.kernel` (OGC `v7.3.6-ogc2` seeded from
     Hummingbird's Fedora 7.3.6 `.config` + NVIDIA `620.73.04` open modules)
     and multi-stage `work`, `gaming` (Dakota-style isolated native Steam +
     private `/usr/lib/i386-linux-gnu` runtime outside the host rpmdb + `x86_64`
     `gamescope`/`gamemode`/`mangohud`/`vulkan-tools` + `mangohud.i686`), and
     `gaming-nvidia` targets (`work` ordered ahead of `kernel-cache` in
     `Containerfile` so it builds without requiring the kernel cache).
   - Keep build-only bind-mounted Fedora 44 repos (`priority=90` behind
     Hummingbird `priority=10`, strict `.hum*` base preservation check, and
     rpmdb pubkey leak gate) for Milestone 2B; defer an OCI RPM package factory
     under `ghcr.io/kll/glos/packages` to Milestone 3 unless
     triggered sooner by CI/signing reproducibility needs or Fedora/Hummingbird
     ABI drift.
4. **Milestone 3A — `work`-only CI, contract tests, Cosign OIDC, and Renovate [Complete, migrated to GitHub Actions]:**
   - `.github/workflows/build.yml` runs `scripts/check-static.sh`
     (`bash -n`, JSON/TOML/INI/digest & action SHA validation,
     Renovate regex smoke tests, and backing-disk resolution tests), builds
     images via `podman` (`scripts/ci-build-image.sh` +
     `bootc container lint --fatal-warnings`), executes pre-push container
     contract tests (`scripts/test-image-contract.sh`), publishes to
     `ghcr.io/kll/glos/<flavor>` (`sha-*`, `YYYYMMDD`, `latest`; initially
     `work`-only, with PR runs validating without pushing), and signs + verifies
     pushed digests keylessly with Cosign OIDC (`id-token: write`,
     `sigstore/cosign-installer`).
   - **`gaming` / `gaming-nvidia` CI update (2026-12-10):** `OpenGamingCollective/linux`
     `v7.3.8-ogc1` (`7.3.8-ogc1.1.fc44`) landed the `btrfs` `fs-verity` partial-folio
     fix (`fsverity_verify_blocks()`), so `Containerfile.kernel` and source kernel
     compilation were removed. `.github/workflows/build.yml` now builds and
     publishes `work`, `gaming`, and `gaming-nvidia` in a single shared-cache
     `build` job (`work` -> `gaming` -> `gaming-nvidia`) via
     `scripts/ci-build-image.sh` (including `workflow_dispatch` `:test-<slug>`
     prerelease branch builds for bare-metal verification before merging).
   - `renovate.json` configures Mend Renovate (GitHub App) to group
     `BASE_IMAGE`, `BREW_IMAGE`, and `COMMON_IMAGE` daily with auto-merge,
     group `AKMODS_IMAGE` and `AKMODS_NVIDIA_IMAGE` weekly for auto-merge
     when the pinned NVIDIA installer remains compatible, and track
     `UUPD_VERSION`/`UUPD_SHA256` via `github-release-attachments`.
5. **Milestone 3B — ADR-0001 install media, Ventoy UEFI hybrid ISO, TPM2 LUKS2, OEM `cosmic-initial-setup`, branding, & hardware validation [Complete]:**
   - Base OS adds `cryptsetup`, `tpm2-tools`, `plymouth` (+ `plymouth-system-theme`,
     `plymouth-theme-spinner`), `tpm2-tss` dracut support, `fastfetch` + imported
     `kll/glos` branding (`etc/fastfetch/config.jsonc`,
     `usr/share/glos/fastfetch-logo.txt`, `glos-logo` hicolor icons +
     `LOGO="glos-logo"`, `system-logo-white.png`, `/usr/share/pixmaps/faces/pop-robot.png`
     default avatar, Plymouth `watermark.png`), native `google-chrome-stable`
     (`/usr/lib/opt/google` + `/opt/google` `tmpfiles.d` symlink + COSMIC dock
     favorites pin), host mDNS (`resolved` + NetworkManager drop-ins), dynamic
     `greetd` routing (`gelatinous-greetd-config` writing runtime config under
     `/run/greetd/cosmic-greeter-runtime.toml` with `xdm_var_run_t`) for
     live-media `liveuser` autologin and installed first-boot OEM
     `cosmic-initial-setup` (`UID 984`), `gelatinous-oem-handoff.{path,service}`
     (bridging upstream `pop-os/cosmic-greeter` PR #267 `InitialSetupEnd` to
     transfer OEM `.config/cosmic` / `.local/state/cosmic`, create
     `~/.config/cosmic-initial-setup-done`, populate `/etc/{subuid,subgid}`,
     and relabel SELinux, while seeding OEM-only `autotile = true` via `tmpfiles.d`
     to work around `pop-os/cosmic-initial-setup#132` and stripping it during
     handoff so the created user keeps floating windows; retrying non-zero on
     timeout so handoff never silently marks active), `gelatinous-luks-guard.service`
     (first-boot guard via `libcryptsetup` that fails closed if an interrupted
     setup left an empty-passphrase LUKS2 keyslot), and
     `gelatinous-tpm2-reenroll.service` (upgrading temporary PCR 0 LUKS2 tokens to
     bare-metal PCR 7 on first reboot after a Ventoy live install when UEFI
     Secure Boot is active, ordered after `tpm2.target` with actionable MOTD/console
     notices on failure).
   - `iso/raw/` builds both an ADR-0001 `bootc` composefs raw disk image and a
     **Ventoy-compatible UEFI hybrid ISO9660** (`iso/raw/build-iso.sh`: `xorriso`
     + `mksquashfs` zstd `LiveOS/squashfs.img` packing `os-disk.raw`, signed
     `shimx64.efi` → `gcdx64.efi` via `AS cdboot` extracted without entering the
     OS rpmdb, `gelatinous-live-iso.service` initrd loop attachment with `isofs`
     and Ventoy `dm-linear` detection plus removal of Ventoy's `pre-pivot` hooks
     before `/sysroot/etc` overlayfs copy-up can drop SELinux `etc_t` labels,
     `hanthor/systemd` `systemd-sysinstall`/`systemd-repart`/`systemd-cryptenroll`,
     and clean unpatched `hanthor/gnome-setup` pages
     `language;keyboard;prerelease-warning;eula;try-or-install;installer;disk-passphrase;recovery-key;installer-done`
     with `patchelf --add-needed libxml2.so.16`). Auto-unlock TPM2 PCR 7
     enrollment is gated on active UEFI Secure Boot (systems with Secure Boot
     disabled prompt for a disk passphrase + recovery key), and freshly
     installed systems carry the installer layer until their first `bootc upgrade`
     / `uupd` switches to `TARGET_IMGREF` (`ghcr.io/kll/glos/<flavor>:latest` by
     default for `work`, `gaming`, and `gaming-nvidia`). Installed disks land in pristine 0-user OEM state so first boot runs COSMIC's full OEM experience
     (account creation, timezone, appearance, panel/dock layout, workflow,
     shortcuts, launcher) before `greetd` transitions automatically to
     `cosmic-greeter`.
   - Bare-metal checklist documented in `docs/hardware-validation.md`; physical
     bare-metal hardware validation is complete.

6. **Milestone 3C — Common Secure Boot authority [In progress]**
   - Isolate signing from dependency builds, verify every replacement before
     publication and retain independent keyless OCI signatures.
   - Test PRs with throwaway keys. Only protected main releases can use
     the production key, including scheduled and Renovate-triggered builds.
   - [Physical validation](hardware-validation.md#encrypted-flavor-switching)
     confirmed unattended Work → Gaming switching and Gaming → Work rollback
     under Secure Boot with unchanged PCR 7. NVIDIA module loading still
     needs verification on hardware.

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
  host rpmdb (registered globally in `ld.so.cache` via
  `/etc/ld.so.conf.d/00-i386-linux-gnu.conf`, rather than prepending
  `LD_LIBRARY_PATH` in `bin_steam.sh` so pressure-vessel/Steam runtime choices
  stay intact, modeled on `projectbluefin/dakota`'s `elements/gaming/steam-native.bst`),
  alongside host `x86_64` `gamescope`, `gamemode`, `mangohud`, `mangohud.i686`,
  controller rules, and OGC.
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

### Packaging architecture decision (Milestone 2B)

For Milestone 2B, Gelatinous OS **keeps build-only bind-mounted Fedora 44 repos**
(`packages/fedora-44.repo` at `priority=90` behind Hummingbird `priority=10`,
plus `packages/nvidia-container.repo` with `repo_gpgcheck=1` enabled only for
`gaming-nvidia`), combined with pre/post-transaction `.hum*` enforcement and
build-time erasure/lint checks for leaked `.repo` files or `gpg-pubkey` entries.

Rationale:
- Hummingbird `os-minimal` and Fedora 44 resolve cleanly without mutating any
  `.hum*` core package (626–658 host RPMs across the three flavors; `systemd`,
  `glibc`, and `podman` remain Hummingbird `.hum*` builds).
- The only multi-arch friction (`i686` Steam runtime) is already isolated into
  `/usr/lib/i386-linux-gnu` via RPM extraction outside the host rpmdb, and the
  only custom kernel/driver builds (`v7.3.6-ogc2` and NVIDIA `620.73.04` open
  modules) live cleanly in `Containerfile.kernel`.
- Standing up a separate OCI `createrepo_c` package factory before CI/Cosign
  signing is wired up would add maintenance overhead without fixing any current
  build or runtime defect.

Explicit triggers to introduce a nested OCI package factory
(`ghcr.io/kll/glos/packages`) in Milestone 3 or later:
1. Reproducible CI snapshots/mirror pinning and OIDC/Cosign verification of a
   fixed package set across multi-arch/multi-runner builds become necessary.
2. We need to rebuild or patch COSMIC/gaming RPMs locally rather than consuming
   stock Fedora 44 builds.
3. Upstream Fedora 44 SONAME/ABI divergence from Hummingbird forces custom-built
   compatibility RPMs.

### Verified during Milestone 2B (2026-12-01)

- **Content-addressed kernel cache (`Containerfile.kernel`, `752 MB`):**
  `localhost/gelatinous-kernel-cache:3288ca86255804bc` compiles
  `OpenGamingCollective/linux` `v7.3.6-ogc2` (pinned commit
  `7a3cc79a446d0defb3cdf502a2a4d0fefb029e07`, `release=7.3.6-ogc2`) with the
  upstream mainline btrfs fs-verity fix (`254e15591ee4` / `dcf8811f63af`,
  switching `btrfs_verify_folio()` from `fsverity_verify_folio()` to
  `fsverity_verify_blocks()` — required because `v7.3.6-ogc2` still carried the
  pre-fix bug on compressed btrfs composefs reads). Instead of starting from a
  stripped `x86_64_defconfig`, `scripts/build-ogc-kernel.sh` seeds `.config` from
  Hummingbird's `7.3.6-200.fc44.x86_64` config, preserving full hardware support
  (**4,900 `.ko.zst` modules**, `161 MB` installed, `0` plain `.ko` via
  `CONFIG_MODULE_COMPRESS=y`, `CONFIG_MODULE_COMPRESS_ZSTD=y`, and
  `CONFIG_MODULE_COMPRESS_ALL=y`) — compressed firmware loading
  (`CONFIG_FW_LOADER_COMPRESS{_XZ,_ZSTD}=y` for `.xz`/`.zst` `amdgpu`/`i915`/`iwlwifi`
  firmware), HDA/SOF/ACP audio, MediaTek/Realtek/Qualcomm/Intel Wi-Fi &
  Bluetooth, I2C-HID touchpads, KVM/VFIO, WireGuard, USB4, sensors, `MEMCG`,
  `PSI`, `TRANSPARENT_HUGEPAGE`, `LRU_GEN`, `AMD_PMC`, `ZRAM`, `BPF_LSM`,
  `SCHED_CLASS_EXT=y`, `NTSYNC=m`/`=y`, `ANDROID_BINDERFS=y`, `IA32_EMULATION=y`,
  `CONFIG_DRM_I915=m` (preventing `xe.ko` BTF collisions with `vmlinux`),
  `CGROUP_DEBUG` disabled, and SELinux LSM enabled. Rust/KUnit/BPF-preload and
  `MODULE_SIG_ALL` are disabled (`SECURITY_LOCKDOWN_LSM` still selects
  `CONFIG_MODULE_SIG=y`, causing expected taint `E` on unsigned module load),
  and `scripts/install-ogc-kernel.sh` cross-checks `kernel-cache.json` against
  `Containerfile` `ARG`s. Also compiles NVIDIA `620.73.04` `kernel-open` modules
  (`nvidia`, `nvidia-modeset`, `nvidia-drm`, `nvidia-uvm`, `nvidia-peermem`;
  `.run` SHA-256 verified), stripped with `strip --strip-debug` and compressed
  with `zstd` (**5 `.ko.zst` modules**, `13 MB` installed, `0` plain `.ko`)
  into `nvidia-modules-7.3.6-ogc2.tar`.
- **`work` flavor (`3.71 GB`, `626` RPMs, `4,788` modules):** Built
  independently ahead of `kernel-cache`, retains Hummingbird's Fedora-signed
  kernel (`7.3.6-200.fc44.x86_64`, `143 MB` modules) with zero out-of-tree
  `/extra/*.ko*` modules, adds `10-work-hardening.toml` (`lockdown=integrity`,
  relying on Fedora's compiled-in `CONFIG_INIT_ON_ALLOC_DEFAULT_ON=y`, non-merged
  slabs, and default PTI `auto`; note `lockdown=integrity` disables hibernation),
  `60-gelatinous-work-hardening.conf` sysctls (`rp_filter=2` loose RPF and user
  namespaces kept open so Tailscale exit nodes, Flatpak, Podman, and Distrobox
  work cleanly), and modprobe blacklists (including `hfs`/`hfsplus`, preventing
  Mac HFS/HFS+ mounts). Passes `bootc container lint --fatal-warnings`,
  preserves `0555` modes on `/usr/{bin,lib,lib64}`, and passes `SECURE_BOOT=1`
  QEMU/KVM (`OVMF_{CODE,VARS}.secboot.fd`, SMM enabled): `SecureBoot` efivar `1`,
  `lockdown=[integrity]`, `rp_filter=2` + hardened sysctls verified, SELinux
  **Enforcing** with 0 AVC denials pre- and post-login, `btrfs` `/sysroot`, and
  COSMIC Wayland login (`79.9%` pixel diff).
- **`gaming` flavor (`4.63 GB`, `647` RPMs, `4,900` `.ko.zst` modules):**
  Replaces only the allowlisted kernel RPMs with `7.3.6-ogc2` (verifying zero
  collateral package removals and full `.hum*` preservation), installs
  `gamescope 3.16.31`, `gamemode 1.8.2`, `mangohud 0.8.3~rc1`, `steam-devices`,
  and `vulkan-tools 1.4.341.0` (`mangohud` pulls `spdlog` requiring `libfmt.so.11`,
  cleanly selecting Hummingbird `.hum1` builds `fmt 11.2.0-4.1.hum1` and
  `dnf5 5.4.2.1-4.hum1`), and stages Valve's `steam-launcher 1.0.0.87` +
  extracted Fedora 44 `.i686` runtime (including `mangohud.i686` + rewritten
  `MangoHud.x86.json`; Fedora 44 `gamescope` is `x86_64`-only) into
  `/usr/lib/i386-linux-gnu` and `/usr/lib/ld-linux.so.2` (`ld_so_t` / `lib_t`,
  zero `i686` RPMs in host rpmdb, zero `LD_LIBRARY_PATH` override in
  `bin_steam.sh`, exposed globally via `/etc/ld.so.conf.d/00-i386-linux-gnu.conf`,
  `/usr/{bin,lib,lib64}` modes `0555`, top-level `/usr/lib` guarded against
  unowned files/symlinks). Passes `bootc container lint --fatal-warnings` and
  QEMU/KVM verification on `7.3.6-ogc2` with `sched_ext`, `memory` cgroup v2
  controller, `FW_LOADER_COMPRESS*`/`MODULE_COMPRESS_ALL`/`SND_HDA_CODEC_REALTEK`/`I2C_HID_ACPI`,
  only `.ko.zst` modules present (`0` plain `.ko`), `NTSYNC`,
  `ANDROID_BINDERFS`, 0 btrfs `FILE CORRUPTED` errors, verified 32-bit dynamic
  linking via `ldconfig` + `/usr/lib/ld-linux.so.2 --list` (without
  `--library-path`), SELinux **Enforcing** with 0 AVC denials, and COSMIC
  Wayland login (`80.0%` pixel diff).
- **`gaming-nvidia` flavor (`6.54 GB`, `658` RPMs, `4,905` `.ko.zst` modules):**
  Built `FROM gaming-base`, unpacks prebuilt stripped/zstd `620.73.04`
  `kernel-open` modules (`13 MB` in `/extra/nvidia`, verified against
  `kernel-cache.json`), installs NVIDIA userspace with `--no-kernel-module
  --no-install-libglvnd --no-libglx-indirect --no-systemd
  --glvnd-egl-config-path=/usr/share/glvnd/egl_vendor.d
  --compat32-libdir=lib/i386-linux-gnu` (keeping `rpm -V libglvnd* mesa-libGL`
  clean and removing the installer's stray unowned `/usr/lib/libGL.so.1`
  symlink so `ldconfig` has no `/lib/libGL.so*` entry), drops setuid root on
  `nvidia-modprobe` (`0755`) in favor of a dedicated `nvidia-device-nodes.service`
  + `60-gelatinous-nvidia-device-nodes.rules` udev rule ordered
  `Before=display-manager.service systemd-user-sessions.service
  nvidia-cdi-refresh.service`, removes `nvidia-installer`/`nvidia-uninstall`,
  relocates `nvidia_icd_vksc.json` to `/usr/share/vulkansc/icd.d/`, installs
  Vulkan ICD/layers, D-Bus policy, sleep hook & intentional `nvidia-suspend-nofreeze.conf`
  drop-ins (to avoid sleep VT deadlocks on NVIDIA hosts), `libva-nvidia-driver
  0.0.18`, and `nvidia-container-toolkit 1.20.2` (with exact base `gpg-pubkey`
  snapshot equality check in `clean-stage.sh`), and gates both
  `nvidia-device-nodes.service` and `nvidia-cdi-refresh.service` on PCI
  `0x10de` `ExecCondition=` (leaving unenabled `nvidia-powerd.service` disabled).
  Passes `bootc container lint --fatal-warnings` and QEMU/KVM verification:
  GPU-less VM boots with 0 failed units (`nvidia-device-nodes.service` and
  `nvidia-cdi-refresh.service` cleanly `inactive`), 0 AVC denials pre- and
  post-login, 32-bit `libGLX_nvidia.so.0` and `libEGL_nvidia.so.0` resolved via
  `ldconfig`, and COSMIC Wayland login succeeds (`80.0%` pixel diff). Physical
  AMD, Intel, and NVIDIA hardware validation remains open for Milestone 3.

### Milestone 3B upstream checks, architecture decisions, & verification (2026-12-04)

- **OGC prebuilt RPMs & gaming CI re-check (2026-12-04):** Verified
  `OpenGamingCollective/linux` tag `v7.3.6-ogc4` (`619793996114`,
  `fs/btrfs/extent_io.c:507`) still called `fsverity_verify_folio()` without
  the partial-folio fix (`dcf8811f63af`), and `OpenGamingCollective/kernel-packages`'s
  `fedora/kernel.spec` applied no btrfs fs-verity patch. Therefore `gaming` and
  `gaming-nvidia` remained local-only at that point (superseded on 2026-12-10
  when `v7.3.8-ogc1` / `ublue-os/akmods:ogc-44` landed the fix and enabled both
  flavors in `.github/workflows/build.yml`).
- **OCI `packages` factory evaluation:** None of the three triggers above have
  fired (Hummingbird `.hum*` base packages remain intact across all installs,
  zero custom COSMIC RPM patches are required, and Fedora 44 SONAMEs align cleanly),
  so Gelatinous OS continues using build-only bind-mounted Fedora 44 repos.
- **ADR-0001 raw medium vs. Ventoy-compatible UEFI hybrid ISO:** Gelatinous OS
  first builds an ADR-0001 `bootc` composefs raw disk image (`iso/raw/build-raw-image.sh`)
  and wraps it into a standard Ventoy-compatible UEFI hybrid ISO9660
  (`iso/raw/build-iso.sh`: `xorriso -iso-level 3`, `-volid GELATINOUS_WORK`,
  appended GPT EFI System Partition + El Torito UEFI `BOOTX64.EFI` `shimx64.efi` →
  `mmx64.efi` + `ENROLL_GELATINOUS_MOK.cer` + MOK-signed `grubx64.efi` on CI
  releases or Fedora-signed `gcdx64.efi` on local unsigned builds,
  `boot/grub/grub.cfg` + `EFI/BOOT/grub.cfg` + `EFI/fedora/grub.cfg`, and
  `LiveOS/squashfs.img` packing `LiveOS/os-disk.raw`). On unenrolled machines,
  `shimx64.efi` fails verification on the MOK-signed ISO `grubx64.efi` and
  automatically launches `mmx64.efi` (`MokManager`) to enroll
  `ENROLL_GELATINOUS_MOK.cer` from `GLOS-EFI` (matching Ventoy's Secure Boot UX
  on both direct `dd` USB and Ventoy normal mode), with a manual GRUB menu entry
  as fallback. Unlike an unsigned `systemd-boot` ISO, `shimx64.efi` → GRUB →
  signed `vmlinuz` boots under full UEFI Secure Boot (`SecureBoot=1`)
  from CD-ROM, raw `dd` USB, and Ventoy (`dm-linear`). Because Hummingbird's
  `/etc/os-release` uses `ID="hummingbird"` rather than `ID=fedora`, Ventoy's
  initrd `ventoy-uauto-hook.sh` skips disabling SELinux while still installing
  `pre-pivot/*ventoy*` hooks that write directly into `/sysroot/etc/...` before
  `switch_root` / SELinux policy load, copying `/etc` onto `tmpfs` without
  `etc_t` labels (`passwd --delete liveuser` in `gelatinous-live-setup` then
  fails under `Enforcing`). `gelatinous-live-iso` therefore removes any
  Ventoy `pre-pivot` hooks whenever Ventoy is detected, and
  `gelatinous-live-setup` removes `com.system76.CosmicInitialSetup.desktop`
  before creating `liveuser`. On Ventoy or MOK-signed ISO Secure Boot where live
  PCR 7 differs from the installed Fedora-signed GRUB chain,
  `gelatinous-live-definitions` detects `/run/gelatinous-live/ventoy` or
  `gelatinous.live.pcr7-reenroll`, enrolls a temporary PCR 0 TPM2 slot, and
  `gelatinous-sysinstall-post` stages `/etc/gelatinous/tpm2-reenroll-pcr7` so
  `gelatinous-tpm2-reenroll.service` atomically upgrades the LUKS2 TPM2 token to
  bare-metal PCR 7 on first installed boot.
- **Verified Milestone 3B results (2026-12-06):**
  - **Base `work` (`4.42 GB` image):** `scripts/test-image-contract.sh work`
    passed 6/6 checks (`80` manifest entries including `google-chrome-stable
    158.0.8127.107-1`, `fastfetch`, `NetworkManager-wifi`,
    `NetworkManager-bluetooth`, `NetworkManager-wwan`,
    `NetworkManager-config-connectivity-fedora`, `wpa_supplicant`,
    `wireless-regdb`, `iw`, and `ModemManager`; `342` `.hum*` packages preserved;
    `gelatinous-oem-handoff.path` and `gelatinous-tpm2-reenroll.service` enabled;
    `/usr/lib/opt/google` Chrome tree + `tmpfiles.d` symlink + `"google-chrome"`
    dock pin + `resolved`/`NetworkManager` mDNS configs; `/usr/lib/os-release`
    branded to `Gelatinous OS` / `Gelatinous OS (COSMIC Work)` /
    `LOGO="glos-logo"` while keeping Hummingbird `ID`/`VERSION_ID`/`CPE_NAME`;
    `fastfetch`, `glos-logo`, `/usr/share/pixmaps/faces/pop-robot.png`,
    `system-logo-white.png`, and initramfs Plymouth `watermark.png`; and
    `bootc container lint --fatal-warnings`: `14 passed, 1 skipped`). Static
    checks (`./scripts/check-static.sh`) passed (`32` scripts `bash -n`,
    `8/8` `iso/raw/test_medium.py` unit tests, JSON/TOML/INI/pins/Renovate).
  - **Installer container images (`localhost/gelatinous-work-installer:{dev,vm-test}`, `4.78 GB`):**
    Passed `bootc container lint --fatal-warnings`, bundling unpatched
    `hanthor/gnome-setup` (`dac255e9`, `patchelf --add-needed libxml2.so.16`
    verified `601` XKB layouts), `hanthor/systemd` (`04591afb`), signed `gcdx64.efi`
    + `unicode.pf2` extracted from `grub2-efi-x64-cdboot` into `/usr/share/gelatinous/iso/`
    (without adding `grub2-efi-x64-cdboot` to the OS rpmdb), and dracut initramfs
    with `gelatinous-live-iso.service`, `iso9660`, `squashfs`, `loop`, `btrfs`,
    `tpm2-tss`, and `plymouth`.
  - **Production Ventoy-compatible `.iso` (`output/iso/gelatinous-work-installer.iso`, `VM_DEBUG=0`):**
    `4,278,794,240` bytes (`4.0 GiB`, SHA-256
    `145a18481fde8aeedd0c405e2c9438595d498c27482447b290349ab157746bd0`,
    volume label `GELATINOUS_WORK`), wrapping a `3,808.84 MiB` zstd `LiveOS/squashfs.img`
    over shrunk `os-disk.raw` (`6,521,094,144` bytes apparent / `5,228,494,848`
    bytes allocated, `bootc install to-filesystem` in `23s`, `36,754/36,754`
    composefs `fs-verity` objects). Verified extracted `/EFI/BOOT/grub.cfg`
    carries `set timeout=5`, `GELATINOUS_WORK`, and zero debug/serial kargs.
  - **Real Ventoy `1.1.19` QEMU verification (2026-12-06):**
    - Booted `gelatinous-work-installer-debug.iso` via real Ventoy `1.1.19` on an
      exFAT USB disk image with `swtpm` TPM 2.0 and a blank 24 GiB `/dev/vda`:
      verified `getenforce=Enforcing`, `/etc` labeled `system_u:object_r:etc_t:s0`
      (no `tmpfs_t` copy-up), `0` failed systemd units (`gelatinous-live-setup`,
      `ldconfig`, `systemd-hwdb-update` all succeeded), `0` AVC denials,
      `/run/gelatinous-live/ventoy` marker and `TPM2PCRs=0` in `04-copy.conf`,
      `gnome-setup` running without `cosmic-initial-setup`, and
      `io.systemd.SysInstall.ListCandidateDevices` offering `/dev/vda`
      (`fit: enough_free_space`) while guarding Ventoy USB `/dev/sda`
      (`conflicting_disk_label_present`); screenshot visually verified.
    - Booted production `gelatinous-work-installer.iso` via real Ventoy `1.1.19`
      with an already-installed encrypted `target.raw` attached via `snapshot=on`
      and visually confirmed COSMIC boots directly into **gnome-setup** ("Welcome")
      rather than `cosmic-initial-setup` OOBE or the internal disk.
  - **CD-ROM live E2E regression (`e2e-work-encrypted`, `--live-only`, `SECURE_BOOT=1`):**
    Re-verified after the Ventoy `pre-pivot` fix: `gelatinous-work-installer-debug.iso`
    passed Stage 1 live COSMIC + `gnome-setup` + Chrome + mDNS + Wi-Fi with `0` AVCs.
  - **CD-ROM 3-stage OEM E2E (`e2e-work-iso-encrypted`, `SECURE_BOOT=1`, `swtpm`, initial `.iso` build):**
    Passed Stage 1 (UEFI Secure Boot CD-ROM → `shimx64.efi` → `gcdx64.efi` →
    `gelatinous-live-iso.service` mounting `/dev/sr0` + `/dev/loop0` squashfs +
    `/dev/loop1` `os-disk.raw` → `liveuser` COSMIC + headless Chrome + mDNS
    `Global: yes` / `+mDNS` + Wi-Fi plugin/`wpa_supplicant`/`regulatory.db` +
    unpatched `gnome-setup` installing to `/dev/vda`, TPM2 + recovery key, `0` AVCs),
    Stage 2 (unattended TPM2 PCR 7 unlock, `SecureBoot=1`, `lockdown=[integrity]`,
    `Gelatinous OS (COSMIC Work)` BLS/`os-release`, `36,755/36,755` composefs
    `fs-verity`, pristine 0-user OEM boot launching tiled `cosmic-initial-setup`
    `02a..02j` with Gelatinous avatar → `gelatinous-oem-handoff.service`
    transferring OEM configs + stripping `autotile` → automatic `greetd` →
    `cosmic-greeter` transition showing `cosmic` at `10:39 AM` `America/Chicago` →
    COSMIC desktop login with Chrome dock pin, `100.0%` pixel diff, zero
    duplicate initial setup, Brew `7.0.17`, `ujust`, `uupd`, `fastfetch`,
    headless Chrome, Flathub, rootless Podman, `0` AVCs; all screenshots
    visually verified), and Stage 3 (TPM-less Plymouth graphical LUKS dialog
    with slime `watermark.png` → recovery key unlock → `cosmic-greeter`, `0` AVCs).
  - **Direct-`dd` USB hybrid boot (`e2e-work-iso-usb`, `--iso-usb --live-only`):**
    Passed UEFI Secure Boot raw-block boot of `gelatinous-work-installer-debug.iso`
    through `gelatinous-live-iso.service` → live COSMIC + `gnome-setup` + Chrome
    + mDNS + Wi-Fi with `0` AVCs (screenshot visually verified).
  - **Raw disk OEM E2E (`e2e-work-encrypted`):**
    Also passed full 3-stage OEM E2E (`36,749/36,749` composefs `fs-verity`,
    `0` AVCs across all stages, all 20 screenshots visually verified).
  - **Ventoy PCR 7 re-enrollment test (`gelatinous-tpm2-reenroll.service`):**
    Snapshot VM test on encrypted `target.raw` converted TPM2 token `[7] → [0]`
    to simulate a Ventoy install, planted `/etc/gelatinous/tpm2-reenroll-pcr7`,
    and confirmed `gelatinous-tpm2-reenroll.service` atomically upgraded the
    LUKS2 TPM2 token from `[[0]]` back to `[[7]]` (wiping slot `3`), removed
    the marker, and left `0` AVCs.

Milestones 1–3B (including unified GHCR CI for `work`, `gaming`, and
`gaming-nvidia`, plus physical bare-metal hardware validation) are complete. Only
the optional OCI RPM package factory (`ghcr.io/kll/glos/packages`) remains
intentionally deferred unless one of the Milestone 2B triggers fires.

## Upstream references

- [projectbluefin/utah](https://github.com/projectbluefin/utah): `README.md`,
  `Containerfile`, `Containerfile.kernel`, `packages/utah.toml`,
  `docs/building.md`
- [projectbluefin/utah-packages](https://github.com/projectbluefin/utah-packages):
  `README.md`
- [Fedora Hummingbird Linux (Fedora Magazine)](https://fedoramagazine.org/fedora-hummingbird-linux-taking-the-hummingbird-model-to-the-full-os/)
- [Fedora Hummingbird Wiki](https://fedoraproject.org/wiki/Hummingbird)
