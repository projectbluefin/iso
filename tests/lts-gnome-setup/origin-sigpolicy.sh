#!/usr/bin/env bash
# Rootless check that bluefin-sysinstall-post's origin rewrite leaves the same
# file as the production LTS ISO's kickstart %post
#   bootc switch --mutate-in-place --enforce-container-sigpolicy --transport registry IMAGE
# Both run inside the LTS image (its own bootc) against a fake sysroot with
# one deployment whose origin is what `bootc install` wrote for the disk.raw payload
# (ostree-unverified-registry:IMAGE). The files must be byte-identical, with
# the same mode and owner. A second run of the installer's block on the result must not
# change it.
#
# Usage: origin-sigpolicy.sh [LTS_IMAGE] [TARGET_IMGREF]
set -euo pipefail
IMG="${1:-ghcr.io/ublue-os/bluefin:lts}"
REF="${2:-ghcr.io/ublue-os/bluefin:lts}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POST="${HERE}/../../iso_files/lts-gnome-setup/usr/libexec/bluefin-sysinstall-post"
block="$(sed -n '/^# --- Track the signed image/,/^# LTS: grow xfs/p' "${POST}" | sed '$d')"
[[ -n "${block}" ]] || { echo "origin block not found in ${POST}" >&2; exit 1; }
printf '%s\n' "${block}" >"${TMPDIR:-/tmp}/origin-block.$$"
trap 'rm -f "${TMPDIR:-/tmp}/origin-block.$$"' EXIT

podman run --rm --network=none -v "${TMPDIR:-/tmp}/origin-block.$$:/block.sh:ro" \
    -e REF="${REF}" "${IMG}" bash -euo pipefail -c '
mk() { # $1: sysroot
    local d="$1/ostree/deploy/default/deploy"
    mkdir -p "$d/0123abcd.0/etc"
    printf "[origin]\ncontainer-image-reference=ostree-unverified-registry:%s\n" "${REF}" >"$d/0123abcd.0.origin"
}
log() { printf "==> %s\n" "$*"; }
fail() { printf "ERROR: %s\n" "$*" >&2; exit 1; }
bootc --version
# production: bootc acts on the ambient root, so the fake sysroot is /sysroot
mk /sysroot
bootc switch --mutate-in-place --enforce-container-sigpolicy --transport registry "${REF}"
# installer: the block from bluefin-sysinstall-post on a separate copy
mk /t
deployments=(/t/ostree/deploy/default/deploy/0123abcd.0)
. /block.sh
a=/sysroot/ostree/deploy/default/deploy/0123abcd.0.origin
b=/t/ostree/deploy/default/deploy/0123abcd.0.origin
echo "--- bootc:"; od -c "$a"
echo "--- installer:"; od -c "$b"
cmp "$a" "$b"
[[ "$(stat -c "%a %u:%g" "$a")" == "$(stat -c "%a %u:%g" "$b")" ]] || fail "mode/owner differ: $(stat -c "%a %u:%g" "$a") vs $(stat -c "%a %u:%g" "$b")"
echo "identical: $(stat -c "%a %u:%g %s bytes" "$b")"
# idempotent on an already signed origin
cp -p "$b" /b.before
. /block.sh
cmp /b.before "$b"
ls -A /t/ostree/deploy/default/deploy/
[[ "$(find /t/ostree/deploy/default/deploy -name ".bluefin-origin.*" | wc -l)" == 0 ]] || fail "temp file left"
echo "PASS: origin identical to bootc switch --mutate-in-place --enforce-container-sigpolicy"
'
