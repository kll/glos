#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "${REPO_ROOT}/Containerfile" "${REPO_ROOT}/Containerfile.kernel" <<'PY'
import re
import sys
from pathlib import Path

c_path, k_path = Path(sys.argv[1]), Path(sys.argv[2])
arg_re = re.compile(r"^ARG\s+([A-Z0-9_]+)=(.+)$", re.MULTILINE)

def load_args(path: Path) -> dict[str, str]:
    found = {}
    for name, val in arg_re.findall(path.read_text(encoding="utf-8")):
        found[name] = val.strip()
    return found

c_args = load_args(c_path)
k_args = load_args(k_path)

shared = (
    "BASE_IMAGE",
    "OGC_KERNEL_TAG",
    "OGC_KERNEL_COMMIT",
    "OGC_LOCALVERSION",
    "NVIDIA_DRIVER_VERSION",
    "NVIDIA_RUN_SHA256",
)
errors = []
for name in shared:
    cv = c_args.get(name)
    kv = k_args.get(name)
    if cv is None or kv is None:
        errors.append(f"missing ARG {name} (Containerfile={cv!r}, Containerfile.kernel={kv!r})")
    elif cv != kv:
        errors.append(f"ARG {name} drift: Containerfile='{cv}' vs Containerfile.kernel='{kv}'")

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    sys.exit(1)
PY
