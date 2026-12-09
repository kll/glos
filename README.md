# Gelatinous OS

Custom **COSMIC** `bootc` OS images built on **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`) and hosted on GitHub (`github.com/kll/glos`, `ghcr.io/kll/glos`).

See [docs/design.md](docs/design.md) for architecture, target image flavors (`work`, `gaming`, `gaming-nvidia`), and rollout milestones.

## Current Status — Milestone 3B

- **Base OS & CI (`work`):** Automated GitHub Actions CI builds `work` (`ghcr.io/kll/glos/work`), runs static checks, `bootc container lint --fatal-warnings`, and [scripts/test-image-contract.sh](scripts/test-image-contract.sh), and signs/verifies digests keylessly with Sigstore OIDC/Cosign. The base OS includes `cryptsetup`, `tpm2-tools`, `plymouth`, `tpm2-tss` dracut support, `fastfetch` + `kll/glos` branding (`glos-logo`, Plymouth `watermark.png`, default Gelatinous avatar), native `google-chrome-stable` pinned on the COSMIC dock, host `.local` mDNS (`resolved` + NetworkManager), Wi-Fi plumbing (`NetworkManager-wifi`, `wpa_supplicant`, `wireless-regdb`), dynamic `greetd` routing (`gelatinous-greetd-config` via `/run/greetd/cosmic-greeter-runtime.toml`), first-boot `cosmic-initial-setup` OEM onboarding + `gelatinous-oem-handoff.{path,service}`, `gelatinous-luks-guard.service` (first-boot empty-passphrase LUKS2 guard), and `gelatinous-tpm2-reenroll.service` for automatic Ventoy PCR 0 → PCR 7 TPM2 upgrades when UEFI Secure Boot is active.
- **ADR-0001 Live Install Media & Ventoy UEFI Hybrid ISO (`iso/raw/`):** Layered installer image ([iso/raw/Containerfile](iso/raw/Containerfile)) packaging `hanthor/systemd` (`systemd-sysinstall`/`systemd-repart`/`systemd-cryptenroll`), `hanthor/gnome-setup`, and signed `gcdx64.efi` (`grub2-efi-x64-cdboot`) on COSMIC Wayland (`liveuser` autologin), plus a rootless KVM raw medium builder ([iso/raw/build-raw-image.sh](iso/raw/build-raw-image.sh)) and Ventoy-compatible UEFI hybrid ISO9660 builder ([iso/raw/build-iso.sh](iso/raw/build-iso.sh)) packing `LiveOS/squashfs.img` with Ventoy `pre-pivot` SELinux preservation, TPM2 PCR 7 (or Ventoy PCR 0 → PCR 7) + recovery-key LUKS2 encryption, or optional unencrypted copy.
- **Automated E2E & Hardware Validation:** [scripts/verify-installer-e2e.sh](scripts/verify-installer-e2e.sh) tests live medium boot (raw disk, UEFI CD-ROM ISO, and direct-`dd` USB ISO), `SysInstall`/`CryptEnroll`, `SECURE_BOOT=1`, `swtpm` TPM2 unlock, `cosmic-initial-setup` OEM → `cosmic-greeter` → desktop transition, and TPM-less Plymouth recovery-key unlock, alongside real Ventoy `1.1.19` QEMU verification and bare-metal testing via [docs/hardware-validation.md](docs/hardware-validation.md).
- **Deferred from CI (`gaming` / `gaming-nvidia`):** Upstream `v7.3.6-ogc4` (`OpenGamingCollective/linux`) still lacks the btrfs `fs-verity` partial-folio fix (`dcf8811f63af`), so gaming flavors remain local-only (`just build-kernel-cache`, `just build gaming`, `just build gaming-nvidia`).

## Published Image & Verification

The CI-published `work` image is pushed to `ghcr.io/kll/glos/work` (`:latest`, `:YYYYMMDD`, and `:sha-<short>`). Verify the signature on an immutable digest using Sigstore Cosign:

```bash
DIGEST="$(skopeo inspect --format '{{.Digest}}' docker://ghcr.io/kll/glos/work:latest)"
cosign verify "ghcr.io/kll/glos/work@${DIGEST}" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --certificate-identity "https://github.com/kll/glos/.github/workflows/build.yml@refs/heads/main"
```

## Build a Bootable ISO Locally

CI publishes the `bootc` OCI image (`ghcr.io/kll/glos/work`); installer ISOs are built locally (rootlessly, no host `sudo` needed for building) because standard CI artifacts and GitHub Releases cap single assets below the ~4 GiB ISO size.

### Prerequisites

Install on your Linux build host: `podman`, `qemu-system-x86_64`, `/dev/kvm`, `/usr/libexec/virtiofsd`, `xorriso`, `mksquashfs` (`squashfs-tools`), and `python3` (plus optional `just`).

### Fastest Path — From the CI-Published `work` Image

Skips rebuilding the base OS locally and wraps `ghcr.io/kll/glos/work:latest` into `output/iso/gelatinous-work-installer.iso`:

```bash
just iso-from-registry
```

Or without `just`:

```bash
podman pull ghcr.io/kll/glos/work:latest
SOURCE_IMAGE=ghcr.io/kll/glos/work:latest ./iso/raw/build-installer-image.sh work dev
./iso/raw/build-iso.sh localhost/gelatinous-work-installer:dev output/iso/gelatinous-work-installer.iso
```

### Full Build From Local Source

Builds the base OS image, layered installer image, and Ventoy-compatible UEFI hybrid `.iso`:

```bash
just iso                # work flavor (default) -> output/iso/gelatinous-work-installer.iso
# For gaming / gaming-nvidia, run `just build-kernel-cache` once first, then pass a target
# registry ref (or opt into offline/local-only testing, since CI does not publish gaming yet):
# ALLOW_UNPUBLISHED_TARGET=1 just iso gaming
# ALLOW_UNPUBLISHED_TARGET=1 just iso gaming-nvidia
```

*(Freshly installed systems carry the installer layer until their first `bootc upgrade` / `uupd` switches to `TARGET_IMGREF`, defaulting to `ghcr.io/kll/glos/work:latest`.)*

Or without `just`:

```bash
./scripts/build-image.sh work
./iso/raw/build-installer-image.sh work dev
./iso/raw/build-iso.sh localhost/gelatinous-work-installer:dev output/iso/gelatinous-work-installer.iso
```

### Put on a USB Drive

- **Ventoy (recommended):** Copy `output/iso/gelatinous-work-installer.iso` onto your mounted Ventoy partition (`rsync -h --progress output/iso/gelatinous-work-installer.iso /run/media/$USER/Ventoy/ && sync`), then select **Boot in normal mode** in Ventoy.
- **Direct USB flash (`dd`):** Identify your USB block device (`lsblk`), unmount any partitions on it, and write the `.iso` directly (replacing `/dev/sdX`):
  ```bash
  sudo dd if=output/iso/gelatinous-work-installer.iso of=/dev/sdX bs=4M oflag=direct status=progress && sync
  ```

See [docs/hardware-validation.md](docs/hardware-validation.md) for bare-metal firmware settings, install modes, first-boot OEM onboarding, and diagnostic checks.

## One-Time GitHub & Renovate Setup

1. **Public GHCR package visibility:** After the first `main` workflow run pushes `ghcr.io/kll/glos/work`, switch package visibility from **Private** to **Public** in GitHub Packages settings so `bootc` and anonymous `podman pull` work without authentication.
2. **Daily schedule:** [.github/workflows/build.yml](.github/workflows/build.yml) defines a `0 7 * * *` UTC daily schedule on `main` (after Renovate's `before 6am` UTC window) so `work:latest` rebuilds daily with current Fedora 44 RPMs (this is also the security-update path for host-installed `google-chrome-stable`, delivered to systems via `uupd`).
3. **Mend Renovate app:** Enable `kll/glos` in the Mend Renovate GitHub App so `renovate.json` runs without maintaining an in-repo `RENOVATE_TOKEN`.
4. **Repository rules, auto-merge, & secret scanning:** Under *Settings → General*, enable **Allow auto-merge**; under *Settings → Rules → Rulesets*, require `Static checks` and `Build & test work image` before merging to `main` so Renovate's `platformAutomerge` only lands green updates; under *Settings → Code security*, enable **Secret scanning** and **Push protection**.

## Repository Layout

- [Containerfile](Containerfile) — Multi-stage Hummingbird + COSMIC `bootc` definition (`brew`, `common`, `base`, `work`, `kernel-cache`, `steam-runtime-i686`, `gaming-base`, `gaming`, `gaming-nvidia`).
- [Containerfile.kernel](Containerfile.kernel) — Builds OGC `v7.3.6-ogc2` + NVIDIA `620.73.04` open modules into `/gelatinous-cache` (`FROM scratch`) for local `gaming` / `gaming-nvidia` builds.
- [.github/workflows/build.yml](.github/workflows/build.yml) — GitHub Actions workflow for `work` (static lint, `podman` build + contract tests, push to GHCR, and keyless OIDC/Cosign sign + verify).
- [renovate.json](renovate.json) — Mend Renovate config tracking digest-pinned `work` base/helper images and `uupd` binary/SHA-256 with auto-merge.
- [packages/](packages/) — Package manifests ([cosmic.toml](packages/cosmic.toml), [gaming.toml](packages/gaming.toml), [gaming-nvidia.toml](packages/gaming-nvidia.toml)), build-only repo configs & GPG keys ([fedora-44.repo](packages/fedora-44.repo), [RPM-GPG-KEY-fedora-44-primary](packages/RPM-GPG-KEY-fedora-44-primary), [google-chrome.repo](packages/google-chrome.repo), [RPM-GPG-KEY-google-chrome](packages/RPM-GPG-KEY-google-chrome), [nvidia-container.repo](packages/nvidia-container.repo), [RPM-GPG-KEY-nvidia-container-toolkit](packages/RPM-GPG-KEY-nvidia-container-toolkit)), and [kernel-patches/](packages/kernel-patches/).
- [system_files/](system_files/) — Layered overlays for [common/](system_files/common/), [work/](system_files/work/), [gaming/](system_files/gaming/), and [gaming-nvidia/](system_files/gaming-nvidia/).
- [scripts/](scripts/) — CI & static/contract checks ([check-static.sh](scripts/check-static.sh), [check-pins.sh](scripts/check-pins.sh), [test-image-contract.sh](scripts/test-image-contract.sh), [ci-build-work.sh](scripts/ci-build-work.sh)), kernel cache ([kernel-cache-tag.sh](scripts/kernel-cache-tag.sh), [build-kernel-cache.sh](scripts/build-kernel-cache.sh), [build-ogc-kernel.sh](scripts/build-ogc-kernel.sh), [build-nvidia-modules.sh](scripts/build-nvidia-modules.sh)), image assembly ([build-image.sh](scripts/build-image.sh), [install-packages.sh](scripts/install-packages.sh), [stage-base.sh](scripts/stage-base.sh), [install-ogc-kernel.sh](scripts/install-ogc-kernel.sh), [stage-steam-i686.sh](scripts/stage-steam-i686.sh), [install-nvidia.sh](scripts/install-nvidia.sh), [rebuild-initramfs.sh](scripts/rebuild-initramfs.sh), [configure-system.sh](scripts/configure-system.sh), [configure-branding.sh](scripts/configure-branding.sh), [clean-stage.sh](scripts/clean-stage.sh)), and VM / installer verification ([build-disk.sh](scripts/build-disk.sh), [boot-vm.sh](scripts/boot-vm.sh), [verify-vm.sh](scripts/verify-vm.sh), [verify-installer-e2e.sh](scripts/verify-installer-e2e.sh)).
- [iso/raw/](iso/raw/) — ADR-0001 live installer image ([iso/raw/Containerfile](iso/raw/Containerfile)), medium layout & shrink helpers ([iso/raw/medium.py](iso/raw/medium.py), [iso/raw/test_medium.py](iso/raw/test_medium.py)), and builders ([iso/raw/build-installer-image.sh](iso/raw/build-installer-image.sh), [iso/raw/build-raw-image.sh](iso/raw/build-raw-image.sh), [iso/raw/build-iso.sh](iso/raw/build-iso.sh)).
- [docs/hardware-validation.md](docs/hardware-validation.md) — Bare-metal AMD/Intel/NVIDIA Turing+ hardware validation checklist.
- [Justfile](Justfile) — Task shortcuts (`check`, `test-contract`, `build-kernel-cache`, `build`, `build-debug`, `build-all`, `disk`, `boot-vm`, `verify-vm`, `build-installer-image`, `build-installer-raw`, `build-installer-debug`, `build-installer-iso`, `build-installer-iso-debug`, `iso`, `iso-from-registry`, `verify-installer`, `verify-installer-iso`).

## Local Build & Verification

All scripts run rootlessly with `podman`, `qemu-system-x86_64`, `/dev/kvm`, and `/usr/libexec/virtiofsd` (`iso/raw/build-iso.sh` also uses `xorriso` and `mksquashfs`). Only [scripts/build-disk.sh](scripts/build-disk.sh) supports an opt-in rootful `sudo podman` path via `ROOTFUL=1`.

```bash
# 0. Run fast static checks (bash -n, pin sync, JSON/TOML, @sha256 pins, Renovate regex)
./scripts/check-static.sh

