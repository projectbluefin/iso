#!/usr/bin/env bash
# Build the Bluefin LTS live ISO with gnome-setup
# and the disk.raw payload, built with titanoboa @840217d the way
# projectbluefin/iso builds the LTS ISO (reusable-build-iso-anaconda.yml
# "Build ISO" step; hack/local-iso-build.sh), with iso_files/configure_lts_iso_gnome_setup.sh
# in place of iso_files/configure_lts_iso_anaconda.sh.
#
# Must run as root: titanoboa's checkroot, privileged podman --rootfs, setfiles
# and the loop mount of efiboot.img.
#
# Usage: sudo hack/lts-gnome-setup/build-iso.sh WORKDIR OUTPUT_ISO EVIDENCE_DIR
# Environment:
#   SOURCE_IMAGE    default ghcr.io/ublue-os/bluefin:lts (in root's podman storage;
#                   phase-a.sh IMPORT_FROM_USER copies it there)
#   DISK_RAW        default WORKDIR/disk.raw (phase-a.sh output; disk.raw.json beside it)
#   PAYLOAD_DIR     default hack/lts-gnome-setup/payload (sysinstall.tar, gnome-setup.tar)
#   TITANOBOA_REPO  default https://github.com/ublue-os/titanoboa
#   TITANOBOA_REF   default 840217d97bd0bc9a52466508c54d8dda5c5ba2fd (projectbluefin/iso's pin)
#   EXTRA_KARGS     default enforcing=1 (comma-separated, titanoboa's
#                   @EXTRA_KARGS@; patch 0002 removes the template's
#                   enforcing=0, so this is the only enforcing= on the line)
#   FLATPAKS_FILE   default common: the production LTS ISO's list, made the
#                   way projectbluefin/iso's workflow makes it
#                   (reusable-build-iso-anaconda.yml:173-180 @7220e62: every
#                   *system-flatpaks.Brewfile in projectbluefin/common,
#                   `flatpak "ID"` lines -> IDs) from COMMON_REF, written to
#                   WORKDIR/flatpaks/flatpaks.txt and passed to titanoboa as
#                   its flatpaks_file like the workflow's FLATPAKS_LIST
#                   (:186, :204). titanoboa's rootfs-include-flatpaks installs
#                   them from flathub into the live rootfs's /var/lib/flatpak;
#                   bluefin-sysinstall-post copies that to the target, as the
#                   production kickstart's install-flatpaks.ks does.
#                   NONE: no Flatpaks (the stock :lts image has none and does
#                   not enable flatpak-preinstall). Any other value: a list
#                   file, one Flatpak ID per line.
#   COMMON_REPO     default https://github.com/projectbluefin/common
#   COMMON_REF      default b8a7f67728817db0044772ea979896f10f545e2e (common
#                   main on 2026-11-29; the workflow clones main unpinned, QA's
#                   production-ISO rebuild used this commit, 36 IDs)
#   MIN_FREE_GB     default 15
#   MAX_ISO_BYTES   default 7400000000: the ISO must fit an 8 GB USB stick
#                   (~7.8e9 usable); a bigger ISO fails the build after
#                   iso.txt is written
#
# Deviations from projectbluefin/iso CI, all in a scratch titanoboa checkout
# (titanoboa upstream is not modified): hack/lts-gnome-setup/titanoboa/*.patch, applied
# in order with `git apply` after the pinned commit is checked out (each
# patch file says what it changes and why):
#   0001  pull-if-missing; no rootfs-include-container (the hook also deletes
#         the embed defensively); no ci-delete-image (CI=1 is still set for
#         its disk savings: squashfs mv, rootfs deleted before xorriso); no
#         final `mv ./output.iso {{justfile_dir()}}`, which always fails
#         "same file" because the recipe already runs in the Justfile's
#         directory where the iso recipe wrote output.iso.
#   0002  no enforcing=0 in src/grub.cfg.tmpl (hard-coded ahead of
#         @EXTRA_KARGS@ in every entry).
#   0003  squashfs.img with xz, 1 MiB blocks, x86 BCJ (titanoboa: gzip,
#         128 KiB), so the ISO fits an 8 GB stick (MAX_ISO_BYTES).
#   0004  literal `linux /boot/vmlinuz` and `initrd /boot/initramfs.img` in
#         src/grub.cfg.tmpl instead of ($root)/...: Ventoy's normal mode
#         drops initrd paths containing '$' and then never adds its hook.
#   `set lists` is added with sed, only for just >= 1.55 (as the workflow/QA
#   did; it depends on the builder's just, not on titanoboa).
# The last step reads grub.cfg and the El Torito report back from the ISO
# with xorriso: the host's if it has one, else in titanoboa's builder image
# after `dnf install xorriso`, as titanoboa's own iso recipe does (the image
# ships without it).
set -euo pipefail

