# Gelatinous OS

Custom **COSMIC** `bootc` OS images built on **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`) and hosted on GitHub (`github.com/kll/glos`, `ghcr.io/kll/glos`).

See [docs/design.md](docs/design.md) for architecture, target image flavors (`work`, `gaming`, `gaming-nvidia`), and rollout milestones.

## Current Status — Milestone 3C

**Secure Boot migration required before updating.** All three CI images now require
the Gelatinous MOK when Secure Boot is enabled. Read the [signing and enrollment
guide](docs/secure-boot.md) before rollout. Keep your recovery key available.

Milestones 1–3B (including unified GitHub Actions CI / GHCR publishing for all three flavors and bare-metal hardware validation) are complete.

- **Base OS & CI (`work`, `gaming`, `gaming-nvidia`):** Automated GitHub Actions CI ([.github/workflows/build.yml](.github/workflows/build.yml)) builds all three flavors (`ghcr.io/kll/glos/{work,gaming,gaming-nvidia}`) in a single shared-cache job, runs static checks, `bootc container lint --fatal-warnings`, and [scripts/test-image-contract.sh](scripts/test-image-contract.sh), and signs/verifies digests keylessly with Sigstore OIDC/Cosign. The common base includes `cryptsetup`, `tpm2-tools`, `plymouth`, `tpm2-tss` dracut support, `fastfetch` + `kll/glos` branding (`glos-logo`, Plymouth `watermark.png`, default Gelatinous avatar), native `google-chrome-stable` pinned on the COSMIC dock, the `oo7` Secret Service stack (`oo7-daemon`, `oo7-portal`, `pam_oo7.so`, `oo7-cli`, `git-credential-oo7`), host `.local` mDNS (`systemd-resolved` resolve-only + `avahi-daemon` + NetworkManager), Wi-Fi plumbing (`NetworkManager-wifi`, `wpa_supplicant`, `wireless-regdb`), dynamic `greetd` routing (`gelatinous-greetd-config` via `/run/greetd/cosmic-greeter-runtime.toml`), first-boot `cosmic-initial-setup` OEM onboarding + `gelatinous-oem-handoff.{path,service}`, `gelatinous-luks-guard.service` (first-boot empty-passphrase LUKS2 guard), and `gelatinous-tpm2-reenroll.service` for automatic Ventoy PCR 0 → PCR 7 TPM2 upgrades when UEFI Secure Boot is active.
- **Prebuilt OGC Gaming Kernels (`gaming` / `gaming-nvidia`):** Consumes the pinned OGC kernel and matching NVIDIA open kernel modules directly from `ghcr.io/ublue-os/akmods:ogc-44` and `ghcr.io/ublue-os/akmods-nvidia-open:ogc-44`—eliminating local/CI source kernel compilation. The enrollment helper `ujust enroll-secure-boot-key` uses the Gelatinous certificate in CI images and the upstream Universal Blue certificate in unmodified local builds.
- **ADR-0001 Live Install Media & Ventoy UEFI Hybrid ISO (`iso/raw/`):** Layered installer image ([iso/raw/Containerfile](iso/raw/Containerfile)) packaging `hanthor/systemd` (`systemd-sysinstall`/`systemd-repart`/`systemd-cryptenroll`), `hanthor/gnome-setup`, and signed `gcdx64.efi` (`grub2-efi-x64-cdboot`) on COSMIC Wayland (`liveuser` autologin), plus a rootless KVM raw medium builder ([iso/raw/build-raw-image.sh](iso/raw/build-raw-image.sh)) and Ventoy-compatible UEFI hybrid ISO9660 builder ([iso/raw/build-iso.sh](iso/raw/build-iso.sh)) packing `LiveOS/squashfs.img` with Ventoy `pre-pivot` SELinux preservation, TPM2 PCR 7 (or Ventoy PCR 0 → PCR 7) + recovery-key LUKS2 encryption, or optional unencrypted copy.
- **Automated E2E & Hardware Validation:** [scripts/verify-installer-e2e.sh](scripts/verify-installer-e2e.sh) tests live medium boot (raw disk, UEFI CD-ROM ISO, and direct-`dd` USB ISO), `SysInstall`/`CryptEnroll`, `SECURE_BOOT=1`, `swtpm` TPM2 unlock, `cosmic-initial-setup` OEM → `cosmic-greeter` → desktop transition, and TPM-less Plymouth recovery-key unlock, alongside real Ventoy `1.1.19` QEMU verification and bare-metal testing via [docs/hardware-validation.md](docs/hardware-validation.md).

## Published Images & Verification

CI publishes `work`, `gaming`, and `gaming-nvidia` to `ghcr.io/kll/glos/<flavor>` (`:latest`, `:YYYYMMDD`, and `:sha-<short>` from `main`). Verify the signature on an immutable digest using Sigstore Cosign:

```bash
FLAVOR=work   # or gaming, gaming-nvidia
DIGEST="$(skopeo inspect --format '{{.Digest}}' "docker://ghcr.io/kll/glos/${FLAVOR}:latest")"
cosign verify "ghcr.io/kll/glos/${FLAVOR}@${DIGEST}" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --certificate-identity "https://github.com/kll/glos/.github/workflows/build.yml@refs/heads/main"
```

### First update from an affected composefs installation

The running deployment finalizes the update during shutdown. If
`systemctl show bootc-finalize-staged.service -p After` lacks `tmp.mount`
and your system uses `tmp.mount`, apply this runtime fix before the first
upgrade to a fixed image. Follow the Secure Boot instructions above first.

```bash
sudo systemctl edit --runtime --drop-in=90-keep-tmp.conf --stdin bootc-finalize-staged.service <<'EOF'
[Unit]
RequiresMountsFor=/tmp
EOF
systemctl show bootc-finalize-staged.service -p After
sudo bootc status
```

Confirm `tmp.mount` appears before proceeding. If no update is staged, run
`sudo bootc upgrade`. Check `sudo bootc status` for the intended staged
version and digest before rebooting normally. After reboot, compare the
booted digest with that staged digest and inspect
`sudo journalctl -b -1 -u bootc-finalize-staged.service -u tmp.mount`.
The service should stop successfully before unmounting begins. The runtime
file disappears on reboot. Check `systemctl cat bootc-finalize-staged.service`
for the vendor drop-in before relying on subsequent updates.

### Prerelease Branch Builds (Hardware Testing Before Merging)

To publish signed prerelease test tags from a PR/feature branch without touching `:latest`, dispatch the workflow against that branch (`workflow_dispatch` on a non-`main` branch pushes `:test-<slug>` and `:test-<slug>-sha-<short>`):

```bash
# Build & publish all flavors (or pass -f flavor=gaming / -f flavor=gaming-nvidia)
gh workflow run build.yml --ref <branch>
# Or with a custom tag suffix:
gh workflow run build.yml --ref <branch> -f flavor=gaming-nvidia -f tag_slug=nv-test
```

Each prerelease run has its own disposable MOK. Test in a VM with the
`enrollment-certificate` artifact from that run. Use images from the same
run for switch tests. In that VM, or when building local test media:

```bash
sudo bootc switch ghcr.io/kll/glos/gaming-nvidia:test-<slug>
just iso-from-registry gaming-nvidia test-<slug>
```

## Build a Bootable ISO Locally

CI publishes the `bootc` OCI images (`ghcr.io/kll/glos/{work,gaming,gaming-nvidia}`); installer ISOs are built locally (rootlessly, no host `sudo` needed for building) because standard CI artifacts and GitHub Releases cap single assets below the ~4 GiB ISO size.

### Prerequisites

Install on your Linux build host: `podman`, `qemu-system-x86_64`, `/dev/kvm`, `/usr/libexec/virtiofsd`, `xorriso`, `mksquashfs` (`squashfs-tools`), and `python3` (plus optional `just`).

### Fastest Path — From a CI-Published Image

Skips rebuilding the base OS locally and wraps `ghcr.io/kll/glos/<flavor>:latest` into `output/iso/gelatinous-<flavor>-installer.iso`:

```bash
just iso-from-registry               # work (default)
just iso-from-registry gaming        # or gaming-nvidia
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
just iso gaming
just iso gaming-nvidia
```

*(Freshly installed systems carry the installer layer until their first `bootc upgrade` / `uupd` switches to `TARGET_IMGREF`, defaulting to `ghcr.io/kll/glos/<flavor>:latest`.)*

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

1. **Public GHCR package visibility:** After the first workflow run pushes each flavor (`work`, `gaming`, `gaming-nvidia`), switch package visibility from **Private** to **Public** in GitHub Packages settings so `bootc` and anonymous `podman pull` work without authentication.
2. **Daily schedule:** [.github/workflows/build.yml](.github/workflows/build.yml) defines a `0 7 * * *` UTC daily schedule on `main` (after Renovate's `before 6am` UTC window) so `:latest` images rebuild daily with current Fedora 44 RPMs (this is also the security-update path for host-installed `google-chrome-stable`, delivered to systems via `uupd`).
3. **Mend Renovate app:** Enable `kll/glos` in the Mend Renovate GitHub App so `renovate.json` runs without maintaining an in-repo `RENOVATE_TOKEN`.
4. **Repository rules, auto-merge, & secret scanning:** Under *Settings → General*, enable **Allow auto-merge**; under *Settings → Rules → Rulesets*, require `Static checks` and `Build & test images` before merging to `main` so Renovate's `platformAutomerge` only lands green updates; under *Settings → Code security*, enable **Secret scanning** and **Push protection**.

## Repository Layout

- [Containerfile](Containerfile) — Multi-stage Hummingbird + COSMIC `bootc` definition (`brew`, `common`, `base`, `work`, `akmods`, `steam-runtime-i686`, `gaming-base`, `gaming`, `akmods-nvidia`, `gaming-nvidia`).
- [.github/workflows/build.yml](.github/workflows/build.yml) — GitHub Actions single shared-cache workflow for `work`, `gaming`, and `gaming-nvidia` (static lint, sequential `podman` build + contract tests sharing local `base`/`gaming-base` layers, GHCR push, prerelease branch builds, and keyless OIDC/Cosign sign + verify).
- [renovate.json](renovate.json) — Mend Renovate config tracking digest-pinned base/helper images, OGC `akmods*` images, GitHub Actions, and `uupd`.
- [packages/](packages/) — Package manifests ([cosmic.toml](packages/cosmic.toml), [gaming.toml](packages/gaming.toml), [gaming-nvidia.toml](packages/gaming-nvidia.toml)) and build-only repo configs & GPG keys ([fedora-44.repo](packages/fedora-44.repo), [RPM-GPG-KEY-fedora-44-primary](packages/RPM-GPG-KEY-fedora-44-primary), [google-chrome.repo](packages/google-chrome.repo), [RPM-GPG-KEY-google-chrome](packages/RPM-GPG-KEY-google-chrome), [nvidia-container.repo](packages/nvidia-container.repo), [RPM-GPG-KEY-nvidia-container-toolkit](packages/RPM-GPG-KEY-nvidia-container-toolkit), [tailscale.repo](packages/tailscale.repo), [RPM-GPG-KEY-tailscale](packages/RPM-GPG-KEY-tailscale)).
- [system_files/](system_files/) — Layered overlays for [common/](system_files/common/), [work/](system_files/work/), [gaming/](system_files/gaming/), and [gaming-nvidia/](system_files/gaming-nvidia/).
- [scripts/](scripts/) — CI & static/contract checks ([check-static.sh](scripts/check-static.sh), [test-image-contract.sh](scripts/test-image-contract.sh), [ci-build-image.sh](scripts/ci-build-image.sh)), image assembly ([build-image.sh](scripts/build-image.sh), [install-packages.sh](scripts/install-packages.sh), [stage-base.sh](scripts/stage-base.sh), [install-ogc-kernel.sh](scripts/install-ogc-kernel.sh), [stage-steam-i686.sh](scripts/stage-steam-i686.sh), [install-nvidia.sh](scripts/install-nvidia.sh), [rebuild-initramfs.sh](scripts/rebuild-initramfs.sh), [configure-system.sh](scripts/configure-system.sh), [configure-branding.sh](scripts/configure-branding.sh), [clean-stage.sh](scripts/clean-stage.sh)), and VM / installer verification ([build-disk.sh](scripts/build-disk.sh), [boot-vm.sh](scripts/boot-vm.sh), [verify-vm.sh](scripts/verify-vm.sh), [verify-installer-e2e.sh](scripts/verify-installer-e2e.sh)).
- [iso/raw/](iso/raw/) — ADR-0001 live installer image ([iso/raw/Containerfile](iso/raw/Containerfile)), medium layout & shrink helpers ([iso/raw/medium.py](iso/raw/medium.py), [iso/raw/test_medium.py](iso/raw/test_medium.py)), and builders ([iso/raw/build-installer-image.sh](iso/raw/build-installer-image.sh), [iso/raw/build-raw-image.sh](iso/raw/build-raw-image.sh), [iso/raw/build-iso.sh](iso/raw/build-iso.sh)).
- [docs/hardware-validation.md](docs/hardware-validation.md) — Bare-metal AMD/Intel/NVIDIA Turing+ hardware validation checklist.
- [Justfile](Justfile) — Task shortcuts (`check`, `test-contract`, `build`, `build-debug`, `build-all`, `disk`, `boot-vm`, `verify-vm`, `build-installer-image`, `build-installer-raw`, `build-installer-debug`, `build-installer-iso`, `build-installer-iso-debug`, `iso`, `iso-from-registry`, `verify-installer`, `verify-installer-iso`).

## Local Build & Verification

All scripts run rootlessly with `podman`, `qemu-system-x86_64`, `/dev/kvm`, and `/usr/libexec/virtiofsd` (`iso/raw/build-iso.sh` also uses `xorriso` and `mksquashfs`). Only [scripts/build-disk.sh](scripts/build-disk.sh) supports an opt-in rootful `sudo podman` path via `ROOTFUL=1`.

```bash
# 0. Run fast static checks (bash -n, JSON/TOML, @sha256 pins, Renovate regex)
./scripts/check-static.sh

