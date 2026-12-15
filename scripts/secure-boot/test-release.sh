#!/usr/bin/env bash
# Exercise the encrypted-key path in a scratch directory with no production inputs.
set -euo pipefail
signer=$(realpath "$(dirname "$0")/sign.py")
src=$(realpath "${1:?unsigned payload directory}")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir signing
if MOK_KEY= MOK_PASSWORD= python3 "$signer" release "$src" missing; then
    echo "Release signed without credentials" >&2
    exit 1
fi
export MOK_PASSWORD
MOK_PASSWORD=$(openssl rand -hex 32)
openssl req -new -x509 -newkey rsa:4096 -days 2 -subj '/CN=Gelatinous encrypted key test' \
    -addext 'extendedKeyUsage=codeSigning' -addext 'basicConstraints=critical,CA:FALSE' \
    -passout env:MOK_PASSWORD -keyout test.key -outform DER -out signing/gelatinous.der
MOK_KEY=$(cat test.key) python3 "$signer" release "$src" signed
cmp signing/gelatinous.der signed/gelatinous.der
