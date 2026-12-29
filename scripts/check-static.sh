#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

grep -Fxq 'RequiresMountsFor=/tmp' system_files/common/usr/lib/systemd/system/bootc-finalize-staged.service.d/90-keep-tmp.conf

bash tests/backlight/apple.sh
python3 -B tests/backlight/test_via.py
if command -v udevadm >/dev/null && udevadm verify --help >/dev/null 2>&1; then
    udevadm verify system_files/common/usr/lib/udev/rules.d/*backlight.rules system_files/common/usr/lib/udev/rules.d/*cinema.rules
fi
shopt -s nullglob
scripts=(
    scripts/*.sh
    scripts/secure-boot/*.sh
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
    if head -1 "$script" | grep -q python3; then
        python3 -B -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$script"
    else
        bash -n "$script"
    fi
done
echo "Syntax checks passed for ${#scripts[@]} script(s)."

python3 -m py_compile scripts/secure-boot/*.py iso/raw/medium.py iso/raw/test_medium.py
python3 -m unittest discover -s iso/raw -p 'test_*.py'
echo "iso/raw/medium.py unit tests passed."

python3 - "${REPO_ROOT}" <<'PY'
import configparser
import hashlib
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
fedora_base_re = re.compile(r"^registry\.fedoraproject\.org/fedora-bootc:([0-9]+)@sha256:[a-f0-9]{64}$")
fedora_builder_re = re.compile(r"^registry\.fedoraproject\.org/fedora:([0-9]+)@sha256:[a-f0-9]{64}$")
akmods_re = re.compile(r"^ghcr\.io/ublue-os/akmods:ogc-([0-9]+)@sha256:[a-f0-9]{64}$")
akmods_nvidia_re = re.compile(r"^ghcr\.io/ublue-os/akmods-nvidia-open:ogc-([0-9]+)@sha256:[a-f0-9]{64}$")
nv_ver_re = re.compile(r"^ARG\s+NVIDIA_DRIVER_VERSION=([0-9]+\.[0-9]+(?:\.[0-9]+)?)$", re.MULTILINE)
nv_sha_re = re.compile(r"^ARG\s+NVIDIA_RUN_SHA256=([a-f0-9]{64})$", re.MULTILINE)

base_ver: str | None = None
builder_ver: str | None = None
akmods_ver: str | None = None
akmods_nvidia_ver: str | None = None

for cfile in (root / "Containerfile", root / "iso" / "raw" / "Containerfile"):
    text = cfile.read_text(encoding="utf-8")
    matches = arg_img_re.findall(text)
    if not matches:
        sys.exit(f"ERROR: no ARG *_IMAGE entries found in {cfile}")
    for name, val in matches:
        val = val.strip()
        if name == "SOURCE_IMAGE" and val.startswith("invalid.invalid/"):
            continue
        if not digest_re.search(val):
            sys.exit(f"ERROR: {cfile} ARG {name}='{val}' is not pinned by @sha256:<64-hex>")
    if cfile == root / "Containerfile":
        arg_map = {k: v.strip() for k, v in matches}
        base_val = arg_map.get("BASE_IMAGE", "")
        fm = fedora_base_re.fullmatch(base_val)
        if not fm:
            sys.exit(f"ERROR: {cfile} ARG BASE_IMAGE='{base_val}' must pin registry.fedoraproject.org/fedora-bootc:<N>@sha256:<64-hex>")
        base_ver = fm.group(1)
        ak_val = arg_map.get("AKMODS_IMAGE", "")
        am = akmods_re.fullmatch(ak_val)
        if not am:
            sys.exit(f"ERROR: {cfile} ARG AKMODS_IMAGE='{ak_val}' must pin ghcr.io/ublue-os/akmods:ogc-<N>@sha256:<64-hex>")
        akmods_ver = am.group(1)
        ak_nv_val = arg_map.get("AKMODS_NVIDIA_IMAGE", "")
        anm = akmods_nvidia_re.fullmatch(ak_nv_val)
        if not anm:
            sys.exit(f"ERROR: {cfile} ARG AKMODS_NVIDIA_IMAGE='{ak_nv_val}' must pin ghcr.io/ublue-os/akmods-nvidia-open:ogc-<N>@sha256:<64-hex>")
        akmods_nvidia_ver = anm.group(1)
        if not nv_ver_re.search(text):
            sys.exit(f"ERROR: {cfile} missing valid ARG NVIDIA_DRIVER_VERSION")
        if not nv_sha_re.search(text):
            sys.exit(f"ERROR: {cfile} missing valid 64-hex ARG NVIDIA_RUN_SHA256")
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

if len({base_ver, builder_ver, akmods_ver, akmods_nvidia_ver}) != 1:
    sys.exit(
        f"ERROR: Fedora version mismatch across BASE_IMAGE ({base_ver}), "
        f"BUILDER_IMAGE ({builder_ver}), AKMODS_IMAGE (ogc-{akmods_ver}), "
        f"and AKMODS_NVIDIA_IMAGE (ogc-{akmods_nvidia_ver})"
    )
print(f"Fedora version alignment passed (fedora-bootc:{base_ver}, fedora:{builder_ver}, ogc-{akmods_ver}).")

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

workflows_dir = root / ".github" / "workflows"
if not workflows_dir.is_dir():
    sys.exit(f"ERROR: missing {workflows_dir}")
workflow_files = sorted(list(workflows_dir.glob("*.yml")) + list(workflows_dir.glob("*.yaml")))
if not workflow_files:
    sys.exit(f"ERROR: no workflow YAML files found under {workflows_dir}")

action_sha_re = re.compile(r"@[a-f0-9]{40}$")
uses_re = re.compile(r"^\s*(?:-\s*)?uses:\s*(.+)$")
wf_img_re = re.compile(r"^\s*(?:image|[A-Z0-9_]*_IMAGE):\s*(.+)$")
wf_actions = []
wf_images = []

for wf_path in workflow_files:
    for lineno, raw_line in enumerate(wf_path.read_text(encoding="utf-8").splitlines(), start=1):
        cleaned = strip_yaml_comment(raw_line).rstrip()
        um = uses_re.match(cleaned)
        if um:
            ref = um.group(1).strip().strip("'\"")
            if ref.startswith("./"):
                continue
            if ref.startswith("docker://"):
                if not digest_re.search(ref):
                    sys.exit(f"ERROR: {wf_path}:{lineno} docker uses '{ref}' is not pinned by @sha256:<64-hex>")
            elif not action_sha_re.search(ref):
                sys.exit(f"ERROR: {wf_path}:{lineno} action '{ref}' is not pinned to a 40-hex commit SHA")
            wf_actions.append((wf_path.name, lineno, ref))
            continue

        im = wf_img_re.match(cleaned)
        if im:
            ref = im.group(1).strip().strip("'\"")
            if not digest_re.search(ref):
                sys.exit(f"ERROR: {wf_path}:{lineno} image '{ref}' is not pinned by @sha256:<64-hex>")
            wf_images.append((wf_path.name, lineno, ref))

if not wf_actions:
    sys.exit(f"ERROR: no pinned GitHub Actions found under {workflows_dir}")
if not wf_images:
    sys.exit(f"ERROR: no pinned workflow container images found under {workflows_dir}")
print(
    f"Digest pin checks passed for Containerfile, iso/raw/Containerfile, "
    f"{len(wf_actions)} workflow action(s), and {len(wf_images)} workflow image(s)."
)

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

docker_wf_mgr = next(
    (m for m in renovate.get("customManagers", []) if m.get("datasourceTemplate") == "docker"),
    None,
)
if docker_wf_mgr is None:
    sys.exit("ERROR: renovate.json missing customManagers entry for GitHub Actions workflow docker images")

build_wf_path = workflows_dir / "build.yml"
if not build_wf_path.is_file():
    sys.exit(f"ERROR: missing expected workflow {build_wf_path}")
build_wf_text = build_wf_path.read_text(encoding="utf-8")
podman_matched = False
for pattern in docker_wf_mgr.get("matchStrings", []):
    py_pattern = re.sub(r"\(\?<([A-Za-z_][A-Za-z0-9_]*)>", r"(?P<\1>", pattern)
    m = re.search(py_pattern, build_wf_text, re.MULTILINE)
    if m:
        dep = m.groupdict().get("depName", "")
        ver = m.groupdict().get("currentValue", "")
        dig = m.groupdict().get("currentDigest", "")
        if dep != "quay.io/podman/stable":
            sys.exit(f"ERROR: renovate workflow docker regex captured unexpected depName='{dep}'")
        if not ver:
            sys.exit("ERROR: renovate workflow docker regex captured empty currentValue")
        if not re.fullmatch(r"sha256:[a-f0-9]{64}", dig):
            sys.exit(f"ERROR: renovate workflow docker regex captured unexpected currentDigest='{dig}'")
        print(f"Renovate customManager smoke test passed for {dep}:{ver} ({dig[:19]}...).")
        podman_matched = True
        break

if not podman_matched:
    sys.exit("ERROR: renovate.json customManagers workflow docker regex did not match PODMAN_IMAGE in build.yml")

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

has_akmods_group = any(
    "dockerfile" in rule.get("matchManagers", [])
    and "Containerfile" in rule.get("matchFileNames", [])
    and "ghcr.io/ublue-os/akmods" in rule.get("matchPackageNames", [])
    and "ghcr.io/ublue-os/akmods-nvidia-open" in rule.get("matchPackageNames", [])
    and bool(rule.get("groupName"))
    and rule.get("pinDigests") is True
    for rule in package_rules
)
if not has_akmods_group:
    sys.exit("ERROR: renovate.json missing grouped rule for ghcr.io/ublue-os/akmods and ghcr.io/ublue-os/akmods-nvidia-open")
print("Renovate OGC akmods group rule check passed.")

mok_cert = root / "system_files" / "common" / "usr" / "share" / "ublue-os" / "etc" / "pki" / "akmods" / "certs" / "akmods-ublue.der"
if not mok_cert.is_file() or mok_cert.read_bytes()[:2] != b"\x30\x82":
    sys.exit(f"ERROR: missing or invalid DER X.509 certificate at {mok_cert}")
just_sys = root / "system_files" / "common" / "usr" / "share" / "ublue-os" / "just" / "20-system.just"
if "enroll-secure-boot-key:" not in just_sys.read_text(encoding="utf-8"):
    sys.exit(f"ERROR: {just_sys} missing enroll-secure-boot-key recipe")
print("Secure Boot MOK cert and ujust recipe check passed.")

wordlist_path = root / "iso" / "raw" / "data" / "eff_large_wordlist.txt"
expected_wordlist_sha = "addd35536511597a02fa0a9ff1e5284677b8883b83e986e43f15a3db996b903e"
if not wordlist_path.is_file():
    sys.exit(f"ERROR: missing EFF Diceware wordlist at {wordlist_path}")
wordlist_bytes = wordlist_path.read_bytes()
actual_sha = hashlib.sha256(wordlist_bytes).hexdigest()
if actual_sha != expected_wordlist_sha:
    sys.exit(f"ERROR: {wordlist_path} SHA-256 mismatch: expected {expected_wordlist_sha}, got {actual_sha}")
wl_words = [line.split()[1] for line in wordlist_bytes.decode("utf-8").splitlines() if line.strip()]
if len(wl_words) != 7776 or len(set(wl_words)) != 7776:
    sys.exit(f"ERROR: {wordlist_path} expected 7776 unique words, got {len(wl_words)} ({len(set(wl_words))} unique)")
print("EFF Large Wordlist integrity check passed (7776 unique words).")
PY

python3 - "${REPO_ROOT}/iso/raw/src/usr/libexec/gelatinous-live-iso" <<'PY'
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

script = sys.argv[1]
tmp = Path(tempfile.mkdtemp(prefix="gelatinous-backing-test-")).resolve()
try:
    dev = tmp / "dev"
    devices = tmp / "devices"
    blk = tmp / "sys_class_block"
    dev_blk = tmp / "sys_dev_block"
    for p in (dev / "mapper", dev / "disk" / "by-label", blk, dev_blk):
        p.mkdir(parents=True)

    for node in ("sda", "sda1", "nvme0n1", "nvme0n1p1", "sr0", "dm-0"):
        (dev / node).touch()

    (devices / "sda" / "sda1").mkdir(parents=True)
    (devices / "sda" / "sda1" / "partition").write_text("1\n", encoding="utf-8")
    (devices / "nvme0n1" / "nvme0n1p1").mkdir(parents=True)
    (devices / "nvme0n1" / "nvme0n1p1" / "partition").write_text("1\n", encoding="utf-8")
    (devices / "sr0").mkdir(parents=True)
    (devices / "dm-0" / "slaves").mkdir(parents=True)

    (blk / "sda").symlink_to(devices / "sda")
    (blk / "sda1").symlink_to(devices / "sda" / "sda1")
    (blk / "nvme0n1").symlink_to(devices / "nvme0n1")
    (blk / "nvme0n1p1").symlink_to(devices / "nvme0n1" / "nvme0n1p1")
    (blk / "sr0").symlink_to(devices / "sr0")
    (blk / "dm-0").symlink_to(devices / "dm-0")

    (dev / "mapper" / "ventoy").symlink_to(dev / "dm-0")
    label_link = dev / "disk" / "by-label" / "GLOS"

    env = os.environ.copy()
    env["SYSFS_BLOCK_ROOT"] = str(blk)
    env["SYSFS_DEV_BLOCK_ROOT"] = str(dev_blk)
    env["DEV_ROOT"] = str(dev)

    def set_slaves(*names):
        slaves_dir = devices / "dm-0" / "slaves"
        for child in slaves_dir.iterdir():
            child.unlink()
        for name in names:
            (slaves_dir / name).symlink_to(blk / name)

    def resolve(arg):
        out = subprocess.check_output(
            [script, "--resolve-backing-disks", str(arg)],
            env=env,
            text=True,
        )
        return [line.strip() for line in out.splitlines() if line.strip()]

    set_slaves("sda1")
    assert resolve(dev / "mapper" / "ventoy") == [str(dev / "sda")], "Ventoy dm-0 -> sda1 failed"

    set_slaves("sda")
    assert resolve(dev / "mapper" / "ventoy") == [str(dev / "sda")], "Ventoy dm-0 -> sda failed"

    set_slaves("nvme0n1p1")
    assert resolve(dev / "mapper" / "ventoy") == [str(dev / "nvme0n1")], "Ventoy dm-0 -> nvme0n1p1 failed"

    label_link.symlink_to(dev / "sda")
    assert resolve(label_link) == [str(dev / "sda")], "Direct dd whole-disk USB failed"

    label_link.unlink()
    label_link.symlink_to(dev / "sda1")
    assert resolve(label_link) == [str(dev / "sda")], "Direct dd partition USB failed"

    assert resolve(dev / "sr0") == [str(dev / "sr0")], "CD-ROM sr0 failed"
    print("gelatinous-live-iso backing-disk resolution tests passed (6 topologies).")
finally:
    shutil.rmtree(tmp, ignore_errors=True)
PY

python3 - "${REPO_ROOT}/scripts/configure-cosmic-tiling-exceptions.sh" <<'PY'
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

script = sys.argv[1]
ext_id = "nngceckbapebfimnlniiiahkandclblb"
expected_appid = rf"^(chrome|chromium|chromium-browser|brave|msedge|vivaldi|opera)-{ext_id}-.*$"
expected_rule = f'(appid: "{expected_appid}", titles: [".*"]),'
tmp = Path(tempfile.mkdtemp(prefix="gelatinous-tiling-test-")).resolve()
try:
    def run_case(name: str, initial: str, expect_ok: bool = True) -> str:
        f = tmp / f"{name}.ron"
        f.write_text(initial, encoding="utf-8")
        res = subprocess.run([script, str(f)], capture_output=True, text=True)
        if expect_ok and res.returncode != 0:
            sys.exit(f"ERROR: {name} failed unexpectedly: {res.stderr}")
        if not expect_ok and res.returncode == 0:
            sys.exit(f"ERROR: {name} unexpectedly succeeded")
        return f.read_text(encoding="utf-8")

    # 1. Trailing comma present (current cosmic-comp format).
    out = run_case(
        "with_comma",
        '[\n\t(appid: "com.system76.CosmicFilesDialog", titles: [".*"]),\n]\n',
    )
    assert out.count(ext_id) == 1 and expected_rule in out
    assert 'com.system76.CosmicFilesDialog' in out
    assert out.rstrip().endswith("]")

    # 2. Idempotency: running again leaves file unchanged.
    again = subprocess.run([script, str(tmp / "with_comma.ron")], capture_output=True, text=True)
    assert again.returncode == 0
    assert (tmp / "with_comma.ron").read_text(encoding="utf-8") == out

    # 3. Missing trailing comma on last entry (with trailing comment).
    out_nc = run_case(
        "no_comma",
        '[\n\t(appid: "foo", titles: [".*"]) // trailing comment\n]\n',
    )
    assert '(appid: "foo", titles: [".*"]), // trailing comment' in out_nc
    assert expected_rule in out_nc

    # 4. Empty list.
    out_empty = run_case("empty", "[]\n")
    assert expected_rule in out_empty and out_empty.rstrip().endswith("]")

    # 5. Malformed input fails loudly.
    run_case("malformed", '(\n\tappid: "foo",\n)\n', expect_ok=False)

    # 6. Verify the regex matches Chromium-family Bitwarden popouts and not unrelated apps.
    pat = re.compile(expected_appid)
    for appid in (
        f"chrome-{ext_id}-Default",
        f"chromium-{ext_id}-Profile_1",
        f"chromium-browser-{ext_id}-Default",
        f"brave-{ext_id}-Default",
        f"msedge-{ext_id}-Default",
        f"vivaldi-{ext_id}-Default",
        f"opera-{ext_id}-Default",
    ):
        assert pat.match(appid), f"expected regex to match {appid}"
    for non_match in (
        "google-chrome",
        "firefox",
        f"chrome-otherextensionid-Default",
        f"chrome-{ext_id}",
    ):
        assert not pat.match(non_match), f"expected regex NOT to match {non_match}"

    print("configure-cosmic-tiling-exceptions.sh tests passed (6 cases).")
finally:
    shutil.rmtree(tmp, ignore_errors=True)
PY

echo "All static checks passed."
