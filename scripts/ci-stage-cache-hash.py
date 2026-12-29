#!/usr/bin/env python3
"""Compute deterministic content-addressed tags for unsigned shared Containerfile stages."""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import stat
from pathlib import Path


def feed_bytes(h: "hashlib._Hash", label: str, data: bytes) -> None:
    h.update(f"FILE:{label}:{len(data)}\n".encode("utf-8"))
    h.update(data)
    h.update(b"\n")


def feed_path(h: "hashlib._Hash", repo_root: Path, rel: str) -> None:
    path = repo_root / rel
    if not path.exists() and not path.is_symlink():
        raise SystemExit(f"ERROR: missing stage cache input: {rel}")
    if path.is_symlink():
        target = os.readlink(path)
        h.update(f"SYMLINK:{rel}->{target}\n".encode("utf-8"))
        return
    if path.is_file():
        mode = stat.S_IMODE(path.lstat().st_mode)
        h.update(f"MODE:{rel}:{mode:04o}\n".encode("utf-8"))
        feed_bytes(h, rel, path.read_bytes())
        return
    if path.is_dir():
        entries = sorted(path.rglob("*"), key=lambda p: p.relative_to(repo_root).as_posix())
        h.update(f"DIR:{rel}:{len(entries)}\n".encode("utf-8"))
        for entry in entries:
            erel = entry.relative_to(repo_root).as_posix()
            if entry.is_symlink():
                target = os.readlink(entry)
                h.update(f"SYMLINK:{erel}->{target}\n".encode("utf-8"))
            elif entry.is_dir():
                mode = stat.S_IMODE(entry.lstat().st_mode)
                h.update(f"SUBDIR:{erel}:{mode:04o}\n".encode("utf-8"))
            elif entry.is_file():
                mode = stat.S_IMODE(entry.lstat().st_mode)
                h.update(f"MODE:{erel}:{mode:04o}\n".encode("utf-8"))
                feed_bytes(h, erel, entry.read_bytes())
            else:
                raise SystemExit(f"ERROR: unsupported file type in stage cache input: {erel}")
        return
    raise SystemExit(f"ERROR: unsupported stage cache input: {rel}")


def slice_containerfile(text: str, start_marker: str | None, end_marker: str) -> str:
    if start_marker is None:
        start = 0
    else:
        start = text.find(start_marker)
        if start < 0:
            raise SystemExit(f"ERROR: Containerfile missing start marker: {start_marker!r}")
    end = text.find(end_marker, start)
    if end < 0:
        raise SystemExit(f"ERROR: Containerfile missing end marker: {end_marker!r}")
    return text[start:end]


def compute_base_hash(repo_root: Path) -> str:
    cf = (repo_root / "Containerfile").read_text(encoding="utf-8")
    h = hashlib.sha256()
    h.update(b"stage=base:v1\n")
    feed_bytes(h, "Containerfile:base", slice_containerfile(cf, None, "# Flavor 1:").encode("utf-8"))
    for rel in (
        "packages/google-chrome.repo",
        "packages/RPM-GPG-KEY-google-chrome",
        "packages/tailscale.repo",
        "packages/RPM-GPG-KEY-tailscale",
        "packages/ghostty.repo",
        "packages/RPM-GPG-KEY-ghostty",
        "packages/cosmic.toml",
        "scripts/install-packages.sh",
        "scripts/stage-base.sh",
        "scripts/configure-cosmic-tiling-exceptions.sh",
        "system_files/common",
    ):
        feed_path(h, repo_root, rel)
    return h.hexdigest()[:32]


def compute_gaming_base_hash(repo_root: Path, base_hash: str) -> str:
    cf = (repo_root / "Containerfile").read_text(encoding="utf-8")
    h = hashlib.sha256()
    h.update(f"stage=gaming-base:v1\nbase_hash={base_hash}\n".encode("utf-8"))
    akmods_match = re.search(r"^ARG\s+AKMODS_IMAGE=.+$", cf, re.MULTILINE)
    if not akmods_match:
        raise SystemExit("ERROR: Containerfile missing ARG AKMODS_IMAGE=...")
    feed_bytes(h, "Containerfile:AKMODS_IMAGE", akmods_match.group(0).encode("utf-8"))
    feed_bytes(
        h,
        "Containerfile:gaming-base",
        slice_containerfile(cf, "# Gaming support stages", "# Flavor 2:").encode("utf-8"),
    )
    for rel in (
        "packages/gaming.toml",
        "scripts/stage-steam-i686.sh",
        "scripts/install-ogc-kernel.sh",
        "scripts/install-packages.sh",
        "system_files/gaming",
    ):
        feed_path(h, repo_root, rel)
    return h.hexdigest()[:32]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--stage", required=True, choices=("base", "gaming-base"))
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parent.parent))
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    base_hash = compute_base_hash(repo_root)
    if args.stage == "base":
        print(base_hash)
    else:
        print(compute_gaming_base_hash(repo_root, base_hash))


if __name__ == "__main__":
    main()
