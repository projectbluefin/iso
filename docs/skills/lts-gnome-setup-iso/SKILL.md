---
name: lts-gnome-setup-iso
description: Guides agents through the Bluefin LTS live ISO that installs with gnome-setup and systemd-sysinstall from a bootc disk.raw payload instead of Anaconda. Use when changing hack/lts-gnome-setup/, iso_files/lts-gnome-setup/, iso_files/configure_lts_iso_gnome_setup.sh or tests/lts-gnome-setup/.
---

# LTS gnome-setup ISO

## Use when

Use this skill for the LTS live ISO whose installer is gnome-setup: the disk.raw payload, the side-built installer tools, the install definitions and post-install fixups, the live session, the titanoboa hook, the ISO build and its testing workflow. It is built side by side with the Anaconda LTS ISO and changes nothing in it.

## Do not use when

Do not use this skill for the Anaconda ISOs (`build-iso`) or for promotion (`workflow-map`).

## Layout

- `hack/lts-gnome-setup/`: build scripts, the side-build `Containerfile`, gnome-setup and titanoboa patches. Outputs (`payload/`) are gitignored.
- `iso_files/lts-gnome-setup/usr/`: files installed into the live rootfs only; never into disk.raw or the installed system.
- `tests/lts-gnome-setup/`: unit and rootless tests. Add a test next to the code it covers.

## Verification

```bash
python3 -m unittest discover -s tests/lts-gnome-setup
for f in hack/lts-gnome-setup/*.sh tests/lts-gnome-setup/*.sh; do bash -n "$f"; done
```

## Disk image (payload)

- `medium.py` owns the GPT layout of disk.raw: BIOS-BOOT on x86_64 only, ESP 512 MiB, ext4 `/boot` 1 GiB (GRUB cannot unlock systemd-repart's LUKS2, so `/boot` stays outside), xfs root.
- xfs cannot shrink, so `build-raw-image.sh` (root) installs twice: a measuring pass, then a root of `medium.py root-size USED` (used + max(10 %, 1 GiB), 1 MiB aligned). mkfs runs inside the image so xfsprogs matches the installed system.
- The payload keeps bootc's boot configuration as installed: no live entry, no grubenv default, shim's fallback stays. It is only booted after the copy.

## Installer build (side-built tools)

- LTS has systemd 257 without the `io.systemd.SysInstall`/`CryptEnroll` Varlink APIs. The `sysinstall` stage builds systemd-sysinstall, -repart and -cryptenroll from a pinned hanthor/systemd commit with their own libsystemd-shared tag, installed under `/usr/libexec/bluefin-sysinstall`; the image's systemd stays untouched.
- Build on CentOS Stream 10, never Fedora: the binaries must link EL10's glibc. gnome-setup builds against the GNOME 50 COPR LTS ships.
- `build-payload.sh` (rootless podman) writes `payload/sysinstall.tar` and `payload/gnome-setup.tar`. It needs network (git, COPR, crates.io, gitlab.gnome.org). `.containerignore` keeps `payload/` out of the build context.
- `patches/gnome-setup/` is applied with `git am`. Drop a patch once hanthor/gnome-setup carries it. `.pre-commit-config.yaml` excludes `*.patch`: trailing-whitespace would corrupt them.
