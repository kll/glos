ARG BASE_IMAGE=quay.io/hummingbird-community/os-minimal:latest@sha256:dd49f1ee822ae315ffa4a67dd6eed4126ef8da244311e757bb4fd77aa31b619a

FROM ${BASE_IMAGE}

# Layer 1: Install COSMIC + greetd + desktop plumbing from Hummingbird + build-only Fedora 44 repos.
# Fedora repo and GPG key are bind-mounted so they never enter a committed layer.
RUN --mount=type=bind,source=packages/fedora-44.repo,target=/etc/yum.repos.d/fedora-44.repo,ro \
    --mount=type=bind,source=packages/RPM-GPG-KEY-fedora-44-primary,target=/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-44-primary,ro \
    --mount=type=bind,source=packages/cosmic.toml,target=/tmp/cosmic.toml,ro \
    --mount=type=bind,source=scripts/install-packages.sh,target=/tmp/install-packages.sh,ro \
    /tmp/install-packages.sh /tmp/cosmic.toml

# Layer 2: Apply minimal desktop presets, locale, tmpfiles, and systemd drop-ins.
COPY system_files/ /

# Declare volatile / per-variant build args late so changing them reuses Layer 1 & 2 cache.
ARG ENABLE_SSHD=0
ARG VERSION=dev
ARG SHA_HEAD=unknown
ARG IMAGE_CREATED=unknown

# Layer 3: Configure services, validate EFI/SELinux invariants, clean residue, and gate on bootc lint.
RUN --mount=type=bind,source=scripts,target=/tmp/scripts,ro \
    ENABLE_SSHD="${ENABLE_SSHD}" /tmp/scripts/configure-system.sh && \
    /tmp/scripts/clean-stage.sh

LABEL org.opencontainers.image.title="Gelatinous OS (COSMIC)"
LABEL org.opencontainers.image.description="Minimal COSMIC desktop bootc image on Fedora Hummingbird"
LABEL org.opencontainers.image.source="https://gitlab.com/gelatinous/os"
LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${SHA_HEAD}"
LABEL org.opencontainers.image.created="${IMAGE_CREATED}"
LABEL containers.bootc=1

CMD ["/sbin/init"]