# 1. Build & lint `work` (and run container-level contract tests)
./scripts/build-image.sh work
./scripts/test-image-contract.sh work localhost/gelatinous-work:dev

# 2. Local gaming flavors (deferred from CI; requires building the kernel cache first)
./scripts/build-kernel-cache.sh
./scripts/build-image.sh gaming
./scripts/build-image.sh gaming-nvidia

# 3. Build local VM diagnostic tags (enables sshd in :vm-test images only)
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh work
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh gaming
ENABLE_SSHD=1 IMAGE_TAG=vm-test ./scripts/build-image.sh gaming-nvidia

# 4. Install a flavor image to a bootable 20G sparse btrfs disk image
OUT_DIR=output/work ./scripts/build-disk.sh localhost/gelatinous-work:vm-test
OUT_DIR=output/gaming ./scripts/build-disk.sh localhost/gelatinous-gaming:vm-test
OUT_DIR=output/gaming-nvidia ./scripts/build-disk.sh localhost/gelatinous-gaming-nvidia:vm-test

# 5. Run automated QEMU/KVM boot, SELinux, flavor, greeter, and COSMIC login checks
SECURE_BOOT=1 ./scripts/verify-vm.sh --flavor work output/work/bootable.raw
./scripts/verify-vm.sh --flavor gaming output/gaming/bootable.raw
./scripts/verify-vm.sh --flavor gaming-nvidia output/gaming-nvidia/bootable.raw

