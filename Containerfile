ARG BASE_IMAGE=quay.io/hummingbird-community/os-minimal:latest@sha256:d173956366d4ad87b3ff5971a39bf25a2a08a936434cd04cdd36ad4bb8b48670
ARG BREW_IMAGE=ghcr.io/ublue-os/brew:latest@sha256:f125ff47eccf26582d808605a6ec432e9c26fd1a98f1f45658fcd29e683abd4b
ARG COMMON_IMAGE=ghcr.io/projectbluefin/common:latest@sha256:09f700aa900a84160e60feb346d8a9d9ec9743378b32f7309807388108ce2f2b
ARG AKMODS_IMAGE=ghcr.io/ublue-os/akmods:ogc-44@sha256:de891d0bd1c3cc1dc339c8909ee0ec9e578ab7d892d1350bf7405458611e9298
ARG AKMODS_NVIDIA_IMAGE=ghcr.io/ublue-os/akmods-nvidia-open:ogc-44@sha256:82cd466841bc5e50164f82fabd3e86214cda234d83fe54a665a87eab0475fac7

FROM ${BREW_IMAGE} AS brew
FROM ${COMMON_IMAGE} AS common

# Build oo7 Secret Service daemon, XDG Secret portal, PAM login helper, and CLI
# against BASE_IMAGE (Fedora 44 only ships oo7-cli 0.4.3; daemon/portal/PAM landed in F45).
FROM ${BASE_IMAGE} AS oo7-builder
ARG OO7_REPO=https://github.com/linux-credentials/oo7.git
ARG OO7_VERSION=0.7.3
ARG OO7_REF=5cbd7a60afd8bd73063b98e553d908205cdc14a2
RUN --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=scripts/build-oo7.sh,target=/tmp/build-oo7.sh,ro \
    --mount=type=cache,id=gelatinous-libdnf5,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=cache,id=gelatinous-cargo,target=/root/.cargo/registry,sharing=locked \
    /tmp/build-oo7.sh /out

FROM ${BASE_IMAGE} AS base

# Layer 1: Install common COSMIC + greetd + firmware + desktop plumbing from Hummingbird + build-only Fedora 44 repos.
# Fedora repo, GPG key, and RPM cache are mounted so none enter committed image layers.
RUN --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=packages/google-chrome.repo,target=/etc/yum.repos.d/google-chrome.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-google-chrome,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-google-chrome,ro \
    --mount=type=bind,source=packages/tailscale.repo,target=/etc/yum.repos.d/tailscale.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-tailscale,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-tailscale,ro \
    --mount=type=bind,source=packages/cosmic.toml,target=/tmp/cosmic.toml,ro \
    --mount=type=bind,source=scripts/install-packages.sh,target=/tmp/install-packages.sh,ro \
    --mount=type=cache,id=gelatinous-libdnf5,target=/var/cache/libdnf5,sharing=locked \
    /tmp/install-packages.sh /tmp/cosmic.toml

# Layer 2: Stage allowlisted Bluefin common helpers and verified uupd binary.
# Updated atomically as a pair by renovate.json (github-release-attachments); keep adjacent.
ARG UUPD_VERSION=v1.5.10
ARG UUPD_SHA256=40478a7d2fef3048981f90cc7b4617c681340b1cf390e7c74e86c44015393c27
RUN --mount=type=bind,from=common,source=/system_files/shared,target=/tmp/common-shared,ro \
    --mount=type=bind,source=scripts/stage-base.sh,target=/tmp/stage-base.sh,ro \
    /tmp/stage-base.sh

# Layer 3: Prebuilt Homebrew distribution (01-homebrew.preset is removed in configure-system.sh) and oo7 Secret Service stack.
COPY --from=brew /system_files /
COPY --from=oo7-builder /out/usr/ /usr/

# Layer 4: Apply shared desktop presets, kargs override, locale, tmpfiles, Flathub remote, uupd units, ujust recipes, brew profile overrides, and dracut config.
COPY system_files/common/ /

# Append image-wide COSMIC floating-window exceptions (e.g. Bitwarden extension popout)
# to cosmic-comp's shipped tiling_exception_defaults so updates preserve upstream defaults
# and users can still override rules via tiling_exception_custom.
RUN --mount=type=bind,source=scripts/configure-cosmic-tiling-exceptions.sh,target=/tmp/configure-cosmic-tiling-exceptions.sh,ro \
    /tmp/configure-cosmic-tiling-exceptions.sh

# ------------------------------------------------------------------------------
# Flavor 1: work (signed Hummingbird/Fedora kernel + Secure Boot + hardening)
# Kept ahead of gaming/akmods stages so `podman build --target work` never pulls gaming images.
# ------------------------------------------------------------------------------
FROM base AS work

