#!/usr/bin/env bash
# LTS gnome-setup ISO, phase A (no VM): prove the install step on the host.
#
#   1. bootc disk.raw of the LTS image (ESP, ext4 /boot, xfs root;
#      bootc install to-filesystem --generic-image --target-imgref
#      ghcr.io/ublue-os/bluefin:lts), via hack/lts-gnome-setup/build-raw-image.sh.
#   2. mksquashfs of disk.raw alone (gzip, titanoboa's default) for its size
#      in the live squashfs.
#   3. losetup -r -P disk.raw; the read-only loop must not be listed by the
#      side-built systemd-repart 263 --list-devices (the one the live ISO
#      runs), while a read-write control loop is. With REPART=host the
#      host's repart is listed too, for reference only (257 does not filter
#      read-only devices; before 257 it has no --list-devices).
#   4. bluefin-installer-definitions on the loop (the live ISO's generator).
#   5. Two install legs into 64 GiB sparse targets (one at a time, disk
#      guard): encrypted (definitions as generated: Encrypt=key-file, no key
#      file = empty passphrase, as in the live session) and unencrypted. Each:
#      systemd-repart CopyBlocks=/dev/loopNpM, then bluefin-sysinstall-post
#      (xfs_repair -n, xfs_admin -U generate, mount, xfs_growfs, UUID rewrites
#      in BLS/grub.cfg/bootuuid.cfg/fstab, crypttab + rd.luks, setfiles) run
#      inside the LTS image (the live session's own tools), then verify.
#
# Must run as root (bootc install, loop devices, dm-crypt, mounts).
# Usage: sudo hack/lts-gnome-setup/phase-a.sh WORKDIR EVIDENCE_DIR
# Environment:
#   SOURCE_IMAGE   default ghcr.io/ublue-os/bluefin:lts (must be in root's podman
#                  storage; see IMPORT_FROM_USER)
#   IMPORT_FROM_USER=<user>  copy SOURCE_IMAGE from that user's rootless store
#                  (no registry pull; costs one image of disk in root's store)
#   TARGET_IMGREF  default ghcr.io/ublue-os/bluefin:lts
#   SYSINSTALL_TAR default hack/lts-gnome-setup/payload/sysinstall.tar
#   REPART         host (default: the host's systemd-repart) | sidebuilt (the
#                  side-built 263 in the LTS image container; WORKDIR and
#                  EVIDENCE_DIR paths in its arguments are mapped to /w and /e;
#                  the host then needs no systemd-repart at all)
#   MIN_FREE_GB    default 15: stop before a step that would leave less free
#   KEEP_DISK_RAW  default 1: keep WORKDIR/disk.raw for build-iso.sh
set -euo pipefail

W="${1:?usage: phase-a.sh WORKDIR EVIDENCE_DIR}"
E="${2:?usage: phase-a.sh WORKDIR EVIDENCE_DIR}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISO_FILES="$(cd "${HERE}/../../iso_files" && pwd)"
SOURCE_IMAGE="${SOURCE_IMAGE:-ghcr.io/ublue-os/bluefin:lts}"
TARGET_IMGREF="${TARGET_IMGREF:-ghcr.io/ublue-os/bluefin:lts}"
SYSINSTALL_TAR="${SYSINSTALL_TAR:-${HERE}/payload/sysinstall.tar}"
REPART="${REPART:-host}"
MIN_FREE_GB="${MIN_FREE_GB:-15}"
KEEP_DISK_RAW="${KEEP_DISK_RAW:-1}"
TARGET_SIZE=64G