W="${1:?usage: build-iso.sh WORKDIR OUTPUT_ISO EVIDENCE_DIR}"
ISO="${2:?usage: build-iso.sh WORKDIR OUTPUT_ISO EVIDENCE_DIR}"
E="${3:?usage: build-iso.sh WORKDIR OUTPUT_ISO EVIDENCE_DIR}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISO_FILES="$(cd "${HERE}/../../iso_files" && pwd)"
SOURCE_IMAGE="${SOURCE_IMAGE:-ghcr.io/ublue-os/bluefin:lts}"
DISK_RAW="${DISK_RAW:-${W}/disk.raw}"
PAYLOAD_DIR="${PAYLOAD_DIR:-${HERE}/payload}"
TITANOBOA_REPO="${TITANOBOA_REPO:-https://github.com/ublue-os/titanoboa}"
TITANOBOA_REF="${TITANOBOA_REF:-840217d97bd0bc9a52466508c54d8dda5c5ba2fd}"
EXTRA_KARGS="${EXTRA_KARGS:-enforcing=1}"
FLATPAKS_FILE="${FLATPAKS_FILE:-common}"
COMMON_REPO="${COMMON_REPO:-https://github.com/projectbluefin/common}"
COMMON_REF="${COMMON_REF:-b8a7f67728817db0044772ea979896f10f545e2e}"
MIN_FREE_GB="${MIN_FREE_GB:-15}"
MAX_ISO_BYTES="${MAX_ISO_BYTES:-7400000000}"

[[ ${EUID} -eq 0 ]] || { echo "run as root (titanoboa checkroot)" >&2; exit 1; }
mkdir -p "${W}" "${E}" "$(dirname "${ISO}")"
W="$(realpath "${W}")"; E="$(realpath "${E}")"; ISO="$(realpath -m "${ISO}")"
exec > >(tee -a "${E}/build-iso.log") 2>&1
need_free() {
    local free; free=$(( $(df -B1G --output=avail "${W}" | tail -1) ))
    if (( free - $1 < MIN_FREE_GB )); then
        echo "STOP: ${free} GB free, the ISO build needs ~$1 GB, floor ${MIN_FREE_GB} GB" >&2; exit 2
    fi
}
echo "=== $(date -Is) build-iso: ${SOURCE_IMAGE} -> ${ISO}"; df -h "${W}" | tail -1
for f in "${DISK_RAW}" "${PAYLOAD_DIR}/sysinstall.tar" "${PAYLOAD_DIR}/gnome-setup.tar" "${ISO_FILES}/configure_lts_iso_gnome_setup.sh"; do
    test -s "$f" || { echo "missing $f" >&2; exit 1; }