# 1. Build, lint, and contract-test any flavor directly (no separate kernel cache build needed)
./scripts/build-image.sh work
./scripts/test-image-contract.sh work localhost/gelatinous-work:dev
./scripts/build-image.sh gaming
./scripts/test-image-contract.sh gaming localhost/gelatinous-gaming:dev
./scripts/build-image.sh gaming-nvidia
./scripts/test-image-contract.sh gaming-nvidia localhost/gelatinous-gaming-nvidia:dev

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

# Optional staged update in a disposable snapshot. Use a distinct SSH-enabled
# build of the same flavor. Allow room for the OCI archive on the guest disk.
COMPOSEFS_BACKEND=1 DISK_SIZE=32G OUT_DIR=output/update ./scripts/build-disk.sh localhost/gelatinous-work:vm-test
UPDATE_IMAGE=localhost/gelatinous-work:vm-test-next ./scripts/verify-vm.sh --flavor work output/update/bootable.raw

# 5. Build and verify ADR-0001 live install media & Ventoy-compatible ISO (TPM2 + Secure Boot + cosmic-initial-setup)
./iso/raw/build-installer-image.sh work dev
./iso/raw/build-iso.sh localhost/gelatinous-work-installer:dev output/iso/gelatinous-work-installer.iso
./iso/raw/build-installer-image.sh work vm-test
VM_DEBUG=1 ./iso/raw/build-iso.sh localhost/gelatinous-work-installer:vm-test output/iso/gelatinous-work-installer-debug.iso
./scripts/verify-installer-e2e.sh --flavor work output/iso/gelatinous-work-installer-debug.iso
./scripts/verify-installer-e2e.sh --flavor work --iso-usb --live-only output/iso/gelatinous-work-installer-debug.iso
./scripts/verify-installer-e2e.sh --flavor work --unencrypted output/iso/gelatinous-work-installer-debug.iso
```

If `just` is installed, equivalent recipes are available (`just check`, `just test-contract <flavor>`, `just build <flavor>`, `just build-debug <flavor>`, `just build-all`, `just disk <ref>`, `just verify-vm <disk>`, `just boot-vm <disk>`, `just iso`, `just iso-from-registry`, `just build-installer-image`, `just build-installer-raw`, `just build-installer-debug`, `just build-installer-iso`, `just build-installer-iso-debug`, `just verify-installer`, `just verify-installer-iso`).