[[ ${EUID} -eq 0 ]] || { echo "run as root" >&2; exit 1; }
mkdir -p "${W}" "${E}"
W="$(realpath "${W}")"; E="$(realpath "${E}")"
exec > >(tee -a "${E}/phase-a.log") 2>&1
step() { printf '\n=== %s  %s\n' "$(date -Is)" "$*"; df -h "${W}" | tail -1; }
need_free() { # $1: GB the next step will allocate
    local free; free=$(( $(df -B1G --output=avail "${W}" | tail -1) ))
    if (( free - $1 < MIN_FREE_GB )); then
        echo "STOP: ${free} GB free, next step needs ~$1 GB, floor ${MIN_FREE_GB} GB" >&2; exit 2
    fi
}
loops=()
cleanup() {
    set +e
    for l in "${loops[@]}"; do losetup -d "$l" 2>/dev/null; done
    rm -f "${W}"/target-*.raw "${W}/control.raw" "${W}/disk.raw.sqfs"
    [[ "${KEEP_DISK_RAW}" == 1 ]] || rm -f "${W}/disk.raw"
}
trap cleanup EXIT

step "0. inputs"
uname -a
case "${REPART}" in host|sidebuilt) ;; *) echo "REPART must be host or sidebuilt" >&2; exit 1 ;; esac
if command -v systemd-repart >/dev/null; then
    echo "host $(systemd-repart --version | head -1)"
elif [[ "${REPART}" == host ]]; then
    echo "REPART=host needs systemd-repart on the host (or use REPART=sidebuilt)" >&2; exit 1
fi
# The encrypted leg needs dm-crypt; load it here so a kernel without it
# shows up before the 5-minute disk.raw build.
modprobe dm_crypt 2>/dev/null || echo "NOTE: modprobe dm_crypt failed; the encrypted leg needs dm-crypt"
if [[ -n "${IMPORT_FROM_USER:-}" ]] && ! podman image exists "${SOURCE_IMAGE}"; then
    uid="$(id -u "${IMPORT_FROM_USER}")"
    home="$(getent passwd "${IMPORT_FROM_USER}" | cut -d: -f6)"
    need_free 8
    skopeo copy --preserve-digests \
        "containers-storage:[overlay@${home}/.local/share/containers/storage+/run/user/${uid}/containers]${SOURCE_IMAGE}" \
        "containers-storage:${SOURCE_IMAGE}"
fi
podman image exists "${SOURCE_IMAGE}" || { echo "${SOURCE_IMAGE} is not in root's podman storage (set IMPORT_FROM_USER)" >&2; exit 1; }
podman image inspect "${SOURCE_IMAGE}" --format '{{.Id}} {{.Digest}} {{.Created}} version={{index .Labels "org.opencontainers.image.version"}}' | tee "${E}/source-image.txt"
test -s "${SYSINSTALL_TAR}"
SI="${W}/sysinstall"; rm -rf "${SI}"; mkdir -p "${SI}"; tar -xf "${SYSINSTALL_TAR}" -C "${SI}" --strip-components=1
# The LTS image with the side-built tools and the installer scripts, privileged
# with the host's /dev and udev (losetup/dm/mount), like the live session. The
# scripts go to /installer: /opt is a symlink to var/opt in the image, so crun
# cannot create a mount point under it.
lts() {
    podman run --rm --privileged --network=none --pid=host --security-opt label=disable \
        -v /dev:/dev -v /run/udev:/run/udev -e DM_DISABLE_UDEV=1 \
        -v "${SI}/usr/libexec/bluefin-sysinstall:/usr/libexec/bluefin-sysinstall:ro" \
        -v "${SI}/usr/lib64/bluefin-sysinstall:/usr/lib64/bluefin-sysinstall:ro" \
        -v "${ISO_FILES}/lts-gnome-setup/usr/libexec:/installer:ro" -v "${W}:/w" -v "${E}:/e" \
        "${SOURCE_IMAGE}" bash -euc "$@"
}
# Host path -> path inside lts(): only WORKDIR (/w) and EVIDENCE_DIR (/e) are
# mounted there.
ctr_path() { local a="$1"; a="${a//"${W}"//w}"; printf '%s' "${a//"${E}"//e}"; }
repart() {
    if [[ "${REPART}" == sidebuilt ]]; then
        local args=() a
        for a in "$@"; do args+=("$(ctr_path "$a")"); done
        lts "/usr/libexec/bluefin-sysinstall/systemd-repart $(printf '%q ' "${args[@]}")"
    else
        systemd-repart "$@"
    fi
}

