#!/usr/bin/env bash
# Rootless test of bluefin-installer-relabel: which merged paths it hands to
# restorecon. Builds an overlay upper layer shaped like a Ventoy boot's
# (what ventoy v1.1.18 ventoy_copy_udev_auto_rules writes into /sysroot, plus
# a whiteout made with mknod 0/0 in a user namespace), stubs findmnt,
# selinuxenabled and restorecon, and checks the path list: every upper entry
# plus "/", no whiteout, nothing from outside the upper layer.
# Usage: tests/lts-gnome-setup/relabel-paths.sh WORKDIR
set -euo pipefail
W="${1:?workdir}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../../iso_files/lts-gnome-setup/usr/libexec/bluefin-installer-relabel"
mkdir -p "${W}"; W="$(realpath "${W}")"
U="${W}/overlayfs"; B="${W}/bin"
rm -rf "${U}" "${B}"; mkdir -p "${U}" "${B}"
mkdir -p "${U}/etc/udev/rules.d" "${U}/etc/systemd/system/sysinit.target.wants" "${U}/etc/systemd/system-preset"
: >"${U}/etc/udev/rules.d/11-ventoy-auto.rules"; : >"${U}/etc/udev/rules.d/90-ventoy-auto.rules"
: >"${U}/etc/systemd/system/ventoy-udev-trigger.service"
ln -s /etc/systemd/system/ventoy-udev-trigger.service "${U}/etc/systemd/system/sysinit.target.wants/ventoy-udev-trigger.service"
echo 'enable ventoy-udev-trigger.service' >"${U}/etc/systemd/system-preset/80-ventoy-udev.preset"
mkdir -p "${U}/etc/name with space"
unshare -r mknod "${U}/etc/removed-file" c 0 0   # overlay whiteout
cat >"${B}/findmnt" <<STUB
#!/bin/bash
echo "overlay rw,relatime,seclabel,lowerdir=/run/rootfsbase,upperdir=${U},workdir=/run/ovlwork,uuid=on"
STUB
printf '#!/bin/bash\nexit 0\n' >"${B}/selinuxenabled"
cat >"${B}/restorecon" <<STUB
#!/bin/bash
echo "args: \$*" >"${W}/restorecon.args"
tr '\0' '\n' >"${W}/restorecon.paths"
STUB
chmod +x "${B}"/*
PATH="${B}:${PATH}" bash "${SCRIPT}"
echo "--- restorecon $(cat "${W}/restorecon.args")"
cat "${W}/restorecon.paths"
expected='/
/etc
/etc/name with space
/etc/systemd
/etc/systemd/system
/etc/systemd/system-preset
/etc/systemd/system-preset/80-ventoy-udev.preset
/etc/systemd/system/sysinit.target.wants
/etc/systemd/system/sysinit.target.wants/ventoy-udev-trigger.service
/etc/systemd/system/ventoy-udev-trigger.service
/etc/udev
/etc/udev/rules.d
/etc/udev/rules.d/11-ventoy-auto.rules
/etc/udev/rules.d/90-ventoy-auto.rules'
if [[ "$(sort "${W}/restorecon.paths")" == "$(sort <<<"${expected}")" ]] && grep -q -- '-0 -f -' "${W}/restorecon.args"; then
    echo "PASS: every upper-layer entry and /, no whiteout (/etc/removed-file), type-only restorecon (no -F/-R)"
else
    echo "FAIL"; diff <(sort "${W}/restorecon.paths") <(sort <<<"${expected}") || true; exit 1
fi
