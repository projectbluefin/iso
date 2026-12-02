#!/usr/bin/env bash
# Rootless test of bluefin-installer-medium's walk (which disks it marks
# read-only), against fake sysfs trees shaped like the kernel's and stubbed
# blkid/blockdev/findmnt/losetup/stat. Loop and device-mapper devices cannot be
# created without root, so the topologies are built as sysfs directories:
#
#   cd        squashfs loop0 -> ISO on sr0
#   usb       loop0 -> sda1 (isohybrid partition) -> sda; label on sda and sda1
#   ventoy    loop0 -> ISO on dm-0 ("ventoy", linear over the ISO file's extents
#             on sda1: 1.1.18 normal mode, tested `dmsetup table` "linear 8:1 3456";
#             mknod'd /dev/ventoy with no sysfs name); VentoyPart dm-1 over sda1
#   ventoy-loop  dm-0 over loop1 (header file in the initrd) + loop2 (the ISO
#             file on the exFAT partition sda1) -> sda1 -> sda
#   isoscan   dracut iso-scan: ISO file on ext4 sdb1 (/run/initramfs/isoscan),
#             loop1 -> sdb1 -> sdb
#   btrfs     ISO file on btrfs nvme1n1p2: losetup reports an anonymous
#             BACK-MAJ:MIN, the walk falls back to the filesystem's source
#
# Every case also has an unrelated target disk (vda) that must stay writable.
# Usage: tests/lts-gnome-setup/medium-ro.sh WORKDIR
set -euo pipefail
W="${1:?workdir}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../../iso_files/lts-gnome-setup/usr/libexec/bluefin-installer-medium"
mkdir -p "${W}"; W="$(realpath "${W}")"
fail=0

# --- fake sysfs helpers ------------------------------------------------------
# disk NAME MAJ:MIN [virtual]; part DISK NAME MAJ:MIN; slave HOLDER SLAVE; loop NAME BACKING_FILE
mk_sys() { rm -rf "$1"; mkdir -p "$1/dev/block" "$1/devices/pci0/block" "$1/devices/virtual/block"; }
disk() {
    local d="${S}/devices/pci0/block/$1"; [[ "${3:-}" == virtual ]] && d="${S}/devices/virtual/block/$1"
    mkdir -p "${d}/slaves" "${d}/holders"; echo "$2" >"${d}/dev"; echo 0 >"${d}/ro"
    ln -s "${d}" "${S}/dev/block/$2"
}
part() {
    local p; p="$(dirpath "$1")/$2"
    mkdir -p "${p}/holders"; echo "$3" >"${p}/dev"; echo 1 >"${p}/partition"; echo 0 >"${p}/ro"
    ln -s "${p}" "${S}/dev/block/$3"
}
dirpath() { realpath "$(find "${S}/devices" -type d -name "$1" | head -n1)"; }
slave() { ln -s "$(dirpath "$2")" "$(dirpath "$1")/slaves/$2"; }
loopdev() { mkdir -p "$(dirpath "$1")/loop"; echo "$2" >"$(dirpath "$1")/loop/backing_file"; }

