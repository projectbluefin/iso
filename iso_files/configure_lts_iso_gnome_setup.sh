#!/usr/bin/env bash
# titanoboa HOOK_post_rootfs for the Bluefin LTS live ISO with the gnome-setup
# installer and a bootc disk.raw payload. Takes the place of
# iso_files/configure_lts_iso_anaconda.sh for this variant.
#
# titanoboa (@840217d) runs this inside the extracted image rootfs
# (`podman run --rootfs work/rootfs`, /app = the titanoboa checkout). The
# build script (hack/lts-gnome-setup/build-iso.sh) stages, under /app/lts-gnome-setup/:
#   sysinstall.tar   hanthor/systemd 04591afb: systemd-sysinstall/-repart/
#                    -cryptenroll + libsystemd-shared-bluefin-sysinstall.so
#                    (CS10 build, hack/lts-gnome-setup/Containerfile stage "sysinstall")
#   gnome-setup.tar  hanthor/gnome-setup dac255e + patches/gnome-setup/0001-0005
#                    (CS10 + GNOME 50 COPR build, stage "gnome-setup")
#   src/             iso_files/lts-gnome-setup (live units, definitions generator,
#                    post-install, polkit rule, pages.conf)
#   disk.raw         bootc install of ghcr.io/ublue-os/bluefin:lts (phase-a.sh,
#                    hack/lts-gnome-setup/build-raw-image.sh)
#   disk.raw.json    its provenance (source digest, sizes)
#
# What it does to the live rootfs:
#   * removes anaconda (if present) and the containers-storage embed that
#     titanoboa's rootfs-include-container adds (the payload replaces both);
#   * trims what only made the live copy of the OS bigger (PROJ region
#     grids, the Homebrew seed tarball, the image's own initramfs/UKI) so
#     the ISO fits an 8 GB stick;
#   * installs sysinstall/repart/cryptenroll side by side with systemd 257
#     (/usr/libexec/bluefin-sysinstall), gnome-setup, and the live files;
#   * points gnome-setup's definitions dir at /run/bluefin-installer/repart.d;
#   * adds disk.raw at /usr/share/bluefin-installer/disk.raw (squashed with
#     the rest of the rootfs);
#   * enables bluefin-installer-live.service (boot medium read-only, payload
#     loop read-only, definitions, autostart) and the two Varlink sockets;
#   * disables the updaters and setup services a live session must not run
#     (same list as configure_lts_iso_anaconda.sh);
#   * leaves /var/lib/flatpak (titanoboa's baked system Flatpaks) in place for
#     bluefin-sysinstall-post to copy to the target.
# enforcing=1 is not set here: build-iso.sh passes it as titanoboa extra_kargs
# and removes the template's enforcing=0 (hack/lts-gnome-setup/titanoboa/0002).
set -euxo pipefail

P=/app/lts-gnome-setup
for f in sysinstall.tar gnome-setup.tar disk.raw; do
    test -s "${P}/${f}"
done
test -d "${P}/src/usr"