step "1. disk.raw (bootc install to-filesystem)"
if [[ ! -f "${W}/disk.raw" ]]; then
    need_free 22   # measuring pass (~10 GB allocated) + the real image (~10 GB)
    start=$(date +%s)
    LTS_RAW_EVIDENCE="${E}/raw-evidence" \
        "${HERE}/build-raw-image.sh" "${SOURCE_IMAGE}" "${W}/disk.raw" "${TARGET_IMGREF}"
    echo "disk.raw built in $(( $(date +%s) - start ))s" | tee "${E}/disk-raw-seconds.txt"
fi
sha256sum "${W}/disk.raw" | tee "${E}/disk-raw.sha256"
printf '{"source_image": "%s", "source_digest": "%s", "target_imgref": "%s", "apparent_bytes": %s, "allocated_bytes": %s}\n' \
    "${SOURCE_IMAGE}" "$(podman image inspect "${SOURCE_IMAGE}" --format '{{.Digest}}')" "${TARGET_IMGREF}" \
    "$(stat -c %s "${W}/disk.raw")" "$(( $(stat -c %b "${W}/disk.raw") * 512 ))" | tee "${W}/disk.raw.json" "${E}/disk.raw.json"

step "2. mksquashfs disk.raw"
need_free 6
start=$(date +%s)
mksquashfs "${W}/disk.raw" "${W}/disk.raw.sqfs" -noappend -all-root -quiet
printf '{"squashfs_gzip_bytes": %s, "seconds": %s}\n' "$(stat -c %s "${W}/disk.raw.sqfs")" "$(( $(date +%s) - start ))" \
    | tee "${E}/disk-raw-squashfs.json"
rm -f "${W}/disk.raw.sqfs"

