#!/usr/bin/env bash
# Build the install payload of the Bluefin LTS gnome-setup live ISO: a raw disk
# image holding a bootc install of the LTS image, which the live session
# block-copies onto the target disk. Adapted from projectbluefin/utah
# iso/raw/build-raw-image.sh (main @ ded5f05); comments "utah:NN" cite the
# line of that file a block mirrors.
#
# Usage (root): build-raw-image.sh IMAGE OUTPUT_RAW [TARGET_IMGREF]
#
#   IMAGE          the image to install (the published LTS image)
#   OUTPUT_RAW     the raw disk image to write
#   TARGET_IMGREF  what the installed system tracks
#                  (default ghcr.io/ublue-os/bluefin:lts)
#
#   1. `bootc install to-filesystem` the image into OUTPUT_RAW: ESP, a
#      separate ext4 /boot and an xfs root (LTS's default filesystem). The
#      installer encrypts only the root, so GRUB keeps reading an
#      unencrypted /boot (utah:8-11). ostree backend only: LTS does not use
#      bootc's composefs backend (utah:13-18 dropped).
#   2. xfs cannot shrink (Utah's shrink-raw-image.sh uses btrfs resize), so
#      the root is sized up front: a measuring pass installs into a roomy
#      sparse file and reads the root's used bytes, then the real pass
#      installs into a root of `medium.py root-size USED` and a file of
#      `medium.py image-size`. LTS_RAW_ROOT_BYTES skips the measuring pass.
#   3. Leave bootc's boot configuration as installed: the disk is only ever
#      booted after it has been copied to a target, never from removable
#      media, so it gets no live entry and no grubenv default, and shim's
#      fallback stays on the ESP. The entry, grubenv and ESP files are
#      recorded in LTS_RAW_EVIDENCE.
#   4. Label all of /boot from the image's SELinux policy (utah:195-213).
#
# Environment:
#   LTS_RAW_ROOT_BYTES     skip the measuring pass; root partition bytes (MiB multiple)
#   LTS_RAW_MEASURE_SIZE   sparse size of the measuring pass's file (default 64G)
#   LTS_RAW_SSH_PUBKEY     debugging only: root authorized key (bootc --root-ssh-authorized-keys)
#   LTS_RAW_MKFS_XFS_OPTS  extra mkfs.xfs options (e.g. "-l size=256m")
#   LTS_RAW_EVIDENCE       directory for partition table, entries, sizes
set -euo pipefail

IMAGE="${1:?image ref is required}"
OUT="${2:?output raw path is required}"
TARGET_IMGREF="${3:-ghcr.io/ublue-os/bluefin:lts}"
EVIDENCE="${LTS_RAW_EVIDENCE:-$(dirname "${OUT}")/raw-evidence}"
MEASURE_SIZE="${LTS_RAW_MEASURE_SIZE:-64G}"
MKFS_XFS_OPTS="${LTS_RAW_MKFS_XFS_OPTS:-}"
ESP_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ ${EUID} -eq 0 ]] || { echo "run as root (bootc install, loop devices)" >&2; exit 1; }
mkdir -p "$(dirname "${OUT}")" "${EVIDENCE}"
OUT="$(realpath -m "${OUT}")"
data="$(dirname "${OUT}")"
ARCH="$(podman image inspect --format '{{.Architecture}}' "${IMAGE}")"
read -r _ _ _ REMOVABLE < <(python3 "${HERE}/medium.py" efi-names "${ARCH}")
echo "image ${IMAGE} (${ARCH}) -> ${OUT}, target ${TARGET_IMGREF}"