done
podman image exists "${SOURCE_IMAGE}" || { echo "${SOURCE_IMAGE} not in root's podman storage" >&2; exit 1; }
podman image inspect "${SOURCE_IMAGE}" --format '{{.Id}} {{.Digest}}' | tee "${E}/iso-source-image.txt"
# rootfs (~7.5 GB) + its disk.raw copy (reflink on btrfs, else ~9 GB) +
# squashfs (~7.5 GB) + ISO (~7.5 GB); baked Flatpaks add an estimated ~4-5 GB
# to the rootfs and ~2 GB each to the squashfs and the ISO.
if [[ "${FLATPAKS_FILE}" =~ ^[Nn][Oo][Nn][Ee]$ ]]; then need_free 30; else need_free 39; fi

if [[ "${FLATPAKS_FILE}" == common ]]; then
    C="${W}/common"
    rm -rf "${C}" "${W}/flatpaks"
    git init -q "${C}"
    git -C "${C}" fetch -q --depth 1 "${COMMON_REPO}" "${COMMON_REF}"
    git -C "${C}" checkout -q FETCH_HEAD
    test "$(git -C "${C}" rev-parse HEAD)" = "${COMMON_REF}"
    mkdir -p "${W}/flatpaks"
    FLATPAKS_FILE="${W}/flatpaks/flatpaks.txt"
    # projectbluefin/iso reusable-build-iso-anaconda.yml:179, verbatim but for
    # the clone path and the output file.
    find "${C}" -iname "*system-flatpaks.Brewfile" -exec cat '{}' ';' | grep -v '#' | grep -F -e "flatpak" | sed 's/flatpak //' | tr -d '"' >"${FLATPAKS_FILE}"
    rm -rf "${C}"
    echo "flatpaks: ${COMMON_REPO} @ ${COMMON_REF}, $(wc -l <"${FLATPAKS_FILE}") IDs" | tee "${E}/flatpaks-source.txt"
fi
if [[ ! "${FLATPAKS_FILE}" =~ ^[Nn][Oo][Nn][Ee]$ ]]; then
    test -s "${FLATPAKS_FILE}" || { echo "empty or missing Flatpak list ${FLATPAKS_FILE}" >&2; exit 1; }
    FLATPAKS_FILE="$(realpath "${FLATPAKS_FILE}")"
    cp "${FLATPAKS_FILE}" "${E}/flatpaks.txt"
fi

T="${W}/titanoboa"
rm -rf "${T}"
git init -q "${T}"
git -C "${T}" fetch -q --depth 1 "${TITANOBOA_REPO}" "${TITANOBOA_REF}"
git -C "${T}" checkout -q FETCH_HEAD
test "$(git -C "${T}" rev-parse HEAD)" = "${TITANOBOA_REF}"
jv="$(just --version | awk '{print $2}')"
if [[ "$(printf '%s\n1.55.0\n' "${jv}" | sort -V | head -1)" == 1.55.0 ]] && ! grep -qx 'set lists' "${T}/Justfile"; then
    sed -i '1i set lists' "${T}/Justfile"