step "3. read-only loop and candidate listing"
src="$(losetup --find --show --read-only --partscan "${W}/disk.raw")"; loops+=("${src}")
udevadm settle
echo "payload loop: ${src} ro=$(cat "/sys/class/block/${src##*/}/ro")" | tee "${E}/loop.txt"
[[ "$(cat "/sys/class/block/${src##*/}/ro")" == 1 ]]
lsblk -o NAME,SIZE,RO,TYPE,FSTYPE,LABEL,PARTLABEL,PARTTYPE,UUID "${src}" | tee -a "${E}/loop.txt"
truncate -s 1G "${W}/control.raw"
printf 'label: gpt\n,,L\n' | sfdisk --quiet "${W}/control.raw"
ctl="$(losetup --find --show --partscan "${W}/control.raw")"; loops+=("${ctl}")
udevadm settle
{
    echo "== payload ${src} ro, control ${ctl} rw"
    if [[ "${REPART}" == host ]]; then
        echo "== host systemd-repart --list-devices (reference only)"
        systemd-repart --list-devices || echo "(host systemd-repart --list-devices failed, rc=$?)"
    fi
    echo "== side-built systemd-repart --list-devices"
    lts '/usr/libexec/bluefin-sysinstall/systemd-repart --version | head -1; /usr/libexec/bluefin-sysinstall/systemd-repart --list-devices'
} | tee "${E}/list-devices.txt"
# Only the side-built 263 is judged: the host's repart (257 on an EL10
# builder) lists read-only devices.
sed -n '/^== side-built/,$p' "${E}/list-devices.txt" >"${E}/list-devices-sidebuilt.txt"
grep -q '^== side-built' "${E}/list-devices-sidebuilt.txt" || { echo "FAIL: no side-built repart output" >&2; exit 1; }
if grep -qw "${src}" "${E}/list-devices-sidebuilt.txt"; then echo "FAIL: side-built repart lists the read-only payload loop" >&2; exit 1; fi
grep -qw "${ctl}" "${E}/list-devices-sidebuilt.txt" || echo "NOTE: rw control loop not listed either (filter is not only ro)" | tee -a "${E}/list-devices.txt"
losetup -d "${ctl}"; rm -f "${W}/control.raw"

step "4. definitions"
"${ISO_FILES}/lts-gnome-setup/usr/libexec/bluefin-installer-definitions" "${src}" "${W}/defs" "${W}/defs-plain" | tee "${E}/definitions.txt"
for p in "${src}"p*; do printf '%s %s %s\n' "$p" "$(blkid -p -s TYPE -o value "$p" || true)" "$(blkid -p -s UUID -o value "$p" || true)"; done \
    | tee "${E}/payload-uuids.txt"
mapfile -t old_uuids < <(awk 'NF==3 {print $3}' "${E}/payload-uuids.txt")

leg() { # $1: enc|plain  $2: definitions dir
    local name="$1" defs="$2" tgt tl
    step "5.${name}: repart CopyBlocks -> ${TARGET_SIZE} sparse target"
    # repart with no definitions writes an empty GPT and exits 0.
    compgen -G "${defs}/*.conf" >/dev/null || { echo "FAIL: no definitions in ${defs}" >&2; exit 1; }
    if [[ "${REPART}" == sidebuilt ]]; then
        lts "compgen -G '$(ctr_path "${defs}")/*.conf' >/dev/null" \
            || { echo "FAIL: definitions $(ctr_path "${defs}") not visible to the side-built repart" >&2; exit 1; }
    fi
    need_free 12
    tgt="${W}/target-${name}.raw"
    rm -f "${tgt}"; truncate -s "${TARGET_SIZE}" "${tgt}"
    tl="$(losetup --find --show --partscan "${tgt}")"; loops+=("${tl}")
    local start; start=$(date +%s)
    repart --dry-run=no --empty=require --definitions="${defs}" --json=pretty "${tl}" | tee "${E}/repart-${name}.json"
    python3 -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1])) else 1)' "${E}/repart-${name}.json" \
        || { echo "FAIL: repart created no partitions (${E}/repart-${name}.json)" >&2; exit 1; }
    echo "repart ${name}: $(( $(date +%s) - start ))s" | tee "${E}/repart-${name}-seconds.txt"
    udevadm settle
    sfdisk --dump "${tl}" | tee "${E}/target-${name}-sfdisk.txt"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,PARTLABEL,UUID "${tl}" | tee "${E}/target-${name}-lsblk-before-post.txt"
    du -h "${tgt}" | tee -a "${E}/target-${name}-sfdisk.txt"

    step "5.${name}: bluefin-sysinstall-post (in the LTS image)"
    lts "BLUEFIN_INSTALLER_OFFLINE=1 BLUEFIN_INSTALLER_MEDIUM=${src} BLUEFIN_INSTALLER_NO_EFIVARS=1 \
         BLUEFIN_INSTALLER_LOG=/e/post-${name}.log /installer/bluefin-sysinstall-post ${tl}"
    udevadm settle
    lsblk -o NAME,SIZE,TYPE,FSTYPE,PARTLABEL,UUID "${tl}" | tee "${E}/target-${name}-lsblk-after-post.txt"

    step "5.${name}: verify"
    lts "$(cat <<EOF
tl=${tl}; name=${name}; old="${old_uuids[*]}"
v() { echo "\$*"; }
esp=\$(lsblk -rnpo NAME,PARTTYPE \$tl | awk 'tolower(\$2)=="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"{print \$1}')
boot=\$(lsblk -rnpo NAME,FSTYPE \$tl | awk '\$2=="ext4"{print \$1}')
root=\$(lsblk -rnpo NAME,FSTYPE \$tl | awk '\$2=="xfs"||\$2=="crypto_LUKS"{print \$1}' | head -1)
mkdir -p /m/root /m/boot /m/efi
dev=\$root
if [[ \$(blkid -p -s TYPE -o value \$root) == crypto_LUKS ]]; then
    cryptsetup luksDump \$root | tee /e/target-\$name-luksdump.txt
    python3 - \$root verify-\$\$ <<'PY'
import ctypes, sys
lib = ctypes.CDLL("libcryptsetup.so.12")
lib.crypt_init.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_char_p]
lib.crypt_load.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p]
lib.crypt_activate_by_passphrase.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_uint32]
cd = ctypes.c_void_p()
assert lib.crypt_init(ctypes.byref(cd), sys.argv[1].encode()) >= 0
assert lib.crypt_load(cd, b"LUKS2", None) >= 0
r = lib.crypt_activate_by_passphrase(cd, sys.argv[2].encode(), -1, b"", 0, 0)
assert r >= 0, r
PY
    dev=/dev/mapper/verify-\$\$
