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

## Install and post-install

- `bluefin-installer-definitions` mirrors every payload partition with `CopyBlocks=` from the read-only loop. Root is LUKS2 `Encrypt=key-file` by default, never TPM-only (shim -> GRUB has no measured unlock). A read-only loop is never offered as a target.
- gnome-setup starts `bluefin-sysinstall-post@<disk>.service` after the copy: new filesystem UUIDs and every reference, crypttab and `rd.luks.uuid`, the signed origin (byte-identical to `bootc switch --enforce-container-sigpolicy`), `xfs_growfs`, SELinux labels from the copied policy, the live language/keyboard/timezone, the live medium's system Flatpaks, a firmware boot entry.
- Flatpak space is counted per inode (`bluefin-installer-flatpak-size`), not `du -x`, which skips squashfs files on the live overlay. It becomes the root's `SizeMinBytes=`, so a too-small disk is refused before anything is written.
- Rootless tests need `SYSINSTALL_TREE` (an extracted `payload/sysinstall.tar`) and the LTS image: `rootless-copyblocks.sh`, `flatpak-space.sh` take a work dir; `origin-sigpolicy.sh`, `locale-copy.sh` take none.
- `sudo hack/lts-gnome-setup/phase-a.sh WORKDIR EVIDENCE_DIR` runs the real install step on the host (encrypted and plain legs into sparse targets). Use `REPART=sidebuilt` where the host's systemd-repart is older than the side-built one (CI does; the host then needs no systemd-repart, and Ubuntu 24.04's 255 has no `--list-devices`). Its `disk.raw` and `disk.raw.json` are the ISO payload.

## Live session

- `bluefin-installer-live.service` runs before GDM on `rd.live.image` only: `bluefin-installer-medium` marks every disk under the live root read-only by MAJ:MIN (CD, dd'd stick, Ventoy's dm map, iso-scan loop), the payload is attached read-only, definitions go to `/run/bluefin-installer/`, gnome-setup autostarts.
- Ventoy's pre-pivot hook writes `/etc` before the policy loads (tmpfs_t); `bluefin-installer-relabel` restorecons the overlay's upper-layer paths early in boot.
- `medium-ro.sh` and `relabel-paths.sh` run without root against fake sysfs and stubbed tools.

## ISO build and testing channel

- `iso_files/configure_lts_iso_gnome_setup.sh` is the titanoboa hook: removes anaconda and the embedded container store, trims live-only weight, installs the side-built tools, gnome-setup and `iso_files/lts-gnome-setup/`, adds disk.raw, enables the live units. Inputs are staged under `/app/lts-gnome-setup/`.
- Local build (root): `build-payload.sh`, then `phase-a.sh WORK EVID`, then `build-iso.sh WORK OUT.iso EVID`. It uses titanoboa @840217d plus four patches in a scratch checkout (no container embed, no `enforcing=0`, xz squashfs, literal boot paths for Ventoy) and fails above `MAX_ISO_BYTES` (8 GB stick). x86_64 only (x86 BCJ).
- `.github/workflows/build-iso-lts-gnome-setup-testing.yml` (manual + Mondays) runs the same sequence and uploads `bluefin-lts-gnome-setup-testing-x86_64.iso` and `-CHECKSUM` to the testing bucket, public at https://projectbluefin.dev/bluefin-lts-gnome-setup-testing-x86_64.iso. Keep `-testing-` in the name: `promote-iso.yml` drops `*-testing-*` first, so this ISO never reaches production. PRs touching these paths build it without uploading.
- Test an ISO in a VM: install encrypted and plain, boot the installed system, check `bootc status` shows the signed image. CI does not boot it.