COPY system_files/work/ /

ARG ENABLE_SSHD=0
ARG MOK_PAYLOAD=""
RUN --mount=type=bind,source=scripts/configure-branding.sh,target=/tmp/configure-branding.sh,ro \
    --mount=type=bind,source=signing,target=/tmp/signing,ro \
    --mount=type=bind,source=scripts/secure-boot/install.sh,target=/tmp/apply-signatures,ro \
    --mount=type=bind,source=scripts/rebuild-initramfs.sh,target=/tmp/rebuild-initramfs.sh,ro \
    --mount=type=bind,source=scripts/configure-system.sh,target=/tmp/configure-system.sh,ro \
    --mount=type=bind,source=scripts/clean-stage.sh,target=/tmp/clean-stage.sh,ro \
    /tmp/apply-signatures work && \
    /tmp/configure-branding.sh --static work && \
    /tmp/rebuild-initramfs.sh && \
    /tmp/configure-system.sh work && \
    /tmp/clean-stage.sh

ARG VERSION=dev
ARG SHA_HEAD=unknown
ARG IMAGE_CREATED=unknown

RUN --mount=type=bind,source=scripts/configure-branding.sh,target=/tmp/configure-branding.sh,ro \
    /tmp/configure-branding.sh work && \
    bootc container lint --fatal-warnings

LABEL org.opencontainers.image.title="Gelatinous OS (COSMIC Work)"
LABEL org.opencontainers.image.description="Hardened COSMIC desktop bootc image on Fedora Hummingbird"
LABEL org.opencontainers.image.source="https://github.com/kll/glos"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${SHA_HEAD}"
LABEL org.opencontainers.image.created="${IMAGE_CREATED}"
LABEL io.gelatinous.flavor="work"
LABEL containers.bootc=1

# ------------------------------------------------------------------------------
# Gaming support stages (consumed only by gaming and gaming-nvidia targets)
# ------------------------------------------------------------------------------
FROM ${AKMODS_IMAGE} AS akmods

FROM ${BASE_IMAGE} AS steam-runtime-i686
ARG STEAM_DEB_VERSION=1.0.0.87
ARG STEAM_DEB_SHA256=765aba9a0ed339a50226ceb614fcc9879a991ba184098bc8de920efb12c714a4
RUN --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=packages/gaming.toml,target=/tmp/gaming.toml,ro \
    --mount=type=bind,source=scripts/stage-steam-i686.sh,target=/tmp/stage-steam-i686.sh,ro \
    --mount=type=cache,id=gelatinous-libdnf5,target=/var/cache/libdnf5,sharing=locked \
    /tmp/stage-steam-i686.sh /tmp/gaming.toml /out

FROM base AS gaming-base

# Swap Fedora/Hummingbird kernel for prebuilt OGC kernel RPMs from ublue-os/akmods.
RUN --mount=type=bind,from=akmods,source=/kernel-rpms,target=/tmp/kernel-rpms,ro \
    --mount=type=bind,source=scripts/install-ogc-kernel.sh,target=/tmp/install-ogc-kernel.sh,ro \
    /tmp/install-ogc-kernel.sh

# Install x86_64 gaming tools and controller rules from Fedora 44.
RUN --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=packages/gaming.toml,target=/tmp/gaming.toml,ro \
    --mount=type=bind,source=scripts/install-packages.sh,target=/tmp/install-packages.sh,ro \
    --mount=type=cache,id=gelatinous-libdnf5,target=/var/cache/libdnf5,sharing=locked \
    /tmp/install-packages.sh /tmp/gaming.toml gaming

# Overlay isolated Steam launcher and private 32-bit runtime slice outside host rpmdb.
COPY --from=steam-runtime-i686 /out/ /
COPY system_files/gaming/ /

# ------------------------------------------------------------------------------
# Flavor 2: gaming (OGC kernel + isolated native Steam + gamescope/gamemode/mangohud)
# ------------------------------------------------------------------------------
FROM gaming-base AS gaming

ARG ENABLE_SSHD=0
ARG MOK_PAYLOAD=""
RUN --mount=type=bind,source=scripts/configure-branding.sh,target=/tmp/configure-branding.sh,ro \
    --mount=type=bind,source=signing,target=/tmp/signing,ro \
    --mount=type=bind,source=scripts/secure-boot/install.sh,target=/tmp/apply-signatures,ro \
    --mount=type=bind,source=scripts/rebuild-initramfs.sh,target=/tmp/rebuild-initramfs.sh,ro \
    --mount=type=bind,source=scripts/configure-system.sh,target=/tmp/configure-system.sh,ro \
    --mount=type=bind,source=scripts/clean-stage.sh,target=/tmp/clean-stage.sh,ro \
    /tmp/apply-signatures gaming && \
    /tmp/configure-branding.sh --static gaming && \
    /tmp/rebuild-initramfs.sh && \
    /tmp/configure-system.sh gaming && \
    /tmp/clean-stage.sh

