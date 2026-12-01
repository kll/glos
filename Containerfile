ARG BASE_IMAGE=quay.io/hummingbird-community/os-minimal:latest@sha256:3e84d368f37007499dde9b48dc4d4adede7baff4ca145ce2e677b44b64a040e4
ARG BREW_IMAGE=ghcr.io/ublue-os/brew@sha256:5f432f48d8638406765feffbbb2f2f1e20c22a3e9e6d718605f40e67af18545c
ARG COMMON_IMAGE=ghcr.io/projectbluefin/common@sha256:4c968a7faf23eddf751da6e5e4b4cbe92d4053f908d35506dd1a8d309c43092e

FROM ${BREW_IMAGE} AS brew
FROM ${COMMON_IMAGE} AS common

FROM ${BASE_IMAGE}

# Layer 1: Install COSMIC + greetd + firmware + desktop plumbing from Hummingbird + build-only Fedora 44 repos.
# Fedora repo, GPG key, and RPM cache are mounted so none enter committed image layers.
RUN --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=packages/cosmic.toml,target=/tmp/cosmic.toml,ro \
    --mount=type=bind,source=scripts/install-packages.sh,target=/tmp/install-packages.sh,ro \
    --mount=type=cache,id=gelatinous-libdnf5,target=/var/cache/libdnf5,sharing=locked \
    /tmp/install-packages.sh /tmp/cosmic.toml

# Layer 2: Stage allowlisted Bluefin common helpers, verified uupd binary, and rebuild initramfs with btrfs + microcode.
# Runs before COPY system_files/ so edits to presets/units/ujust recipes never invalidate uupd download or dracut.
ARG UUPD_VERSION=v1.5.9
ARG UUPD_SHA256=b97b2cbf3475874ceb2f3175b2ceb842e49f7011e64419f4e9f8540f53d276a1
RUN --mount=type=bind,from=common,source=/system_files/shared,target=/tmp/common-shared,ro \
    --mount=type=bind,source=system_files/usr/lib/dracut/dracut.conf.d/50-gelatinous-btrfs.conf,target=/usr/lib/dracut/dracut.conf.d/50-gelatinous-btrfs.conf,ro \
    --mount=type=bind,source=scripts/stage-base.sh,target=/tmp/stage-base.sh,ro \
    /tmp/stage-base.sh

# Layer 3: Prebuilt Homebrew distribution (01-homebrew.preset is removed in Layer 5).
COPY --from=brew /system_files /

# Layer 4: Apply desktop presets, kargs override, locale, tmpfiles, Flathub remote, uupd units, ujust recipes, brew profile overrides, and dracut config.
COPY system_files/ /

# Only ENABLE_SSHD affects Layer 5; keep volatile provenance ARGs below Layer 5
# so VERSION/SHA_HEAD/IMAGE_CREATED changes never invalidate configure/lint cache.
ARG ENABLE_SSHD=0

# Layer 5: Configure services, validate EFI/SELinux invariants, clean residue, and gate on bootc lint.
RUN --mount=type=bind,source=scripts/configure-system.sh,target=/tmp/configure-system.sh,ro \
    --mount=type=bind,source=scripts/clean-stage.sh,target=/tmp/clean-stage.sh,ro \
    /tmp/configure-system.sh && \
    /tmp/clean-stage.sh

ARG VERSION=dev
ARG SHA_HEAD=unknown
ARG IMAGE_CREATED=unknown

LABEL org.opencontainers.image.title="Gelatinous OS (COSMIC)"
LABEL org.opencontainers.image.description="COSMIC desktop bootc image on Fedora Hummingbird"
LABEL org.opencontainers.image.source="https://gitlab.com/gelatinous/os"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${SHA_HEAD}"
LABEL org.opencontainers.image.created="${IMAGE_CREATED}"