# --- stubs ---------------------------------------------------------------------
B="${W}/bin"; mkdir -p "${B}"
cat >"${B}/blockdev" <<'EOF'
#!/bin/bash
[[ "$1" == --setro ]] && echo "${2#/dev/}" >>"${T}/marked" && exit 0
exit 1
EOF
cat >"${B}/losetup" <<'EOF'
#!/bin/bash
# losetup --noheadings --raw -O BACK-MAJ:MIN /dev/loopN
grep -m1 "^${@: -1} " "${T}/losetup" | cut -d' ' -f2
EOF
cat >"${B}/findmnt" <<'EOF'
#!/bin/bash
# findmnt -nr -o OPTIONS / | -nr -o MAJ:MIN --mountpoint M | -nvr -o SOURCE -T FILE
args="$*"
case "${args}" in
  *"-o OPTIONS /") cat "${T}/root-opts" 2>/dev/null ;;
  *"--mountpoint "*) grep -m1 "^${@: -1} " "${T}/mounts" | cut -d' ' -f2 ;;
  *"-T "*) f="${@: -1}"; while read -r m src; do [[ "${f}" == "${m}"/* ]] && { echo "${src}"; exit 0; }; done <"${T}/sources"; exit 1 ;;
esac
EOF
cat >"${B}/blkid" <<'EOF'
#!/bin/bash
cat "${T}/label" 2>/dev/null
EOF
cat >"${B}/stat" <<'EOF'
#!/bin/bash
# stat -L -c %t:%T NODE (hex major:minor)
grep -m1 "^${@: -1} " "${T}/nodes" | cut -d' ' -f2
EOF
chmod +x "${B}"/*

run_case() {
    local name="$1" expect="$2"
    export T="${W}/${name}" ; S="${T}/sys"
    : >"${T}/marked"
    PATH="${B}:${PATH}" BLUEFIN_INSTALLER_SYSFS="${S}" BLUEFIN_INSTALLER_CMDLINE="${T}/cmdline" \
        bash "${SCRIPT}" "${T}/medium" 2>"${T}/log" || { echo "FAIL ${name}: script exited $?"; cat "${T}/log"; fail=1; return; }
    local got; got="$(sort "${T}/marked" | tr '\n' ' ')"
    local want; want="$(tr ' ' '\n' <<<"${expect}" | sort | tr '\n' ' ')"
    if [[ "${got}" == "${want}" ]] && ! grep -qx vda "${T}/marked" && cmp -s <(sort "${T}/medium") <(sort "${T}/marked"); then
        echo "PASS ${name}: marked ${got}"
    else
        echo "FAIL ${name}: marked '${got}', expected '${want}'"; fail=1
    fi
    sed 's/^/    /' "${T}/log"
}
new_case() {
    export T="${W}/$1"; S="${T}/sys"; rm -rf "${T}"; mkdir -p "${T}"; mk_sys "${S}"
    echo "BOOT_IMAGE=/boot/vmlinuz quiet rhgb root=live:CDLABEL=titanoboa_boot rd.live.image enforcing=1" >"${T}/cmdline"
    echo "lowerdir=/run/rootfsbase,upperdir=/run/overlayfs,workdir=/run/ovlwork" | sed 's/^/rw,relatime,seclabel,/' >"${T}/root-opts"
    : >"${T}/mounts"; : >"${T}/losetup"; : >"${T}/label"; : >"${T}/nodes"; : >"${T}/sources"
    disk vda 252:0; part vda vda1 252:1     # the install target: never marked
}

# cd -------------------------------------------------------------------------------
new_case cd
disk sr0 11:0; disk loop0 7:0 virtual; loopdev loop0 /run/initramfs/live/LiveOS/squashfs.img
printf '/run/rootfsbase 7:0\n/run/initramfs/live 11:0\n' >"${T}/mounts"
echo "/dev/loop0 11:0" >"${T}/losetup"; echo /dev/sr0 >"${T}/label"; echo "/dev/sr0 b:0" >"${T}/nodes"
run_case cd "loop0 sr0"

# usb (dd'd isohybrid) -----------------------------------------------------------------
new_case usb
disk sda 8:0; part sda sda1 8:1; part sda sda2 8:2; disk loop0 7:0 virtual; loopdev loop0 /run/initramfs/live/LiveOS/squashfs.img
printf '/run/rootfsbase 7:0\n/run/initramfs/live 8:0\n' >"${T}/mounts"
echo "/dev/loop0 8:0" >"${T}/losetup"; printf '/dev/sda\n/dev/sda1\n' >"${T}/label"; printf '/dev/sda 8:0\n/dev/sda1 8:1\n' >"${T}/nodes"
run_case usb "loop0 sda sda1"

# ventoy (normal mode, dm linear over the data partition sda1) --------------------------
new_case ventoy
disk sda 8:0; part sda sda1 8:1; part sda sda2 8:2
disk dm-0 253:0 virtual; slave dm-0 sda1
disk dm-1 253:1 virtual; slave dm-1 sda1          # VentoyPart (exFAT data partition)
disk loop0 7:0 virtual; loopdev loop0 /run/initramfs/live/LiveOS/squashfs.img
printf '/run/rootfsbase 7:0\n/run/initramfs/live 253:0\n' >"${T}/mounts"
echo "/dev/loop0 253:0" >"${T}/losetup"; echo /dev/ventoy >"${T}/label"; echo "/dev/ventoy fd:0" >"${T}/nodes"
run_case ventoy "loop0 dm-0 sda1 sda"

# ventoy-loop (dm over two loops, the ISO a file on the exFAT partition) -------------------
new_case ventoy-loop
disk sda 8:0; part sda sda1 8:1; part sda sda2 8:2
disk loop1 7:1 virtual; loopdev loop1 /ventoy/isoheader.bin
disk loop2 7:2 virtual; loopdev loop2 /ventoy/tmpmnt/bluefin-lts.iso
disk dm-0 253:0 virtual; slave dm-0 loop1; slave dm-0 loop2
disk loop0 7:0 virtual; loopdev loop0 /run/initramfs/live/LiveOS/squashfs.img
printf '/run/rootfsbase 7:0\n/run/initramfs/live 253:0\n' >"${T}/mounts"
printf '/dev/loop0 253:0\n/dev/loop1 0:1\n/dev/loop2 8:1\n' >"${T}/losetup"
echo /dev/ventoy >"${T}/label"; echo "/dev/ventoy fd:0" >"${T}/nodes"
run_case ventoy-loop "loop0 dm-0 loop1 loop2 sda1 sda"

# isoscan (dracut iso-scan/filename=, ISO file on ext4) ------------------------------------
new_case isoscan
disk sdb 8:16; part sdb sdb1 8:17
disk loop1 7:1 virtual; loopdev loop1 /run/initramfs/isoscan/bluefin-lts.iso
disk loop0 7:0 virtual; loopdev loop0 /run/initramfs/live/LiveOS/squashfs.img
printf '/run/rootfsbase 7:0\n/run/initramfs/live 7:1\n/run/initramfs/isoscan 8:17\n' >"${T}/mounts"
printf '/dev/loop0 7:1\n/dev/loop1 8:17\n' >"${T}/losetup"
echo /dev/loop1 >"${T}/label"; echo "/dev/loop1 7:1" >"${T}/nodes"
run_case isoscan "loop0 loop1 sdb1 sdb"

# btrfs (anonymous st_dev: fall back to the filesystem's source) ---------------------------
new_case btrfs
disk nvme1n1 259:0; part nvme1n1 nvme1n1p1 259:1; part nvme1n1 nvme1n1p2 259:2
mkdir -p "${T}/mnt/isos"; : >"${T}/mnt/isos/bluefin-lts.iso"
disk loop1 7:1 virtual; loopdev loop1 "${T}/mnt/isos/bluefin-lts.iso"
disk loop0 7:0 virtual; loopdev loop0 /run/initramfs/live/LiveOS/squashfs.img
printf '/run/rootfsbase 7:0\n/run/initramfs/live 7:1\n' >"${T}/mounts"
printf '/dev/loop0 7:1\n/dev/loop1 0:45\n' >"${T}/losetup"
echo "${T}/mnt /dev/nvme1n1p2" >"${T}/sources"; echo "/dev/nvme1n1p2 103:2" >"${T}/nodes"
# 0x103:0x2 = 259:2
run_case btrfs "loop0 loop1 nvme1n1p2 nvme1n1"

# An earlier setro_chain resolved the label's node by name (realpath, then
# /sys/class/block/<name>). Ventoy's /dev/ventoy is a node made with mknod by its
# initrd hook (hook/rhel7/ventoy-inotifyd-hook.sh), not a kernel name, so
# /sys/class/block/ventoy never exists and nothing was marked. The walk above
# goes by MAJ:MIN (stat), so /dev/ventoy resolves to 253:0 = dm-0.
exit "${fail}"