ARG VERSION=dev
ARG SHA_HEAD=unknown
ARG IMAGE_CREATED=unknown

RUN --mount=type=bind,source=scripts/configure-branding.sh,target=/tmp/configure-branding.sh,ro \
    /tmp/configure-branding.sh gaming && \
    bootc container lint --fatal-warnings

LABEL org.opencontainers.image.title="Gelatinous OS (COSMIC Gaming)"
LABEL org.opencontainers.image.description="COSMIC gaming bootc image with OGC kernel and isolated native Steam"
LABEL org.opencontainers.image.source="https://github.com/kll/glos"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${SHA_HEAD}"
LABEL org.opencontainers.image.created="${IMAGE_CREATED}"
LABEL io.gelatinous.flavor="gaming"
LABEL containers.bootc=1

# ------------------------------------------------------------------------------
# Flavor 3: gaming-nvidia (gaming + NVIDIA open modules, userspace, VA-API, container toolkit)
# ------------------------------------------------------------------------------
FROM ${AKMODS_NVIDIA_IMAGE} AS akmods-nvidia
# Empty fallback stage overridden in CI via `--build-context nvidia-cache=<dir>` when actions/cache provides the .run installer.
FROM scratch AS nvidia-cache

FROM gaming-base AS gaming-nvidia

ARG NVIDIA_DRIVER_VERSION=620.85.02
ARG NVIDIA_RUN_SHA256=7e4d8a1e690ca3d4b9bd5650d19450b864ef970eb4d0a8b3a74dfcb84395e534
RUN --mount=type=bind,from=akmods-nvidia,source=/rpms/kmods,target=/tmp/akmods-kmods,ro \
    --mount=type=bind,from=nvidia-cache,source=/,target=/tmp/nvidia-cache,ro \
    --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=packages/nvidia-container.repo,target=/etc/yum.repos.d/nvidia-container.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-nvidia-container-toolkit,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-nvidia-container-toolkit,ro \
    --mount=type=bind,source=packages/gaming-nvidia.toml,target=/tmp/gaming-nvidia.toml,ro \
    --mount=type=bind,source=scripts/install-nvidia.sh,target=/tmp/install-nvidia.sh,ro \
    --mount=type=cache,id=gelatinous-libdnf5,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=cache,id=gelatinous-nvidia-run,target=/var/cache/gelatinous-nvidia,sharing=locked \
    /tmp/install-nvidia.sh /tmp/gaming-nvidia.toml

COPY system_files/gaming-nvidia/ /

ARG ENABLE_SSHD=0
ARG MOK_PAYLOAD=""
RUN --mount=type=bind,source=scripts/configure-branding.sh,target=/tmp/configure-branding.sh,ro \
    --mount=type=bind,source=signing,target=/tmp/signing,ro \
    --mount=type=bind,source=scripts/secure-boot/install.sh,target=/tmp/apply-signatures,ro \
    --mount=type=bind,source=scripts/rebuild-initramfs.sh,target=/tmp/rebuild-initramfs.sh,ro \
    --mount=type=bind,source=scripts/configure-system.sh,target=/tmp/configure-system.sh,ro \
    --mount=type=bind,source=scripts/clean-stage.sh,target=/tmp/clean-stage.sh,ro \
    /tmp/apply-signatures gaming-nvidia && \
    /tmp/configure-branding.sh --static gaming-nvidia && \
    /tmp/rebuild-initramfs.sh && \
    /tmp/configure-system.sh gaming-nvidia && \
    /tmp/clean-stage.sh

ARG VERSION=dev
ARG SHA_HEAD=unknown
ARG IMAGE_CREATED=unknown

RUN --mount=type=bind,source=scripts/configure-branding.sh,target=/tmp/configure-branding.sh,ro \
    /tmp/configure-branding.sh gaming-nvidia && \
    bootc container lint --fatal-warnings

LABEL org.opencontainers.image.title="Gelatinous OS (COSMIC Gaming NVIDIA)"
LABEL org.opencontainers.image.description="COSMIC gaming bootc image with OGC kernel, Steam, and NVIDIA open drivers"
LABEL org.opencontainers.image.source="https://github.com/kll/glos"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${SHA_HEAD}"
LABEL org.opencontainers.image.created="${IMAGE_CREATED}"
LABEL io.gelatinous.flavor="gaming-nvidia"
LABEL containers.bootc=1