# --- Remove anaconda and the embedded container image ----------------------------
mapfile -t ana < <(rpm -qa --qf '%{NAME}\n' 'anaconda*' | sort -u)
if ((${#ana[@]})); then
    dnf remove -y "${ana[@]}"
fi
rm -rf /var/lib/containers/storage
rm -f /usr/share/applications/liveinst.desktop /etc/xdg/autostart/liveinst-setup.desktop

# --- Live-only trims: the ISO must fit an 8 GB USB stick ------------------------------
# The installed system comes from disk.raw, untouched; only the live session
# loses these (sizes with xz squashfs):
#   proj-data-<region> (33 packages, ~783 MB): PROJ datum-shift grids. No
#     package requires them; libproj (for gdal-libs) and proj-data (proj.db)
#     stay.
#   /usr/share/homebrew.tar.zst (~160 MB, unowned): brew-setup.service's seed;
#     brew is disabled in the live session (below).
#   the image's /usr/lib/modules/*/initramfs.img (unowned) and vmlinuz-virt.efi
#     (kernel-uki-virt) (~172 MB together): the live ISO boots titanoboa's own
#     initramfs (built before this hook) and copies only vmlinuz.
mapfile -t projcc < <(rpm -qa --qf '%{NAME}\n' 'proj-data-*' | sort -u)
if ((${#projcc[@]})); then
    rpm -e "${projcc[@]}"
fi
rm -f /usr/share/homebrew.tar.zst
for k in /usr/lib/modules/*/; do
    rm -f "${k}initramfs.img" "${k}vmlinuz-virt.efi" "${k}.vmlinuz-virt.efi.hmac"
done

# --- Installer binaries -------------------------------------------------------------
# Both tarballs hold out/usr/...: extract usr/ into /.
tar -xf "${P}/sysinstall.tar" -C / --strip-components=1 --no-same-owner
tar -xf "${P}/gnome-setup.tar" -C / --strip-components=1 --no-same-owner
cp -a --no-preserve=ownership "${P}/src/usr/." /usr/
chmod 0755 /usr/libexec/bluefin-installer-live /usr/libexec/bluefin-installer-relabel /usr/libexec/bluefin-installer-medium /usr/libexec/bluefin-installer-flatpak-size /usr/libexec/bluefin-installer-definitions /usr/libexec/bluefin-sysinstall-post

# gnome-setup's build stage moved its .desktop aside under bluefin-live/ and
# pointed definitions at /run/bluefin-live; move and repoint them here.
install -d /usr/share/bluefin-installer
if [[ -f /usr/share/bluefin-live/gnome-setup/org.gnome.Setup.desktop ]]; then
    mv /usr/share/bluefin-live/gnome-setup/org.gnome.Setup.desktop /usr/share/bluefin-installer/
fi
[[ -f /usr/share/bluefin-live/gnome-setup/SOURCE_REF ]] && mv /usr/share/bluefin-live/gnome-setup/SOURCE_REF /usr/share/bluefin-installer/gnome-setup/SOURCE_REF
rm -rf /usr/share/bluefin-live
rm -rf /usr/lib/gnome-setup/definitions
ln -s /run/bluefin-installer/repart.d /usr/lib/gnome-setup/definitions
install -m 0644 /usr/share/bluefin-installer/gnome-setup/pages.conf /usr/lib/gnome-setup/pages.conf

# --- Payload --------------------------------------------------------------------
# --sparse=always keeps the rootfs copy sparse; mksquashfs stores zero blocks
# as sparse blocks either way.
cp --sparse=always "${P}/disk.raw" /usr/share/bluefin-installer/disk.raw
chmod 0644 /usr/share/bluefin-installer/disk.raw
[[ -f "${P}/disk.raw.json" ]] && install -m 0644 "${P}/disk.raw.json" /usr/share/bluefin-installer/disk.raw.json

# --- Services -----------------------------------------------------------------------
systemctl enable bluefin-installer-relabel.service bluefin-installer-live.service bluefin-sysinstall.socket bluefin-cryptenroll.socket
for unit in rpm-ostree-countme.service tailscaled.service bootloader-update.service \
            rpm-ostreed-automatic.timer uupd.timer ublue-system-setup.service \
            bootc-fetch-apply-updates.timer flatpak-preinstall.service \
            brew-setup.service brew-update.timer brew-upgrade.timer; do
    systemctl disable "${unit}" 2>/dev/null || true
done
systemctl --global disable podman-auto-update.timer ublue-user-setup.service brew-preinstall.service 2>/dev/null || true

# --- Live desktop: installer in the dock, no sleep ------------------------------------
tee /usr/share/glib-2.0/schemas/zz2-org.gnome.shell.gschema.override <<'EOF'
[org.gnome.shell]
welcome-dialog-last-shown-version='4294967295'
favorite-apps = ['org.gnome.Setup.desktop', 'org.mozilla.firefox.desktop', 'org.gnome.Nautilus.desktop']
EOF
tee /usr/share/glib-2.0/schemas/zz3-bluefin-installer-power.gschema.override <<'EOF'
[org.gnome.settings-daemon.plugins.power]
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
sleep-inactive-ac-timeout=0
sleep-inactive-battery-timeout=0

[org.gnome.desktop.session]
idle-delay=uint32 0
EOF
glib-compile-schemas /usr/share/glib-2.0/schemas

# --- Checks ---------------------------------------------------------------------------
if ldd /usr/bin/gnome-setup /usr/libexec/bluefin-sysinstall/systemd-* | grep 'not found'; then
    exit 1
fi
/usr/libexec/bluefin-sysinstall/systemd-sysinstall --version | head -1
/usr/libexec/bluefin-sysinstall/systemd-repart --version | head -1
test -L /usr/lib/gnome-setup/definitions
if rpm -q anaconda anaconda-live anaconda-liveinst; then exit 1; fi
test ! -e /var/lib/containers/storage
test -z "$(rpm -qa 'proj-data-*')"
rpm -q proj proj-data
test ! -e /usr/share/homebrew.tar.zst
ls /usr/lib/modules/*/vmlinuz
# Baked by titanoboa's rootfs-include-flatpaks (build-iso.sh FLATPAKS_FILE);
# bluefin-sysinstall-post copies this tree to the target's /var.
# Their size on the target (inodes once, 4 KiB blocks) is recorded here, where
# /var/lib/flatpak is a plain directory: bluefin-installer-live adds it to the
# root partition's minimum size, so a disk too small for system + Flatpaks is
# reported "too small" by systemd-sysinstall before anything is written.
if [[ -d /var/lib/flatpak/repo ]]; then
    /usr/libexec/bluefin-installer-flatpak-size /var/lib/flatpak >/usr/share/bluefin-installer/flatpak-bytes
    echo "system Flatpaks for the target: $(find /var/lib/flatpak/app -mindepth 1 -maxdepth 1 2>/dev/null | wc -l) apps, $(du -sh /var/lib/flatpak | cut -f1), needs $(( $(cat /usr/share/bluefin-installer/flatpak-bytes) >> 20 )) MiB on xfs"
else
    echo 0 >/usr/share/bluefin-installer/flatpak-bytes
    echo "no system Flatpaks baked (FLATPAKS_FILE=NONE)"
fi
ls -ls /usr/share/bluefin-installer/