# 6. Build and verify ADR-0001 live install media & Ventoy-compatible ISO (TPM2 + Secure Boot + cosmic-initial-setup)
./iso/raw/build-installer-image.sh work dev
./iso/raw/build-iso.sh localhost/gelatinous-work-installer:dev output/iso/gelatinous-work-installer.iso
./iso/raw/build-installer-image.sh work vm-test
VM_DEBUG=1 ./iso/raw/build-iso.sh localhost/gelatinous-work-installer:vm-test output/iso/gelatinous-work-installer-debug.iso
./scripts/verify-installer-e2e.sh --flavor work output/iso/gelatinous-work-installer-debug.iso
./scripts/verify-installer-e2e.sh --flavor work --iso-usb --live-only output/iso/gelatinous-work-installer-debug.iso
./scripts/verify-installer-e2e.sh --flavor work --unencrypted output/iso/gelatinous-work-installer-debug.iso
```

If `just` is installed, equivalent recipes are available (`just check`, `just test-contract`, `just build-kernel-cache`, `just build <flavor>`, `just build-debug <flavor>`, `just build-all`, `just disk <ref>`, `just verify-vm <disk>`, `just boot-vm <disk>`, `just iso`, `just iso-from-registry`, `just build-installer-image`, `just build-installer-raw`, `just build-installer-debug`, `just build-installer-iso`, `just build-installer-iso-debug`, `just verify-installer`, `just verify-installer-iso`).