fi
for patch in "${HERE}"/titanoboa/*.patch; do
    git -C "${T}" apply --verbose "${patch}"
done
git -C "${T}" diff | tee "${E}/titanoboa-local-patch.diff"
grep -q 'image exists' "${T}/Justfile"
! grep -q '(rootfs-include-container container_image image)' "${T}/Justfile" || exit 1
! grep -q '(ci-delete-image image)' "${T}/Justfile" || exit 1
! grep -q 'mv ./output.iso' "${T}/Justfile" || exit 1
! grep -q 'enforcing=0' "${T}/src/grub.cfg.tmpl" || exit 1
grep -q 'squashfs.img -all-root -noappend -comp xz -b 1M -Xbcj x86' "${T}/Justfile"
# shellcheck disable=SC2016 # a literal $root
! grep -q '(\$root)' "${T}/src/grub.cfg.tmpl" || exit 1

install -d "${T}/lts-gnome-setup"
cp "${PAYLOAD_DIR}/sysinstall.tar" "${PAYLOAD_DIR}/gnome-setup.tar" "${T}/lts-gnome-setup/"
cp -a "${ISO_FILES}/lts-gnome-setup" "${T}/lts-gnome-setup/src"
cp --reflink=auto "${DISK_RAW}" "${T}/lts-gnome-setup/disk.raw"
[[ -f "$(dirname "${DISK_RAW}")/disk.raw.json" ]] && cp "$(dirname "${DISK_RAW}")/disk.raw.json" "${T}/lts-gnome-setup/"
cp "${ISO_FILES}/configure_lts_iso_gnome_setup.sh" "${T}/hook.sh"

cd "${T}"
start=$(date +%s)
env CI=1 TITANOBOA_BUILDER_DISTRO=centos HOOK_post_rootfs="${T}/hook.sh" \
    just -f "${T}/Justfile" build "${SOURCE_IMAGE}" 1 "${FLATPAKS_FILE}" squashfs "${EXTRA_KARGS}" "${SOURCE_IMAGE}" 1
echo "titanoboa build: $(( $(date +%s) - start ))s" | tee "${E}/iso-build-seconds.txt"
mv "${T}/output.iso" "${ISO}"
rm -rf "${T}/lts-gnome-setup"
{
    echo "path: ${ISO}"
    echo "bytes: $(stat -c %s "${ISO}")"
    echo "size: $(du -h --apparent-size "${ISO}" | cut -f1)"
    echo "sha256: $(sha256sum "${ISO}" | cut -d' ' -f1)"
    echo "titanoboa: ${TITANOBOA_REPO} @ ${TITANOBOA_REF}"
    echo "extra_kargs: ${EXTRA_KARGS}"
    echo "flatpaks_file: ${FLATPAKS_FILE}"
    echo "squashfs: xz, 1M blocks, x86 BCJ (hack/lts-gnome-setup/titanoboa/0003)"
    echo "max_iso_bytes: ${MAX_ISO_BYTES}"
} | tee "${E}/iso.txt"
# What GRUB will boot, from the ISO itself ($1 = the ISO).
# shellcheck disable=SC2016 # expanded by the inner bash, not here
iso_report='set -euo pipefail
d="$(mktemp -d)"
xorriso -indev "$1" -osirrox on -extract /boot/grub/grub.cfg "$d/grub.cfg" 2>/dev/null
cat "$d/grub.cfg"; rm -rf "$d"
xorriso -indev "$1" -report_el_torito plain 2>&1 | tail -20'
if command -v xorriso >/dev/null; then
    bash -c "${iso_report}" iso-report "${ISO}"
else
    podman run --rm -v "$(dirname "${ISO}"):/iso:ro" ghcr.io/hanthor/centos-anaconda-builder:main \
        bash -c "dnf install -y -q xorriso >/dev/null; ${iso_report}" iso-report "/iso/$(basename "${ISO}")"
fi | tee "${E}/iso-grub-and-eltorito.txt"
grep -q 'root=live:CDLABEL=titanoboa_boot' "${E}/iso-grub-and-eltorito.txt"
! grep -q 'enforcing=0' "${E}/iso-grub-and-eltorito.txt" || { echo "enforcing=0 in the ISO's grub.cfg" >&2; exit 1; }
grep -q '^  initrd /boot/initramfs.img$' "${E}/iso-grub-and-eltorito.txt" || { echo "no literal initrd path in the ISO's grub.cfg" >&2; exit 1; }
rm -rf "${T}/work"
iso_bytes="$(stat -c %s "${ISO}")"
(( iso_bytes <= MAX_ISO_BYTES )) || { echo "ISO is ${iso_bytes} bytes, over MAX_ISO_BYTES=${MAX_ISO_BYTES} (8 GB USB stick)" >&2; exit 1; }
echo "ISO ready: ${ISO} (${iso_bytes} bytes, limit ${MAX_ISO_BYTES})"
