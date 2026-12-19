#!/usr/bin/env bash
set -euo pipefail

# Append image-wide COSMIC floating-window exceptions to cosmic-comp's shipped
# tiling_exception_defaults so they apply to all users (new and existing)
# without freezing upstream rules or blocking user overrides via
# ~/.config/cosmic/com.system76.CosmicSettings.WindowRules/v1/tiling_exception_custom.
defaults_file="${1:-/usr/share/cosmic/com.system76.CosmicSettings.WindowRules/v1/tiling_exception_defaults}"

if [[ ! -f "${defaults_file}" ]]; then
    echo "ERROR: expected COSMIC tiling defaults file not found: ${defaults_file}" >&2
    exit 1
fi

python3 - "${defaults_file}" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

# Bitwarden Chrome Web Store extension ID across Chromium-family browsers and profiles.
extension_id = "nngceckbapebfimnlniiiahkandclblb"
appid_re = rf"^(chrome|chromium|chromium-browser|brave|msedge|vivaldi|opera)-{extension_id}-.*$"
rule = (
    "\t// Float the Bitwarden browser extension popout window across Chromium-family browsers and profiles.\n"
    f'\t(appid: "{appid_re}", titles: [".*"]),\n'
)

if extension_id in text:
    sys.exit(0)

stripped = text.rstrip()
if not stripped.endswith("]"):
    sys.exit(f"ERROR: unexpected format in {path}: expected file to end with ']'")
if not stripped.lstrip().startswith("["):
    sys.exit(f"ERROR: unexpected format in {path}: expected file to start with '['")

def last_code_offset(s: str) -> int | None:
    """Return index of last non-whitespace, non-comment character in s."""
    lines = s.splitlines(keepends=True)
    offset = len(s)
    for line in reversed(lines):
        offset -= len(line)
        body = line.rstrip("\r\n")
        in_str = False
        escaped = False
        code_end = len(body)
        for i, ch in enumerate(body):
            if escaped:
                escaped = False
                continue
            if in_str:
                if ch == "\\":
                    escaped = True
                elif ch == '"':
                    in_str = False
                continue
            if ch == '"':
                in_str = True
            elif ch == "/" and i + 1 < len(body) and body[i + 1] == "/":
                code_end = i
                break
        trimmed = body[:code_end].rstrip()
        if trimmed:
            return offset + len(trimmed) - 1
    return None

before_close = stripped[:-1]
last_idx = last_code_offset(before_close)
if last_idx is not None and before_close[last_idx] not in (",", "["):
    before_close = before_close[: last_idx + 1] + "," + before_close[last_idx + 1 :]

if not before_close.endswith("\n"):
    before_close += "\n"

path.write_text(f"{before_close}{rule}]\n", encoding="utf-8")
PY
