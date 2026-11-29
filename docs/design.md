# Gelatinous OS (Fedora Hummingbird + COSMIC) — Design Notes

Research notes and target architecture for a custom COSMIC `bootc` operating
system modeled on Project Bluefin's **Utahraptor** (`projectbluefin/utah` +
`projectbluefin/utah-packages`) on top of **Fedora Hummingbird**.

Research date: 2026-11-29. Upstream version pins and pre-alpha status below go
stale quickly — verify against current upstream before relying on specifics.

## Goal

- One common COSMIC base, built once, with Homebrew and `ujust` everywhere.
- Three published images:
  - **work**: base + standard Fedora/Hummingbird kernel, security-hardened
    (SELinux Enforcing, Secure Boot once upstream signing lands).
  - **gaming**: base + native Steam and a gaming stack + the OGC kernel.
  - **gaming-nvidia**: gaming + NVIDIA open kernel modules and userspace built
    against the OGC kernel.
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
| Kernel & NVIDIA caching | `Containerfile.kernel` compiles kernels + NVIDIA open modules once into a content-hashed OCI cache image | BuildStream graph + `oci_append_layer.py` boot layers |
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
     so `glibc-all-langpacks`, hardware firmware, and desktop daemons must be
     explicitly installed).
   - **Kernel cache (`Containerfile.kernel`):** Compiles the standard/patched
     kernel, the OGC gaming kernel (`sched_ext`, `binderfs`), and NVIDIA open
     kernel modules (Turing+ / GTX 16xx / RTX 20xx+) once into a content-hashed
     OCI cache image. All image flavors build `FROM` it and unpack prebuilt
     kernels/modules instead of recompiling.
   - **Universal Blue reuse:** `COPY --from=` for `ghcr.io/ublue-os/brew` and
     `ghcr.io/projectbluefin/common` (trimmed of GNOME-specific recipes), plus
     local `system_files/`.
   - **Layer discipline & linting:** Fold `RUN` steps, declare per-image `ARG`s
     late to preserve layer caching, clean build-time `/var` and `/boot`
     residue, verify RPM/desktop contracts, and run
     `bootc container lint --fatal-warnings`.

## Target shape for COSMIC

### Desktop stack

- **Session & shell (host RPMs):** `cosmic-session`, `cosmic-comp`,
  `cosmic-panel`, `cosmic-applets`, `cosmic-bg`, `cosmic-launcher`,
  `cosmic-app-library`, `cosmic-notifications`, `cosmic-osd`, `cosmic-osk`,
  `cosmic-idle`, `cosmic-workspaces`, `cosmic-settings-daemon`, `cosmic-randr`,
  `cosmic-screenshot`, `xdg-desktop-portal-cosmic`, `cosmic-settings`,
  `cosmic-files`, `cosmic-icon-theme`, `cosmic-wallpapers`, `pop-launcher`.
