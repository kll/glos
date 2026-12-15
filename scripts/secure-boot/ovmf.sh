#!/usr/bin/env bash
# Only customize a disposable VM varstore, never host firmware.
set -euo pipefail
if [[ -z "${MOK_CERT:-}" ]]; then
    cp "$1" "$2"
else
    virt-fw-vars --input "$1" --output "$2" \
        --add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 "$MOK_CERT"
fi
