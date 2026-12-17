#!/usr/bin/env python3
"""Boot configuration and GPT layout for ADR-0001 Gelatinous OS live media."""

import json
import re
import sys
from pathlib import Path

LIVE_KARG = "gelatinous.live"
LIVE_TITLE = "Gelatinous OS Live (try or install)"
VERSION_BUMP = 1000
GRUBENV_SIZE = 1024
GRUBENV_HEADER = "# GRUB Environment Block\n"
ALIGN_BYTES = 1024 * 1024
GPT_TAIL_BYTES = ALIGN_BYTES

# GPT partition layout: BIOS-BOOT (only for bootupd's GPT expectations; skipped by
# UEFI target installs), 1 GiB FAT32 ESP (headroom for firmware/bootloader/future
# UKI payloads), 2 GiB unencrypted ext4 /boot (GRUB cannot unlock LUKS2 argon2id;
# leaves headroom for multiple composefs deployments with ~230 MiB --no-hostonly
# initramfs plus atomic staging without ENOSPC), and btrfs root last so
# shrink-raw-image and installer resize work cleanly.
LAYOUT = (
    ("BIOS-BOOT", "21686148-6449-6E6F-744E-656564454649", "1MiB"),
    ("EFI-SYSTEM", "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", "1GiB"),
    ("boot", "0FC63DAF-8483-4772-8E79-3D69D8477DE4", "2GiB"),
    ("root", "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709", None),
)

# rhgb quiet enable Plymouth's graphical boot splash and LUKS unlock prompt on
# installed disks without changing non-installer `build-disk.sh` VM serial logs.
INSTALL_KARGS = ("rhgb", "quiet")

ISO_LABELS = {
    "work": "GELATINOUS_WORK",
    "gaming": "GELATINOUS_GAMING",
    "gaming-nvidia": "GELATINOUS_NVIDIA",
}

PART_LINE = re.compile(r"^(\S*?)(\d+)(\s*:\s*start=\s*\d+,\s*size=\s*)(\d+)(.*)$")


def sfdisk_script(layout=LAYOUT) -> str:
    lines = ["label: gpt"]
    for name, ptype, size in layout:
        fields = ([f"size={size}"] if size else []) + [f"type={ptype}", f'name="{name}"']
        lines.append(", ".join(fields))
    return "\n".join(lines) + "\n"


def live_entry(entry: str, extra_kargs: list[str] | None = None) -> str:
    """Create the live BLS entry text from the installed deployment's BLS entry."""
    extra = list(extra_kargs or [])
    out = []
    saw_options = False
    for line in entry.splitlines():
        key, _, value = line.partition(" ")
        value = value.strip()
        if key == "title":
            line = f"title {LIVE_TITLE}"
        elif key == "version" and value.isdigit():
            line = f"version {int(value) + VERSION_BUMP}"
        elif key == "options":
            saw_options = True
            args = [a for a in value.split() if a not in ("rw", "ro", LIVE_KARG)]
            for item in extra:
                if item in args:
                    args.remove(item)
            line = "options " + " ".join(args + ["ro", LIVE_KARG] + extra)
        out.append(line)
    if not saw_options:
        raise ValueError("BLS entry has no options line")
    return "\n".join(out) + "\n"


def grubenv(current: str, entry_id: str) -> str:
    """Build a 1024-byte GRUB environment block with saved_entry=entry_id."""
    keep = [
        line
        for line in current.split("\n")
        if line and not line.startswith("#") and not line.startswith("saved_entry=")
    ]
    body = GRUBENV_HEADER + "".join(f"{line}\n" for line in keep + [f"saved_entry={entry_id}"])
    if len(body) > GRUBENV_SIZE:
        raise ValueError(f"grubenv content exceeds {GRUBENV_SIZE} bytes")
    return body + "#" * (GRUBENV_SIZE - len(body))


