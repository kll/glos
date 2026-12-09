#!/usr/bin/env python3
"""Unit tests for iso/raw/medium.py."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import medium  # noqa: E402


class MediumTests(unittest.TestCase):
    def test_sfdisk_layout_and_install_kargs(self):
        script = medium.sfdisk_script()
        lines = script.strip().splitlines()
        self.assertEqual(lines[0], "label: gpt")
        self.assertEqual(len(lines), 5)
        self.assertIn('name="BIOS-BOOT"', lines[1])
        self.assertIn('name="EFI-SYSTEM"', lines[2])
        self.assertIn("size=1GiB", lines[2])
        self.assertIn('name="boot"', lines[3])
        self.assertIn("size=2GiB", lines[3])
        self.assertIn('name="root"', lines[4])
        self.assertNotIn("size=", lines[4])
        self.assertEqual(medium.INSTALL_KARGS, ("rhgb", "quiet"))

    def test_live_entry_rewrites_title_version_and_options(self):
        entry = (
            "title Hummingbird OS\n"
            "version 1\n"
            "linux /boot/vmlinuz\n"
            "initrd /boot/initramfs.img\n"
            "options rw root=UUID=1234 composefs=abcd\n"
        )
        out = medium.live_entry(entry, ["gelatinous.live.installer=gnome-setup"])
        lines = out.splitlines()
        self.assertIn("title Gelatinous OS Live (try or install)", lines)
        self.assertIn("version 1001", lines)
        opts = [l for l in lines if l.startswith("options ")][0]
        self.assertNotIn(" rw ", f" {opts} ")
        self.assertTrue(opts.endswith("ro gelatinous.live gelatinous.live.installer=gnome-setup"))

    def test_live_entry_requires_options(self):
        with self.assertRaises(ValueError):
            medium.live_entry("title Broken\nversion 1\n")

    def test_grubenv_exact_size_and_idempotence(self):
        first = medium.grubenv("", "gelatinous-live")
        self.assertEqual(len(first), 1024)
        self.assertIn("saved_entry=gelatinous-live\n", first)
        second = medium.grubenv(first + "\n", "gelatinous-live")
        self.assertEqual(len(second), 1024)
        self.assertEqual(second.count("saved_entry="), 1)
        third = medium.grubenv("other=1\n" + first, "other-entry")
        self.assertIn("other=1\n", third)
        self.assertIn("saved_entry=other-entry\n", third)
        self.assertEqual(len(third), 1024)

    def test_shrink_plan_alignment_and_bounds(self):
        table = {
            "partitiontable": {
                "sectorsize": 512,
                "partitions": [
                    {"node": "/dev/vda1", "start": 2048, "size": 2048},
                    {"node": "/dev/vda2", "start": 4096, "size": 1048576},
                    {"node": "/dev/vda4", "start": 3149824, "size": 20971520},
                ],
            }
        }
        partno, sectors, img_bytes = medium.shrink_plan(table, 5 * 1024 * 1024 * 1024 + 1)
        self.assertEqual(partno, 4)
        # 5 GiB + 1 byte rounds up to 5121 MiB = 5121 * 2048 sectors.
        self.assertEqual(sectors, 5121 * 2048)
        self.assertEqual(img_bytes, (3149824 + sectors) * 512 + medium.GPT_TAIL_BYTES)

        with self.assertRaises(ValueError):
            medium.shrink_plan(table, 0)
        with self.assertRaises(ValueError):
            medium.shrink_plan(table, 99 * 1024 * 1024 * 1024)

    def test_shrunk_dump_drops_last_lba_and_updates_target_partition(self):
        dump = (
            "label: gpt\n"
            "first-lba: 34\n"
            "last-lba: 50331614\n"
            "/dev/vda1 : start=        2048, size=        2048, type=21686148-6449-6E6F-744E-656564454649\n"
            "/dev/vda4 : start=     3149824, size=    20971520, type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709\n"
        )
        out = medium.shrunk_dump(dump, 4, 10487808)
        self.assertNotIn("last-lba:", out)
        self.assertIn("/dev/vda4 : start=     3149824, size=    10487808,", out)
        with self.assertRaises(ValueError):
            medium.shrunk_dump(dump, 9, 100)

    def test_iso_label_and_grub_cfg(self):
        self.assertEqual(medium.iso_label("work"), "GELATINOUS_WORK")
        self.assertEqual(medium.iso_label("gaming"), "GELATINOUS_GAMING")
        self.assertEqual(medium.iso_label("gaming-nvidia"), "GELATINOUS_NVIDIA")
        with self.assertRaises(ValueError):
            medium.iso_label("unknown")

        entry = (
            "title Gelatinous OS Live (try or install)\n"
            "version 1001\n"
            "linux /vmlinuz\n"
            "initrd /initramfs.img\n"
            "options root=UUID=abcd-1234 ro gelatinous.live gelatinous.live.installer=gnome-setup\n"
        )
        cfg = medium.iso_grub_cfg(entry, "GELATINOUS_WORK", timeout=2)
        self.assertIn("set timeout=2", cfg)
        self.assertIn("if [ ! -e /images/pxeboot/vmlinuz ]; then", cfg)
        self.assertIn("search --no-floppy --set=root -l 'GELATINOUS_WORK'", cfg)
        self.assertIn(
            "linux /images/pxeboot/vmlinuz root=UUID=abcd-1234 ro gelatinous.live "
            "gelatinous.live.installer=gnome-setup gelatinous.live.iso=GELATINOUS_WORK",
            cfg,
        )
        self.assertIn("gelatinous.live.iso=GELATINOUS_WORK nomodeset", cfg)
        with self.assertRaises(ValueError):
            medium.iso_grub_cfg("title MissingOptions\n", "GELATINOUS_WORK")

    def test_cli_entrypoints(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "grubenv"
            res = subprocess.run(
                [sys.executable, str(HERE / "medium.py"), "grubenv", str(p), "gelatinous-live"],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0)
            self.assertEqual(p.stat().st_size, 1024)


if __name__ == "__main__":
    unittest.main()
