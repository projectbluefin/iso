"""Unit tests for medium.py (stdlib only: `python3 -m unittest discover -s tests/lts-gnome-setup`)."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "hack" / "lts-gnome-setup"))
import medium  # noqa: E402


class Layout(unittest.TestCase):
    def test_x86_64_has_bios_boot_and_x86_root(self):
        parts = medium.layout("x86_64")
        self.assertEqual([p[0] for p in parts], ["BIOS-BOOT", "EFI-SYSTEM", "boot", "root"])
        self.assertEqual(parts[-1][1], medium.ROOT_TYPES["x86_64"])
        self.assertIsNone(parts[-1][2])

    def test_aarch64_has_no_bios_boot(self):
        parts = medium.layout("arm64")
        self.assertEqual([p[0] for p in parts], ["EFI-SYSTEM", "boot", "root"])
        self.assertEqual(parts[-1][1], medium.ROOT_TYPES["aarch64"])

    def test_sized_root(self):
        script = medium.sfdisk_script(medium.layout("x86_64", 12 * medium.GIB))
        self.assertIn('size=12288MiB, type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709, name="root"', script)
        self.assertTrue(script.startswith("label: gpt\n"))

    def test_unaligned_root_rejected(self):
        with self.assertRaises(ValueError):
            medium.layout("x86_64", 12 * medium.GIB + 1)

    def test_unknown_arch(self):
        with self.assertRaises(ValueError):
            medium.layout("ppc64le")


class Sizing(unittest.TestCase):
    def test_min_margin(self):
        used = 2 * medium.GIB
        self.assertEqual(medium.root_size(used), used + medium.ROOT_MIN_MARGIN)

    def test_fraction_margin_and_alignment(self):
        used = 20 * medium.GIB + 5
        size = medium.root_size(used)
        self.assertEqual(size % medium.ALIGN_BYTES, 0)
        self.assertGreaterEqual(size, used + int(used * medium.ROOT_MARGIN_FRACTION))

    def test_image_size_x86_64(self):
        root = 10 * medium.GIB
        expected = medium.MIB + medium.MIB + 512 * medium.MIB + medium.GIB + root + medium.MIB
        self.assertEqual(medium.image_size("x86_64", root), expected)

    def test_image_size_aarch64(self):
        root = 10 * medium.GIB
        expected = medium.MIB + 512 * medium.MIB + medium.GIB + root + medium.MIB
        self.assertEqual(medium.image_size("aarch64", root), expected)


class EfiNames(unittest.TestCase):
    def test_names(self):
        self.assertEqual(medium.EFI_NAMES["x86_64"][3], "BOOTX64.EFI")
        self.assertEqual(medium.EFI_NAMES[medium.norm_arch("arm64")][0], "shimaa64.efi")


if __name__ == "__main__":
    unittest.main()
