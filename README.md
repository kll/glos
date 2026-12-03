# Gelatinous OS

Custom **COSMIC** `bootc` OS images built on **Fedora Hummingbird** (`quay.io/hummingbird-community/os-minimal`), modeled on Project Bluefin's Utahraptor (`projectbluefin/utah`) and hosted on GitLab (`registry.gitlab.com/gelatinous/os`).

See [docs/design.md](docs/design.md) for architecture, target image flavors (`work`, `gaming`, `gaming-nvidia`), and rollout milestones.

## Current Status — Milestone 3A

Milestone 3A brings automated GitLab CI, pre-push container contract tests, keyless OIDC/Cosign signing, and Mend Renovate dependency automation online for the **`work`** flavor (`registry.gitlab.com/gelatinous/os/work`):

- **Published in CI (`work`):** Builds with `podman` on GitLab.com shared SaaS runners ([.gitlab-ci.yml](.gitlab-ci.yml)), passes `bootc container lint --fatal-warnings` and [scripts/test-image-contract.sh](scripts/test-image-contract.sh) (Hummingbird `.hum*` base preservation, signed Fedora kernel `7.3.6-200.fc44.x86_64`, zero out-of-tree kmods, hardening kargs/sysctl/modprobe configs, SELinux labels, `0555` `/usr/{bin,lib,lib64}`, and repo/pubkey hygiene), pushes `sha-<short>`, `YYYYMMDD`, and `latest` on `main`/scheduled pipelines (MR pipelines validate without pushing), and signs/verifies digests keylessly with GitLab CI OIDC + Sigstore (`cgr.dev/chainguard/cosign`).
- **Automated daily updates (`renovate.json`):** Configured for the Mend Renovate hosted app to keep `BASE_IMAGE` (synced across [Containerfile](Containerfile) and [Containerfile.kernel](Containerfile.kernel)), `BREW_IMAGE`, `COMMON_IMAGE`, and `UUPD_VERSION`/`UUPD_SHA256` current with `automerge: true` on green pipelines.
- **Deferred from CI (`gaming` / `gaming-nvidia`):** [Containerfile.kernel](Containerfile.kernel), `gaming`, and `gaming-nvidia` remain **local-only** for now (`just build-kernel-cache`, `just build gaming`, `just build gaming-nvidia`). CI builds for the gaming flavors will be enabled once upstream prebuilt OGC Fedora RPMs (`ghcr.io/opengamingcollective/kernel-packages-fedora`) include the btrfs `fs-verity` partial-folio fix (`dcf8811f63af`, expected in Linux `7.4+` / `7.4.1-ogc*` or an upstream `7.3.x` backport).
- **Milestone 3B (next):** ADR-0001 image-based live install media (`gnome-setup` + `systemd-sysinstall` + `cosmic-initial-setup` + TPM2-bound LUKS2) and physical AMD/Intel/NVIDIA hardware testing.

## Published Image & Verification

The CI-published `work` image is pushed to `registry.gitlab.com/gelatinous/os/work` (`:latest`, `:YYYYMMDD`, and `:sha-<short>`). Verify the signature on an immutable digest using Sigstore Cosign:

```bash
DIGEST="$(skopeo inspect --format '{{.Digest}}' docker://registry.gitlab.com/gelatinous/os/work:latest)"
cosign verify "registry.gitlab.com/gelatinous/os/work@${DIGEST}" \
  --certificate-oidc-issuer "https://gitlab.com" \
  --certificate-identity "https://gitlab.com/gelatinous/os//.gitlab-ci.yml@refs/heads/main"
```

## One-Time GitLab & Renovate Setup