fi
mount -o ro \$dev /m/root; mount -o ro \$boot /m/boot; mount -o ro \$esp /m/efi
{
v "== target \$name: ESP=\$esp boot=\$boot root=\$root (fs dev \$dev)"
blkid -p \$esp \$boot \$dev
v "== xfs_info"; xfs_info /m/root
v "== df"; df -h /m/root /m/boot /m/efi
d=\$(ls -d /m/root/ostree/deploy/*/deploy/*.0 | head -1)
v "== deployment \$d"
v "== origin"; cat \$d.origin 2>/dev/null || find \$(dirname \$d) -maxdepth 1 -name '*.origin' -exec cat {} +
v "== ostree admin status"; ostree admin --sysroot=/m/root status || true
v "== ostree refs"; ostree --repo=/m/root/ostree/repo refs || true
v "== BLS entries"; cat /m/boot/loader/entries/*.conf
v "== bootuuid.cfg / grub.cfg on ESP"; for f in /m/efi/EFI/*/bootuuid.cfg /m/efi/EFI/*/grub.cfg; do [[ -f \$f ]] && { echo "-- \$f"; cat \$f; }; done
v "== /boot/grub2 cfgs"; for f in /m/boot/grub2/*.cfg; do [[ -f \$f ]] && { echo "-- \$f"; grep -i -E 'uuid|search' \$f || true; }; done
v "== fstab"; cat \$d/etc/fstab
v "== crypttab"; cat \$d/etc/crypttab 2>/dev/null || echo "(none)"
v "== labels"; for f in \$d/etc/fstab \$d/etc/crypttab /m/boot /m/boot/loader/entries /m/boot/loader/entries/*.conf; do [[ -e \$f ]] && echo "\$f: \$(getfattr --absolute-names --only-values -n security.selinux \$f 2>/dev/null | tr -d '\0')"; done
v "== machine-id: '\$(cat \$d/etc/machine-id 2>/dev/null)'"
v "== stale UUIDs (must be none)"
hits=0
for u in \$old; do
    if grep -rIl -- "\$u" /m/boot/loader /m/boot/grub2 /m/efi/EFI \$d/etc/fstab \$d/etc/crypttab 2>/dev/null; then hits=1; fi
done
[[ \$hits == 0 ]] && echo "none" || { echo "FAIL: payload UUIDs still referenced"; exit 1; }
printf '[origin]\\ncontainer-image-reference=ostree-image-signed:docker://%s\\n' "${TARGET_IMGREF}" | cmp - \$d.origin || { echo "FAIL: origin is not the signed reference bootc switch --mutate-in-place --enforce-container-sigpolicy writes"; exit 1; }
echo "PASS: \$name"
} 2>&1 | tee /e/verify-\$name.txt
umount /m/efi /m/boot /m/root
[[ -e /dev/mapper/verify-\$\$ ]] && cryptsetup close verify-\$\$
grep -q "^PASS: \$name" /e/verify-\$name.txt
EOF
)"
    losetup -d "${tl}"
    rm -f "${tgt}"
}
leg enc "${W}/defs"
leg plain "${W}/defs-plain"

step "done"
echo "Phase A passed. disk.raw kept at ${W}/disk.raw (KEEP_DISK_RAW=${KEEP_DISK_RAW}), provenance ${W}/disk.raw.json"