install_args=(--generic-image --target-imgref "${TARGET_IMGREF}")
mapfile -t kargs < <(python3 "${HERE}/medium.py" install-kargs)
[[ ${#kargs[@]} -gt 0 ]] || { echo "medium.py install-kargs printed nothing" >&2; exit 1; }
for karg in "${kargs[@]}"; do install_args+=(--karg "${karg}"); done
volumes=(-v /dev:/dev -v /var/lib/containers:/var/lib/containers -v "${data}:/data")
if [[ -n "${LTS_RAW_SSH_PUBKEY:-}" ]]; then
    install -m 0644 "${LTS_RAW_SSH_PUBKEY}" "${data}/root-key.pub"
    install_args+=(--root-ssh-authorized-keys /data/root-key.pub)
fi

loop="" mnt=""
cleanup() {
    set +e
    if [[ -n "${mnt}" ]]; then
        for m in "${mnt}"/*; do mountpoint -q "$m" && umount "$m"; done
        rm -rf "${mnt}"
    fi
    [[ -n "${loop}" ]] && losetup -d "${loop}"
    rm -f "${data}/root-key.pub"
}
trap cleanup EXIT

# One `bootc install to-filesystem` into FILE with ROOT_BYTES (empty: the rest
# of the file). Leaves ${loop} attached to FILE. utah:64-112.
install_into() {
    local file="$1" size="$2" root_bytes="$3"
    rm -f "${file}"
    truncate -s "${size}" "${file}"
    python3 "${HERE}/medium.py" layout "${ARCH}" ${root_bytes:+"${root_bytes}"} | sfdisk --quiet "${file}"
    loop="$(losetup --find --show --partscan "${file}")"
    udevadm settle
    # Partition numbers differ per arch (no BIOS-BOOT on aarch64): find them by name.
    local esp_p boot_p root_p
    esp_p="$(sfdisk --json "${loop}" | python3 -c 'import json,sys; t=json.load(sys.stdin)["partitiontable"]["partitions"]; print(next(p["node"] for p in t if p.get("name")=="EFI-SYSTEM"))')"
    boot_p="$(sfdisk --json "${loop}" | python3 -c 'import json,sys; t=json.load(sys.stdin)["partitiontable"]["partitions"]; print(next(p["node"] for p in t if p.get("name")=="boot"))')"
    root_p="$(sfdisk --json "${loop}" | python3 -c 'import json,sys; t=json.load(sys.stdin)["partitiontable"]["partitions"]; print(next(p["node"] for p in t if p.get("name")=="root"))')"
    echo "bootc install to-filesystem ${IMAGE} -> ${file} (${size}, root ${root_bytes:-rest})"
    local start; start=$(date +%s)
    # mkfs and mounts run in the image itself, so xfsprogs/e2fsprogs/dosfstools
    # match the installed system (utah:93-109). mkfs.xfs defaults of the
    # image's xfsprogs (reflink, bigtime, inobtcount) are what anaconda gives
    # LTS installs today.
    podman run --rm --privileged --pid=host "${volumes[@]}" \
        --security-opt label=type:unconfined_t \
        -e ESP="${esp_p}" -e BOOT="${boot_p}" -e ROOT="${root_p}" -e MKFS_XFS_OPTS="${MKFS_XFS_OPTS}" \
        "${IMAGE}" bash -euxc '
            mkfs.fat -F 32 -n EFI-SYSTEM "${ESP}" >/dev/null
            mkfs.ext4 -q -L boot "${BOOT}"
            # shellcheck disable=SC2086
            mkfs.xfs -q -f -L root ${MKFS_XFS_OPTS} "${ROOT}"
            mkdir -p /target
            mount "${ROOT}" /target
            mkdir /target/boot
            mount "${BOOT}" /target/boot
            mkdir /target/boot/efi
            mount "${ESP}" /target/boot/efi
            bootc install to-filesystem "$@" /target
            umount -R /target
        ' bash "${install_args[@]}"
    echo "$(( $(date +%s) - start ))" >"${EVIDENCE}/install-seconds-$(basename "${file}").txt"
}

root_bytes="${LTS_RAW_ROOT_BYTES:-}"
if [[ -z "${root_bytes}" ]]; then
    # --- Measuring pass (LTS only; replaces Utah's shrink-raw-image.sh) ------
    measure="${OUT}.measure"
    install_into "${measure}" "${MEASURE_SIZE}" ""
    m="$(mktemp -d)"
    root_node="$(sfdisk --json "${loop}" | python3 -c 'import json,sys; t=json.load(sys.stdin)["partitiontable"]["partitions"]; print(next(p["node"] for p in t if p.get("name")=="root"))')"
    mount -o ro "${root_node}" "${m}"
    used="$(df -B1 --output=used "${m}" | tail -1 | tr -d ' ')"
    du -sxm "${m}"/ostree/repo "${m}"/ostree/deploy/*/deploy "${m}"/ostree/deploy/*/var 2>/dev/null \
        | tee "${EVIDENCE}/measure-du-mib.txt" || true
    umount "${m}"; rmdir "${m}"
    losetup -d "${loop}"; loop=""
    rm -f "${measure}"
    root_bytes="$(python3 "${HERE}/medium.py" root-size "${used}")"
    printf '{"measured_root_used_bytes": %s, "root_partition_bytes": %s}\n' "${used}" "${root_bytes}" \
        | tee "${EVIDENCE}/root-size.json"
fi
image_bytes="$(python3 "${HERE}/medium.py" image-size "${ARCH}" "${root_bytes}")"

# --- The real pass -------------------------------------------------------------
install_into "${OUT}" "${image_bytes}" "${root_bytes}"
sfdisk --dump "${loop}" | tee "${EVIDENCE}/partitions.txt"
blkid "${loop}"p* | tee "${EVIDENCE}/blkid.txt"

esp="" boot="" root=""
for p in "${loop}"p*; do
    ptype="$(blkid -p -s PART_ENTRY_TYPE -o value "$p" | tr '[:upper:]' '[:lower:]')"
    fstype="$(blkid -p -s TYPE -o value "$p" || true)"
    if [[ "${ptype}" == "${ESP_TYPE}" ]]; then esp="$p"
    elif [[ "${fstype}" == ext4 ]]; then boot="$p"
    elif [[ "${fstype}" == xfs ]]; then root="$p"
    fi
done
[[ -n "${esp}" && -n "${boot}" && -n "${root}" ]] || { echo "unexpected layout: esp=${esp} boot=${boot} root=${root}" >&2; exit 1; }
mnt="$(mktemp -d)"
mkdir -p "${mnt}/boot" "${mnt}/efi" "${mnt}/root"
mount "${root}" "${mnt}/root"
mount "${esp}" "${mnt}/efi"
mount "${boot}" "${mnt}/boot"
bootdir="${mnt}/boot"

# Leave bootc's boot configuration as installed (step 3); record it.
mapfile -t entries < <(find "${bootdir}/loader/entries/" -name '*.conf')
[[ ${#entries[@]} -eq 1 ]] || { echo "expected one deployment entry, found ${#entries[@]}" >&2; exit 1; }
cat "${entries[0]}" | tee "${EVIDENCE}/entry-installed.conf"
grep -o 'boot=UUID=[^ ]*\|root=UUID=[^ ]*' "${entries[0]}" | tee "${EVIDENCE}/entry-uuids.txt" || true
grep -av '^#' "${bootdir}/grub2/grubenv" >"${EVIDENCE}/grubenv.txt" 2>/dev/null || true
[[ -f "${bootdir}/bootupd-state.json" ]] && cp "${bootdir}/bootupd-state.json" "${EVIDENCE}/bootupd-state.json"
find "${mnt}/efi" -type f | sed "s|${mnt}/efi||" | sort | tee "${EVIDENCE}/esp-files.txt"
grep -qix "/EFI/BOOT/${REMOVABLE}" "${EVIDENCE}/esp-files.txt" \
    || echo "WARNING: no EFI/BOOT/${REMOVABLE} on the payload ESP" >&2
for f in "${mnt}"/efi/EFI/*/grub.cfg "${mnt}"/efi/EFI/*/bootuuid.cfg "${bootdir}"/grub2/*.cfg; do
    [[ -f "$f" ]] && { echo "== ${f#"${mnt}"/}"; cat "$f"; }
done >"${EVIDENCE}/grub-configs.txt"

# --- SELinux labels on /boot (utah:195-213) -------------------------------------
podman run --rm --privileged --security-opt label=type:unconfined_t \
    -v "${bootdir}:/target/boot" "${IMAGE}" bash -euc '
        . /etc/selinux/config
        setfiles -F -r /target "/etc/selinux/${SELINUXTYPE}/contexts/files/file_contexts" /target/boot
        for d in /target/boot /target/boot/efi /target/boot/loader/entries; do
            if [[ -e "$d" ]]; then
                echo "${d#/target}: $(getfattr --absolute-names --only-values -n security.selinux "$d" | tr -d "\0")"
            fi
        done
    ' | tee "${EVIDENCE}/boot-labels.txt"
grep -q '^/boot: .*:boot_t:' "${EVIDENCE}/boot-labels.txt" \
    || { echo "/boot is not labeled boot_t (boot-labels.txt above)" >&2; exit 1; }

# --- The deployment (utah:215-229, ostree only) ---------------------------------
deployments=("${mnt}"/root/ostree/deploy/*/deploy/*.0)
[[ ${#deployments[@]} -eq 1 && -d "${deployments[0]}/etc" ]] || { echo "expected one ostree deployment, found: ${deployments[*]}" >&2; exit 1; }
d="${deployments[0]}"
cat "$d/etc/fstab" >"${EVIDENCE}/fstab.txt" 2>/dev/null || true
printf '%s\n' "machine-id: '$(cat "$d/etc/machine-id" 2>/dev/null)'" >>"${EVIDENCE}/fstab.txt"
if [[ "${LTS_RAW_DEBUG_SSHD:-0}" == 1 ]]; then
    # LTS disables sshd (build_scripts/40-services.sh); debugging only.
    install -d "$d/etc/systemd/system/multi-user.target.wants"
    ln -sfn /usr/lib/systemd/system/sshd.service "$d/etc/systemd/system/multi-user.target.wants/sshd.service"
fi
find "$d" "$(dirname "$d")" -maxdepth 1 -name '*.origin' -exec cat {} + | tee "${EVIDENCE}/origin.txt"
xfs_info_out="$(xfs_info "${mnt}/root" 2>/dev/null || true)"
printf '%s\n' "${xfs_info_out}" >"${EVIDENCE}/xfs-info.txt"
df -B1 --output=used,size "${mnt}/root" | tee "${EVIDENCE}/root-df.txt"

sync
umount "${mnt}/efi" "${mnt}/boot" "${mnt}/root"

{
    echo "apparent: $(du -h --apparent-size "${OUT}" | cut -f1)"
    echo "allocated: $(du -h "${OUT}" | cut -f1)"
} | tee "${EVIDENCE}/size.txt"
printf '{"raw_apparent_bytes": %s, "raw_allocated_bytes": %s, "root_partition_bytes": %s}\n' \
    "$(du -b --apparent-size "${OUT}" | cut -f1)" "$(( $(du -k "${OUT}" | cut -f1) * 1024 ))" "${root_bytes}" \
    | tee "${EVIDENCE}/medium.json"
echo "Raw image ready: ${OUT}"