- **Display manager:** `greetd` + `cosmic-greeter` (replaces GDM).
- **Skip GNOME:** No GNOME Shell, Mutter, GDM, or `xdg-desktop-portal-gnome`.
- **Flatpak-first for apps:** Prefer Flatpaks for end-user apps (including
  `cosmic-edit`, `cosmic-term`, `cosmic-player`, `cosmic-store` if available on
  Flathub / System76's remote, otherwise package as host RPMs).
- **Common plumbing:** `glibc-all-langpacks`, hardware firmware, PipeWire +
  WirePlumber, NetworkManager, BlueZ, UPower, `power-profiles-daemon` or
  `tuned-ppd`, Flatpak, GVFS, UDisks, Podman/Distrobox, Homebrew, `ujust`,
  `uupd`.

### Image hierarchy

| Image | Base | Extra layer | Kernel |
|---|---|---|---|
| `work` | common COSMIC base | hardening config | Hummingbird / Fedora standard kernel |
| `gaming` | common COSMIC base | native Steam, 32-bit libs, gamescope, GameMode, MangoHud, controller rules | OGC kernel (from kernel cache) |
| `gaming-nvidia` | `gaming` | NVIDIA userspace, VA-API, container toolkit | OGC kernel + NVIDIA open modules (from kernel cache) |

```mermaid
flowchart LR
  hum[Fedora Hummingbird<br/>os-minimal] --> kcache[Containerfile.kernel<br/>standard + OGC + NVIDIA modules]
  pkgs[packages OCI<br/>COSMIC RPMs bind-mounted] --> base
  kcache --> base[common COSMIC base<br/>COSMIC + brew + ujust]
  base --> work[work<br/>standard kernel + SELinux]
  base --> gaming[gaming<br/>Steam, gamescope + OGC kernel]
  gaming --> gnv[gaming-nvidia<br/>NVIDIA userspace + open modules]
```

## Security hardening (`work` image)

- **SELinux Enforcing:** Inherited out of the box from Hummingbird/Fedora.
- **Secure Boot:**
  - In Utah pre-alpha, Secure Boot is disabled because Utah rebuilds Fedora's
    kernel with a btrfs fs-verity patch (invalidating Fedora's signature) and
    intentionally avoids custom MOK while waiting on upstream signing
    (`projectbluefin/utah` #1225, #1379–#1381).
  - For **`work`**: once the kernel fix lands upstream (or if Hummingbird's
    signed kernel works as-is), `work` gets upstream-signed Secure Boot with no
    MOK enrollment.
  - For **`gaming` / `gaming-nvidia`**: OGC kernel + out-of-tree NVIDIA modules
    require either upstream signing or a custom MOK key.
- **Other hardening:** Read-only composefs `/usr` via `bootc`, TPM2-bound LUKS2
  encryption, `bootc container lint --fatal-warnings`, rootless Podman, Flatpak
  sandboxing.

## Phased rollout

1. **Milestone 1 — Minimal bootable COSMIC prototype (single repo):**
   - Start in this single repo without splitting out a package-factory repo yet.
   - Build a minimal `Containerfile` `FROM quay.io/hummingbird-community/os-minimal`
     with COSMIC + `greetd`/`cosmic-greeter` (using Fedora repos at build time
     first to map the exact dependency closure).
   - Pass `bootc container lint --fatal-warnings` and boot to a working COSMIC
     desktop in a local QEMU/KVM VM (`bootc install to-disk` + `scripts/boot-vm.sh` /
     `scripts/verify-vm.sh`).
2. **Milestone 2 — Common base + flavors + caching:**
   - Add `ublue-os/brew`, `ujust`, `uupd`, locales/firmware, and COSMIC
     defaults.
   - Introduce `Containerfile.kernel` and the `work`, `gaming`, and
     `gaming-nvidia` flavors.
   - Decide whether to split out an OCI RPM package factory (a la
     `utah-packages`) or keep packages in a nested image path under this GitLab
     project.
3. **Milestone 3 — CI, signing, and install media:**
   - Wire up `.gitlab-ci.yml` builds, OIDC/Cosign signing, Renovate digest
     pinning, contract tests, and install media (investigating `dakota-iso` /
     `gnome-setup` compatibility with a COSMIC live session).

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

Still open for Milestones 2 & 3:

- How `projectbluefin/utah` handles native Steam, 32-bit (`i686`) libraries,
  and `gamescope` on Hummingbird.
- Whether `dakota-iso` (`gnome-setup`) works cleanly for installing a COSMIC
  image.

## Upstream references

- [projectbluefin/utah](https://github.com/projectbluefin/utah): `README.md`,
  `Containerfile`, `Containerfile.kernel`, `packages/utah.toml`,
  `docs/building.md`
- [projectbluefin/utah-packages](https://github.com/projectbluefin/utah-packages):
  `README.md`
- [Fedora Hummingbird Linux (Fedora Magazine)](https://fedoramagazine.org/fedora-hummingbird-linux-taking-the-hummingbird-model-to-the-full-os/)
- [Fedora Hummingbird Wiki](https://fedoraproject.org/wiki/Hummingbird)
