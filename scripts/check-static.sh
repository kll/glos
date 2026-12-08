#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

shopt -s nullglob
scripts=(
    scripts/*.sh
    iso/raw/*.sh
    iso/raw/src/usr/libexec/*
    system_files/common/usr/libexec/*
)
shopt -u nullglob
if [[ ${#scripts[@]} -eq 0 ]]; then
    echo "ERROR: no shell scripts found under scripts/" >&2
    exit 1
fi

for script in "${scripts[@]}"; do
    bash -n "${script}"
done
echo "bash -n passed for ${#scripts[@]} script(s)."

./scripts/check-pins.sh
echo "Containerfile/Containerfile.kernel pin sync passed."

python3 -m py_compile iso/raw/medium.py iso/raw/test_medium.py
python3 -m unittest discover -s iso/raw -p 'test_*.py'
echo "iso/raw/medium.py unit tests passed."

python3 - "${REPO_ROOT}" <<'PY'
import configparser
import json
import re
import sys
import tomllib
from pathlib import Path

root = Path(sys.argv[1])

json_files = [
    root / "renovate.json",
    root / "system_files" / "common" / "etc" / "uupd" / "config.json",
]
for jf in json_files:
    if not jf.is_file():
        sys.exit(f"ERROR: missing expected JSON file {jf}")
    with jf.open("r", encoding="utf-8") as f:
        json.load(f)
print(f"JSON validation passed for {len(json_files)} file(s).")

toml_files = sorted(list((root / "packages").glob("*.toml")) + list((root / "system_files").glob("*/usr/lib/bootc/kargs.d/*.toml")))
if not toml_files:
    sys.exit("ERROR: no TOML files found under packages/ or system_files/*/usr/lib/bootc/kargs.d/")
for tf in toml_files:
    with tf.open("rb") as f:
        tomllib.load(f)
print(f"TOML validation passed for {len(toml_files)} file(s).")

pages_conf = root / "iso" / "raw" / "src" / "usr" / "share" / "gelatinous" / "gnome-setup" / "pages.conf"
if not pages_conf.is_file():
    sys.exit(f"ERROR: missing expected INI file {pages_conf}")
cp = configparser.ConfigParser(interpolation=None)
cp.read(pages_conf, encoding="utf-8")
if not cp.get("modes", "live-initial-setup", fallback=""):
    sys.exit(f"ERROR: {pages_conf} missing [modes].live-initial-setup")
if not cp.get("page:installer", "post-install-unit", fallback=""):
    sys.exit(f"ERROR: {pages_conf} missing [page:installer].post-install-unit")
print("INI validation passed for gnome-setup pages.conf.")

digest_re = re.compile(r"@sha256:[a-f0-9]{64}$")
arg_img_re = re.compile(r"^ARG\s+([A-Z0-9_]*_IMAGE)=(.+)$", re.MULTILINE)
commit_re = re.compile(r"^[0-9a-f]{40}$")
arg_ref_re = re.compile(r"^ARG\s+(SYSTEMD_REF|GS_REF|BP_REF)=(.+)$", re.MULTILINE)
oo7_ref_re = re.compile(r"^ARG\s+OO7_REF=(.+)$", re.MULTILINE)
fedora_builder_re = re.compile(r"^registry\.fedoraproject\.org/fedora:([0-9]+)@sha256:[a-f0-9]{64}$")
fedora_repo_re = re.compile(r"packages/fedora-([0-9]+)\.repo")

fedora_repo_versions: set[str] = set()
builder_ver: str | None = None

for cfile in (root / "Containerfile", root / "Containerfile.kernel", root / "iso" / "raw" / "Containerfile"):
    text = cfile.read_text(encoding="utf-8")
    matches = arg_img_re.findall(text)
    if not matches:
        sys.exit(f"ERROR: no ARG *_IMAGE entries found in {cfile}")
    for name, val in matches:
        val = val.strip()
        if name in ("KERNEL_CACHE_IMAGE", "SOURCE_IMAGE") and val.startswith("invalid.invalid/"):
            continue
        if not digest_re.search(val):
            sys.exit(f"ERROR: {cfile} ARG {name}='{val}' is not pinned by @sha256:<64-hex>")
    if cfile == root / "Containerfile":
        oo7_match = oo7_ref_re.search(text)
        oo7_val = oo7_match.group(1).strip() if oo7_match else ""
        if not commit_re.fullmatch(oo7_val):
            sys.exit(f"ERROR: {cfile} ARG OO7_REF='{oo7_val}' is not pinned to a 40-hex commit SHA")
    if cfile in (root / "Containerfile", root / "iso" / "raw" / "Containerfile"):
        repo_vers = set(fedora_repo_re.findall(text))
        if not repo_vers:
            sys.exit(f"ERROR: no packages/fedora-<N>.repo reference found in {cfile}")
        fedora_repo_versions.update(repo_vers)
    if cfile == root / "iso" / "raw" / "Containerfile":
        builder_val = dict(matches).get("BUILDER_IMAGE", "").strip()
        bm = fedora_builder_re.fullmatch(builder_val)
        if not bm:
            sys.exit(f"ERROR: {cfile} ARG BUILDER_IMAGE='{builder_val}' must pin registry.fedoraproject.org/fedora:<N>@sha256:<64-hex>")
        builder_ver = bm.group(1)
        ref_matches = dict(arg_ref_re.findall(text))
        for ref_name in ("SYSTEMD_REF", "GS_REF", "BP_REF"):
            ref_val = ref_matches.get(ref_name, "").strip()
            if not commit_re.fullmatch(ref_val):
                sys.exit(f"ERROR: {cfile} ARG {ref_name}='{ref_val}' is not pinned to a 40-hex commit SHA")

if len(fedora_repo_versions) != 1 or builder_ver not in fedora_repo_versions:
    sys.exit(
        f"ERROR: iso/raw/Containerfile BUILDER_IMAGE Fedora version ({builder_ver}) "
        f"does not match mounted repo versions ({sorted(fedora_repo_versions)})"
    )
print(f"Installer builder Fedora version check passed (fedora:{builder_ver} matches packages/fedora-{builder_ver}.repo).")

def strip_yaml_comment(line: str) -> str:
    in_single = False
    in_double = False
    for idx, ch in enumerate(line):
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            if idx == 0 or line[idx - 1].isspace():
                return line[:idx]
    return line

ci_path = root / ".gitlab-ci.yml"
if not ci_path.is_file():
    sys.exit(f"ERROR: missing {ci_path}")
ci_lines = ci_path.read_text(encoding="utf-8").splitlines()
ci_images = []
i = 0
while i < len(ci_lines):
    cleaned = strip_yaml_comment(ci_lines[i]).rstrip()
    m = re.match(r"^(\s*)image:\s*(.*)$", cleaned)
    if m:
        indent = len(m.group(1))
        val = m.group(2).strip().strip("'\"")
        if val:
            ci_images.append((i + 1, val))
        else:
            found_name = False
            j = i + 1
            while j < len(ci_lines):
                sub = strip_yaml_comment(ci_lines[j]).rstrip()
                if not sub.strip():
                    j += 1
                    continue
                sub_indent = len(sub) - len(sub.lstrip(" "))
                if sub_indent <= indent:
                    break
                nm = re.match(r"^\s*name:\s*(.+)$", sub)
                if nm:
                    ci_images.append((j + 1, nm.group(1).strip().strip("'\"")))
                    found_name = True
                    break
                j += 1
            if not found_name:
                sys.exit(f"ERROR: .gitlab-ci.yml:{i + 1} image block missing 'name:'")
    i += 1

if not ci_images:
    sys.exit("ERROR: no pinned job images found in .gitlab-ci.yml")
for lineno, ref in ci_images:
    if not digest_re.search(ref):
        sys.exit(f"ERROR: .gitlab-ci.yml:{lineno} image '{ref}' is not pinned by @sha256:<64-hex>")
print(f"Digest pin checks passed for Containerfile, Containerfile.kernel, and {len(ci_images)} CI image(s).")

renovate = json.loads((root / "renovate.json").read_text(encoding="utf-8"))
uupd_mgr = next(
    (m for m in renovate.get("customManagers", []) if m.get("depNameTemplate") == "ublue-os/uupd"),
    None,
)
if uupd_mgr is None:
    sys.exit("ERROR: renovate.json missing customManagers entry for ublue-os/uupd")

cf_text = (root / "Containerfile").read_text(encoding="utf-8")
uupd_matched = False
for pattern in uupd_mgr.get("matchStrings", []):
    py_pattern = re.sub(r"\(\?<([A-Za-z_][A-Za-z0-9_]*)>", r"(?P<\1>", pattern)
    m = re.search(py_pattern, cf_text, re.MULTILINE)
    if m:
        ver = m.groupdict().get("currentValue", "")
        dig = m.groupdict().get("currentDigest", "")
        if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", ver):
            sys.exit(f"ERROR: renovate uupd regex captured unexpected currentValue='{ver}'")
        if not re.fullmatch(r"[a-f0-9]{64}", dig):
            sys.exit(f"ERROR: renovate uupd regex captured unexpected currentDigest='{dig}'")
        print(f"Renovate customManager smoke test passed for ublue-os/uupd ({ver}, sha256:{dig[:12]}...).")
        uupd_matched = True
        break

if not uupd_matched:
    sys.exit("ERROR: renovate.json customManagers regex did not match Containerfile UUPD_VERSION/UUPD_SHA256")

package_rules = renovate.get("packageRules", [])
for idx, rule in enumerate(package_rules):
    if "allowedVersions" in rule and "matchUpdateTypes" in rule:
        sys.exit(f"ERROR: renovate.json packageRules[{idx}] cannot combine allowedVersions and matchUpdateTypes")

has_fedora_builder_guard = any(
    "dockerfile" in rule.get("matchManagers", [])
    and "iso/raw/Containerfile" in rule.get("matchFileNames", [])
    and "registry.fedoraproject.org/fedora" in rule.get("matchPackageNames", [])
    and "major" in rule.get("matchUpdateTypes", [])
    and rule.get("enabled") is False
    for rule in package_rules
)
if not has_fedora_builder_guard:
    sys.exit("ERROR: renovate.json missing disabled major-update guard for iso/raw/Containerfile registry.fedoraproject.org/fedora")
print("Renovate Fedora builder major-bump guard check passed.")
PY

echo "All static checks passed."
