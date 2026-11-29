ARG BASE_IMAGE=quay.io/hummingbird-community/os-minimal:latest@sha256:dd49f1ee822ae315ffa4a67dd6eed4126ef8da244311e757bb4fd77aa31b619a

FROM ${BASE_IMAGE}

# Layer 1: Install COSMIC + greetd + desktop plumbing from Hummingbird + build-only Fedora 44 repos.
# Fedora repo, GPG key, and RPM cache are mounted so none enter committed image layers.
RUN --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=packages/cosmic.toml,target=/tmp/cosmic.toml,ro \
    --mount=type=bind,source=scripts/install-packages.sh,target=/tmp/install-packages.sh,ro \
    --mount=type=cache,id=gelatinous-libdnf5,target=/var/cache/libdnf5,sharing=locked \
    /tmp/install-packages.sh /tmp/cosmic.toml

# Layer 2: Apply minimal desktop presets, kargs override, locale, tmpfiles, and systemd drop-ins.
COPY system_files/ /

# Only ENABLE_SSHD affects Layer 3; keep volatile provenance ARGs below Layer 3
# so VERSION/SHA_HEAD/IMAGE_CREATED changes never invalidate configure/lint cache.
ARG ENABLE_SSHD=0

# Layer 3: Configure services, validate EFI/SELinux invariants, clean residue, and gate on bootc lint.
RUN --mount=type=bind,source=scripts/configure-system.sh,target=/tmp/configure-system.sh,ro \
    --mount=type=bind,source=scripts/clean-stage.sh,target=/tmp/clean-stage.sh,ro \
    ENABLE_SSHD="${ENABLE_SSHD}" /tmp/configure-system.sh && \
    /tmp/clean-stage.sh

ARG VERSION=dev
ARG SHA_HEAD=unknown
ARG IMAGE_CREATED=unknown

LABEL org.opencontainers.image.title="Gelatinous OS (COSMIC)"
LABEL org.opencontainers.image.description="Minimal COSMIC desktop bootc image on Fedora Hummingbird"
LABEL org.opencontainers.image.source="https://gitlab.com/gelatinous/os"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${SHA_HEAD}"
LABEL org.opencontainers.image.created="${IMAGE_CREATED}"