def shrink_plan(table: dict, fs_bytes: int) -> tuple[int, int, int]:
    """Return (partno, sectors, image_bytes) for cutting raw media after root shrink."""
    if fs_bytes <= 0:
        raise ValueError(f"fs_bytes must be positive, got {fs_bytes}")
    pt = table["partitiontable"]
    sector = int(pt.get("sectorsize", 512))
    parts = sorted(pt["partitions"], key=lambda p: int(p["start"]))
    if not parts:
        raise ValueError("partition table is empty")
    last = parts[-1]
    align = ALIGN_BYTES // sector
    sectors = -(-fs_bytes // sector)
    sectors = -(-sectors // align) * align
    if sectors > int(last["size"]):
        raise ValueError(f"filesystem ({fs_bytes} bytes) does not fit the last partition")
    digits = ""
    for ch in reversed(last["node"]):
        if not ch.isdigit():
            break
        digits = ch + digits
    number = int(digits) if digits else len(parts)
    image_bytes = (int(last["start"]) + sectors) * sector + GPT_TAIL_BYTES
    return number, sectors, image_bytes


def shrunk_dump(dump: str, partno: int, sectors: int) -> str:
    """Rewrite an sfdisk --dump to cut partition `partno` to `sectors` and drop last-lba."""
    out = []
    found = False
    for line in dump.splitlines():
        if line.startswith("last-lba:"):
            continue
        m = PART_LINE.match(line)
        if m and int(m.group(2)) == partno:
            line = f"{m.group(1)}{m.group(2)}{m.group(3)}{sectors}{m.group(5)}"
            found = True
        out.append(line)
    if not found:
        raise ValueError(f"partition {partno} not in the dump")
    if "label: gpt" not in out:
        raise ValueError("not a GPT dump")
    return "\n".join(out) + "\n"


def iso_label(flavor: str) -> str:
    """Return the ECMA-119 compliant ISO9660 volume label for a Gelatinous flavor."""
    if flavor not in ISO_LABELS:
        raise ValueError(f"unknown flavor '{flavor}' (expected one of {', '.join(ISO_LABELS)})")
    return ISO_LABELS[flavor]


def iso_grub_cfg(
    live_entry_text: str,
    label: str,
    timeout: int = 5,
    *,
    mok_menu: bool = False,
    pcr7_reenroll: bool = False,
) -> str:
    """Generate grub.cfg for the UEFI El Torito / Ventoy / hybrid USB ISO."""
    options = None
    for line in live_entry_text.splitlines():
        key, _, value = line.partition(" ")
        if key == "options":
            options = value.strip()
            break
    if not options:
        raise ValueError("live BLS entry has no options line")

    args = [
        a
        for a in options.split()
        if not a.startswith("gelatinous.live.iso=") and a != "gelatinous.live.pcr7-reenroll"
    ]
    args.append(f"gelatinous.live.iso={label}")
    if pcr7_reenroll:
        args.append("gelatinous.live.pcr7-reenroll")
    cmdline = " ".join(args)

    lines = [
        'set default="0"',
        f"set timeout={int(timeout)}",
        "",
        "function load_video {",
        "    insmod efi_gop",
        "    insmod efi_uga",
        "    insmod all_video",
        "}",
        "",
        "load_video",
        "set gfxmode=auto",
        "insmod gfxterm",
        "terminal_output gfxterm",
        "if loadfont unicode ; then",
        "    set gfxpayload=keep",
        "fi",
        "",
        "if [ ! -e /images/pxeboot/vmlinuz ]; then",
        f"    search --no-floppy --set=root -l '{label}'",
        "fi",
        "",
        f"menuentry '{LIVE_TITLE}' --class fedora --class gnu-linux --class gnu --class os {{",
        f"    linux /images/pxeboot/vmlinuz {cmdline}",
        "    initrd /images/pxeboot/initrd.img",
        "}",
        "",
        f"menuentry '{LIVE_TITLE} (basic graphics / nomodeset)' --class fedora --class gnu-linux --class gnu --class os {{",
        f"    linux /images/pxeboot/vmlinuz {cmdline} nomodeset",
        "    initrd /images/pxeboot/initrd.img",
        "}",
    ]
    if mok_menu:
        lines.extend([
            "",
            "menuentry 'Enroll Gelatinous Secure Boot key (MOK)' {",
            '    set mok_efi=""',
            '    if [ -n "$ventoy_version" ]; then',
            '        set vtoyefi=""',
            "        search --no-floppy --set=vtoyefi -l 'VTOYEFI'",
            '        if [ -n "$vtoyefi" -a -e "($vtoyefi)/EFI/BOOT/MokManager.efi" ]; then',
            '            set mok_efi="($vtoyefi)/EFI/BOOT/MokManager.efi"',
            '        elif [ -n "$vtoyefi" -a -e "($vtoyefi)/EFI/BOOT/mmx64.efi" ]; then',
            '            set mok_efi="($vtoyefi)/EFI/BOOT/mmx64.efi"',
            "        fi",
            "    fi",
            '    if [ -z "$mok_efi" -a -n "$cmdpath" -a -e "$cmdpath/mmx64.efi" ]; then',
            '        set mok_efi="$cmdpath/mmx64.efi"',
            "    fi",
            '    if [ -z "$mok_efi" ]; then',
            '        set mokdev=""',
            "        search --no-floppy --set=mokdev -l 'GLOS-EFI'",
            '        if [ -n "$mokdev" -a -e "($mokdev)/EFI/BOOT/mmx64.efi" ]; then',
            '            set mok_efi="($mokdev)/EFI/BOOT/mmx64.efi"',
            "        elif [ -e /EFI/BOOT/mmx64.efi ]; then",
            "            set mok_efi=/EFI/BOOT/mmx64.efi",
            "        fi",
            "    fi",
            '    if [ -n "$mok_efi" ]; then',
            '        chainloader "$mok_efi"',
            "    else",
            '        echo "ERROR: MokManager (mmx64.efi) not found."',
            "        sleep 5",
            "    fi",
            "}",
        ])
    lines.append("")
    return "\n".join(lines)


def main(argv: list[str]) -> int:
    if len(argv) == 2 and argv[1] == "layout":
        sys.stdout.write(sfdisk_script())
        return 0
    if len(argv) == 2 and argv[1] == "install-kargs":
        print("\n".join(INSTALL_KARGS))
        return 0
    if len(argv) == 3 and argv[1] == "iso-label":
        print(iso_label(argv[2]))
        return 0
    if len(argv) >= 4 and argv[1] == "iso-grub-cfg":
        pos = []
        mok_menu = False
        pcr7_reenroll = False
        for arg in argv[2:]:
            if arg == "--mok-menu":
                mok_menu = True
            elif arg == "--pcr7-reenroll":
                pcr7_reenroll = True
            else:
                pos.append(arg)
        if len(pos) not in (2, 3):
            print(__doc__, file=sys.stderr)
            return 2
        timeout = int(pos[2]) if len(pos) == 3 else 5
        sys.stdout.write(
            iso_grub_cfg(
                Path(pos[0]).read_text(encoding="utf-8"),
                pos[1],
                timeout=timeout,
                mok_menu=mok_menu,
                pcr7_reenroll=pcr7_reenroll,
            )
        )
        return 0
    if len(argv) >= 4 and argv[1] == "live-entry":
        extra = argv[4].split() if len(argv) > 4 else []
        Path(argv[3]).write_text(live_entry(Path(argv[2]).read_text(encoding="utf-8"), extra), encoding="utf-8")
        return 0
    if len(argv) == 4 and argv[1] == "grubenv":
        path = Path(argv[2])
        current = path.read_text(encoding="utf-8") if path.exists() else ""
        path.write_text(grubenv(current, argv[3]), encoding="utf-8")
        return 0
    if len(argv) == 4 and argv[1] == "shrink-plan":
        table = json.loads(Path(argv[2]).read_text(encoding="utf-8"))
        print(*shrink_plan(table, int(argv[3])))
        return 0
    if len(argv) == 5 and argv[1] == "shrunk-dump":
        sys.stdout.write(shrunk_dump(Path(argv[2]).read_text(encoding="utf-8"), int(argv[3]), int(argv[4])))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