1. **Daily pipeline schedule:** In GitLab UI (*Build → Pipeline schedules → New schedule*), schedule a daily pipeline on `main` (e.g., `0 7 * * *` UTC, after Renovate's `before 6am` UTC window) so `work:latest` rebuilds daily with current Fedora 44 RPMs.
2. **Mend Renovate app:** Enable `gelatinous/os` in the Mend Developer Platform (`developer.mend.io`) for GitLab.com, with merge permission on `main` for auto-merging green updates.
3. **Merge request check:** Under *Settings → Merge requests*, enable **Pipelines must succeed** so Renovate's `platformAutomerge` only merges after `lint-static`, SAST, Secret Detection, and `build-work` pass.
4. **Registry cleanup (optional):** Under *Settings → Packages and registries → Container registry*, enable a cleanup policy to expire old `sha-*` / dated tags while keeping `latest` and recent releases.

## Repository Layout

- [Containerfile](Containerfile) — Multi-stage Hummingbird + COSMIC `bootc` definition (`brew`, `common`, `base`, `work`, `kernel-cache`, `steam-runtime-i686`, `gaming-base`, `gaming`, `gaming-nvidia`).
- [Containerfile.kernel](Containerfile.kernel) — Builds OGC `v7.3.6-ogc2` + NVIDIA `620.73.04` open modules into `/gelatinous-cache` (`FROM scratch`) for local `gaming` / `gaming-nvidia` builds.
- [.gitlab-ci.yml](.gitlab-ci.yml) — GitLab CI pipeline for `work` (static lint, SAST, Secret Detection, `podman` build + contract tests, push, and keyless OIDC/Cosign sign + verify).
- [renovate.json](renovate.json) — Mend Renovate config tracking digest-pinned `work` base/helper images and `uupd` binary/SHA-256 with auto-merge.
- [packages/](packages/) — Package manifests ([cosmic.toml](packages/cosmic.toml), [gaming.toml](packages/gaming.toml), [gaming-nvidia.toml](packages/gaming-nvidia.toml)), build-only repo configs & GPG keys ([fedora-44.repo](packages/fedora-44.repo), [RPM-GPG-KEY-fedora-44-primary](packages/RPM-GPG-KEY-fedora-44-primary), [nvidia-container.repo](packages/nvidia-container.repo), [RPM-GPG-KEY-nvidia-container-toolkit](packages/RPM-GPG-KEY-nvidia-container-toolkit)), and [kernel-patches/](packages/kernel-patches/).
- [system_files/](system_files/) — Layered overlays for [common/](system_files/common/), [work/](system_files/work/), [gaming/](system_files/gaming/), and [gaming-nvidia/](system_files/gaming-nvidia/).
- [scripts/](scripts/) — CI & static/contract checks ([check-static.sh](scripts/check-static.sh), [check-pins.sh](scripts/check-pins.sh), [test-image-contract.sh](scripts/test-image-contract.sh), [ci-build-work.sh](scripts/ci-build-work.sh)), kernel cache ([kernel-cache-tag.sh](scripts/kernel-cache-tag.sh), [build-kernel-cache.sh](scripts/build-kernel-cache.sh), [build-ogc-kernel.sh](scripts/build-ogc-kernel.sh), [build-nvidia-modules.sh](scripts/build-nvidia-modules.sh)), image assembly ([build-image.sh](scripts/build-image.sh), [install-packages.sh](scripts/install-packages.sh), [stage-base.sh](scripts/stage-base.sh), [install-ogc-kernel.sh](scripts/install-ogc-kernel.sh), [stage-steam-i686.sh](scripts/stage-steam-i686.sh), [install-nvidia.sh](scripts/install-nvidia.sh), [rebuild-initramfs.sh](scripts/rebuild-initramfs.sh), [configure-system.sh](scripts/configure-system.sh), [clean-stage.sh](scripts/clean-stage.sh)), and VM testing ([build-disk.sh](scripts/build-disk.sh), [boot-vm.sh](scripts/boot-vm.sh), [verify-vm.sh](scripts/verify-vm.sh)).
- [Justfile](Justfile) — Task shortcuts (`check`, `test-contract`, `build-kernel-cache`, `build`, `build-debug`, `build-all`, `disk`, `boot-vm`, `verify-vm`).

## Local Build & Verification

All scripts run rootlessly with `podman`, `qemu-system-x86_64`, `/dev/kvm`, and `/usr/libexec/virtiofsd`. Only [scripts/build-disk.sh](scripts/build-disk.sh) supports an opt-in rootful `sudo podman` path via `ROOTFUL=1`.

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
```

If `just` is installed, equivalent recipes are available (`just check`, `just test-contract`, `just build-kernel-cache`, `just build <flavor>`, `just build-debug <flavor>`, `just build-all`, `just disk <ref>`, `just verify-vm <disk>`, `just boot-vm <disk>`).
