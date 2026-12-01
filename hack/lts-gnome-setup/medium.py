#!/usr/bin/env python3
"""Partition layout and sizing of the Bluefin LTS install payload (disk.raw).

Adapted from projectbluefin/utah iso/raw/medium.py (main @ ded5f05). What
changed for LTS, and why:

  * root is xfs, not btrfs. xfs cannot shrink, so there is no shrink-plan /
    shrunk-dump: build-raw-image.sh sizes the root partition up front
    (`medium.py root-size USED_BYTES`, after a measuring pass) instead of
    Utah's shrink-raw-image.sh.
  * the layout is per architecture (x86_64 keeps BIOS-BOOT for bootupd's
    BIOS component, aarch64 has none and another root partition type).
  * no live boot entry, GRUB environment default or hybrid ISO helpers
    (live-entry, grubenv, iso-entry, iso-loader-conf, eltorito-rba): the
    payload is booted only once it is installed, and the live ISO around it
    is titanoboa's, which keeps the signed shim -> GRUB chain. Utah's hybrid
    ISO needs systemd-boot (unsigned, Secure Boot off) and systemd 261; LTS
    has systemd 257.

build-raw-image.sh partitions the payload and runs `bootc install` with:

  medium.py layout ARCH [ROOT_BYTES]             the sfdisk script (LAYOUT)
  medium.py install-kargs                        the deployment's kargs, one per line
  medium.py root-size USED_BYTES                 root partition bytes for that content
  medium.py image-size ARCH ROOT_BYTES           total raw image bytes for that root
  medium.py efi-names ARCH                       print "SHIM GRUB FALLBACK REMOVABLE"
"""

import sys

MIB = 1024 * 1024
GIB = 1024 * MIB
ALIGN_BYTES = MIB
# Room before the first partition (primary GPT, 1 MiB alignment) and after
# the last one (backup GPT, 33 sectors, rounded up to the alignment).
GPT_HEAD_BYTES = MIB
GPT_TAIL_BYTES = MIB

# xfs sizing for the root (LTS only; Utah shrinks btrfs after the fact).
# The root holds the ostree repo + one deployment checkout (hardlinked into
# the repo, so `df` used is the real cost) plus xfs metadata and its log.
# ROOT_MARGIN_FRACTION covers xfs metadata growth and the stateroot /var the
# first boot writes before the installer grows the copy; ROOT_MIN_MARGIN keeps
# a floor for small images.
ROOT_MARGIN_FRACTION = 0.10
ROOT_MIN_MARGIN = 1 * GIB

ESP_TYPE = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
BIOS_TYPE = "21686148-6449-6E6F-744E-656564454649"
XBOOTLDR_LINUX_TYPE = "0FC63DAF-8483-4772-8E79-3D69D8477DE4"  # generic Linux data, as Utah's /boot
ROOT_TYPES = {
    # Discoverable Partitions Specification root types.
    "x86_64": "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709",
    "aarch64": "B921B045-1DF0-41C3-AF44-4C6F280D3FAE",
}
# Removable-media and vendor EFI binaries per architecture (shim -> GRUB).
EFI_NAMES = {
    "x86_64": ("shimx64.efi", "grubx64.efi", "fbx64.efi", "BOOTX64.EFI"),
    "aarch64": ("shimaa64.efi", "grubaa64.efi", "fbaa64.efi", "BOOTAA64.EFI"),
}

# rhgb quiet: graphical Plymouth splash and LUKS prompt on the installed disk
# (utah medium.py INSTALL_KARGS; the LTS anaconda install sets the same two).
INSTALL_KARGS = ("rhgb", "quiet")

ESP_SIZE = "512MiB"
# GRUB cannot unlock systemd-repart's LUKS2 (argon2id), so /boot stays
# outside the encrypted root, as on Utah. 1 GiB holds two LTS deployments'
# kernel+initramfs (measured; gdx's nvidia initramfs is the largest).
BOOT_SIZE = "1GiB"


def norm_arch(arch: str) -> str:
    a = {"amd64": "x86_64", "arm64": "aarch64"}.get(arch, arch)
    if a not in ROOT_TYPES:
        raise ValueError(f"unsupported architecture {arch!r}")
    return a


def layout(arch: str, root_bytes: int | None = None) -> tuple:
    """(name, type, size or None) per partition, in order.

    utah medium.py LAYOUT, plus: per-arch root type, no BIOS-BOOT on aarch64,
    and an explicit root size (xfs is never shrunk, so the final medium gets
    its root sized up front; None = the rest of the file, for the measuring
    pass).
    """
    arch = norm_arch(arch)
    parts = []
    if arch == "x86_64":
        # bootupd installs its BIOS component when it finds one; the
        # installer skips it (UEFI-only target), as on Utah.
        parts.append(("BIOS-BOOT", BIOS_TYPE, "1MiB"))
    parts.append(("EFI-SYSTEM", ESP_TYPE, ESP_SIZE))
    parts.append(("boot", XBOOTLDR_LINUX_TYPE, BOOT_SIZE))
    root_size = None
    if root_bytes is not None:
        if root_bytes <= 0 or root_bytes % ALIGN_BYTES:
            raise ValueError(f"root size {root_bytes} must be a positive multiple of 1 MiB")
        root_size = f"{root_bytes // MIB}MiB"
    parts.append(("root", ROOT_TYPES[arch], root_size))
    return tuple(parts)


def size_bytes(size: str) -> int:
    units = {"MiB": MIB, "GiB": GIB}
    for suffix, mult in units.items():
        if size.endswith(suffix):
            return int(size[: -len(suffix)]) * mult
    raise ValueError(f"unsupported size {size!r}")


def sfdisk_script(parts) -> str:
    lines = ["label: gpt"]
    for name, ptype, size in parts:
        lines.append(", ".join(([f"size={size}"] if size else []) + [f"type={ptype}", f'name="{name}"']))
    return "\n".join(lines) + "\n"


def root_size(used_bytes: int) -> int:
    """Root partition bytes for a root filesystem with used_bytes of content."""
    if used_bytes <= 0:
        raise ValueError("used bytes must be positive")
    margin = max(int(used_bytes * ROOT_MARGIN_FRACTION), ROOT_MIN_MARGIN)
    total = used_bytes + margin
    return -(-total // ALIGN_BYTES) * ALIGN_BYTES


def image_size(arch: str, root_bytes: int) -> int:
    """Total raw image bytes for a medium whose root partition is root_bytes."""
    fixed = sum(size_bytes(size) for _, _, size in layout(arch, root_bytes)[:-1])
    return GPT_HEAD_BYTES + fixed + root_bytes + GPT_TAIL_BYTES


def main(argv: list[str]) -> int:
    if len(argv) in (3, 4) and argv[1] == "layout":
        root = int(argv[3]) if len(argv) == 4 else None
        sys.stdout.write(sfdisk_script(layout(argv[2], root)))
        return 0
    if len(argv) == 2 and argv[1] == "install-kargs":
        print("\n".join(INSTALL_KARGS))
        return 0
    if len(argv) == 3 and argv[1] == "root-size":
        print(root_size(int(argv[2])))
        return 0
    if len(argv) == 4 and argv[1] == "image-size":
        print(image_size(argv[2], int(argv[3])))
        return 0
    if len(argv) == 3 and argv[1] == "efi-names":
        print(*EFI_NAMES[norm_arch(argv[2])])
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
