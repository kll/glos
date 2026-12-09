#!/usr/bin/env bash
# Build oo7 Secret Service daemon, XDG Secret portal, PAM module, and CLI tools
# from pinned upstream sources against BASE_IMAGE (Hummingbird ABI).
set -euo pipefail

OUT_DIR="${1:-/out}"
OO7_REPO="${OO7_REPO:-https://github.com/linux-credentials/oo7.git}"
OO7_VERSION="${OO7_VERSION:-0.7.3}"
OO7_REF="${OO7_REF:-5cbd7a60afd8bd73063b98e553d908205cdc14a2}"

if [[ ! "${OO7_REF}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "ERROR: OO7_REF must be a 40-hex commit SHA (got '${OO7_REF}')" >&2
    exit 1
fi

dnf5 -y install --setopt=install_weak_deps=False --setopt=tsflags=nodocs \
    git cargo rust gcc gettext desktop-file-utils pam-devel

rm -rf /src "${OUT_DIR}"
git init -q /src
git -C /src fetch -q --depth 1 "${OO7_REPO}" "${OO7_REF}"
git -C /src checkout -q FETCH_HEAD
test "$(git -C /src rev-parse HEAD)" = "${OO7_REF}"

(
    cd /src
    # Default native_crypto uses pure RustCrypto so oo7 avoids C OpenSSL coupling;
    # OO7_DAEMON_LOGIN_PATH is embedded into pam_oo7.so at compile time.
    OO7_DAEMON_LOGIN_PATH=/usr/libexec/oo7-daemon-login \
        cargo build --release --locked \
            -p oo7-daemon -p oo7-portal -p oo7-pam -p oo7-cli -p git-credential-oo7
)

install -D -m 0755 /src/target/release/oo7-daemon "${OUT_DIR}/usr/libexec/oo7-daemon"
install -D -m 0755 /src/target/release/oo7-daemon-login "${OUT_DIR}/usr/libexec/oo7-daemon-login"
install -D -m 0755 /src/target/release/oo7-portal "${OUT_DIR}/usr/libexec/oo7-portal"
install -D -m 0755 /src/target/release/libpam_oo7.so "${OUT_DIR}/usr/lib64/security/pam_oo7.so"
install -D -m 0755 /src/target/release/oo7-cli "${OUT_DIR}/usr/bin/oo7-cli"
install -D -m 0755 /src/target/release/git-credential-oo7 "${OUT_DIR}/usr/bin/git-credential-oo7"

install -d \
    "${OUT_DIR}/usr/lib/systemd/user" \
    "${OUT_DIR}/usr/share/dbus-1/services" \
    "${OUT_DIR}/usr/share/applications" \
    "${OUT_DIR}/usr/share/xdg-desktop-portal/portals"

sed \
    -e 's|@dbus_known_name@|org.freedesktop.secrets|g' \
    -e 's|@libexecdir@|/usr/libexec|g' \
    -e 's|@binary@|oo7-daemon|g' \
    /src/server/data/oo7-daemon.service.in \
    > "${OUT_DIR}/usr/lib/systemd/user/oo7-daemon.service"
chmod 0644 "${OUT_DIR}/usr/lib/systemd/user/oo7-daemon.service"
ln -sfn oo7-daemon.service "${OUT_DIR}/usr/lib/systemd/user/dbus-org.freedesktop.secrets.service"

cat > "${OUT_DIR}/usr/share/dbus-1/services/org.freedesktop.secrets.service" <<'EOF'
[D-BUS Service]
Name=org.freedesktop.secrets
Exec=/bin/false
SystemdService=dbus-org.freedesktop.secrets.service
EOF
chmod 0644 "${OUT_DIR}/usr/share/dbus-1/services/org.freedesktop.secrets.service"

sed \
    -e 's|@libexecdir@|/usr/libexec|g' \
    -e 's|@bin_name@|oo7-portal|g' \
    /src/portal/data/oo7-portal.desktop.in \
    > "${OUT_DIR}/usr/share/applications/oo7-portal.desktop"
chmod 0644 "${OUT_DIR}/usr/share/applications/oo7-portal.desktop"
desktop-file-validate "${OUT_DIR}/usr/share/applications/oo7-portal.desktop"

sed \
    -e 's|@dbus_name@|org.freedesktop.impl.portal.desktop.oo7|g' \
    /src/portal/data/oo7-portal.portal.in \
    > "${OUT_DIR}/usr/share/xdg-desktop-portal/portals/oo7-portal.portal"
chmod 0644 "${OUT_DIR}/usr/share/xdg-desktop-portal/portals/oo7-portal.portal"

sed \
    -e 's|@dbus_name@|org.freedesktop.impl.portal.desktop.oo7|g' \
    -e 's|@libexecdir@|/usr/libexec|g' \
    -e 's|@bin_name@|oo7-portal|g' \
    /src/portal/data/oo7-portal.service.in \
    > "${OUT_DIR}/usr/lib/systemd/user/oo7-portal.service"
chmod 0644 "${OUT_DIR}/usr/lib/systemd/user/oo7-portal.service"
ln -sfn oo7-portal.service "${OUT_DIR}/usr/lib/systemd/user/dbus-org.freedesktop.impl.portal.desktop.oo7.service"

sed \
    -e 's|@dbus_name@|org.freedesktop.impl.portal.desktop.oo7|g' \
    /src/portal/data/org.freedesktop.impl.portal.desktop.oo7.service.in \
    > "${OUT_DIR}/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.oo7.service"
chmod 0644 "${OUT_DIR}/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.oo7.service"

shopt -s nullglob
for po in /src/server/po/*.po; do
    lang="$(basename "${po}" .po)"
    install -d "${OUT_DIR}/usr/share/locale/${lang}/LC_MESSAGES"
    msgfmt -o "${OUT_DIR}/usr/share/locale/${lang}/LC_MESSAGES/oo7-daemon.mo" "${po}"
done
shopt -u nullglob

if grep -rnE '@[A-Za-z0-9_]+@' "${OUT_DIR}/usr/lib/systemd" "${OUT_DIR}/usr/share"; then
    echo "ERROR: unexpanded template placeholder(s) found in staged oo7 files" >&2
    exit 1
fi

if ldd \
    "${OUT_DIR}/usr/libexec/oo7-daemon" \
    "${OUT_DIR}/usr/libexec/oo7-daemon-login" \
    "${OUT_DIR}/usr/libexec/oo7-portal" \
    "${OUT_DIR}/usr/lib64/security/pam_oo7.so" \
    "${OUT_DIR}/usr/bin/oo7-cli" \
    "${OUT_DIR}/usr/bin/git-credential-oo7" | grep -q 'not found'; then
    echo "ERROR: unresolved shared library in staged oo7 binaries" >&2
    exit 1
fi

install -d "${OUT_DIR}/usr/share/gelatinous/oo7"
printf '%s %s\n' "${OO7_VERSION}" "${OO7_REF}" > "${OUT_DIR}/usr/share/gelatinous/oo7/SOURCE_REF"
chmod 0644 "${OUT_DIR}/usr/share/gelatinous/oo7/SOURCE_REF"
echo "Staged oo7 ${OO7_VERSION} (${OO7_REF}) into ${OUT_DIR}."
