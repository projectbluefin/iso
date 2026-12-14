#!/usr/bin/env bash
# Static regression check for the live varlink sockets (#99): neither socket
# may ask systemd to create a symlink under /run/varlink/registry — EL10
# policy denies init_t that, AVC-logging every live boot — and both must
# keep their direct ListenStream, which is what gnome-setup connects to.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOCKDIR="${HERE}/../../iso_files/lts-gnome-setup/usr/lib/systemd/system"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

for unit in bluefin-sysinstall.socket bluefin-cryptenroll.socket; do
    f="${SOCKDIR}/${unit}"
    [[ -f "${f}" ]] || fail "${unit} missing"
    if grep -q '^Symlinks=.*/run/varlink/registry' "${f}"; then
        fail "${unit} still creates a /run/varlink/registry symlink (#99)"
    fi
    grep -q '^ListenStream=/run/systemd/io.systemd\.' "${f}" \
        || fail "${unit} lost its ListenStream"
done
echo "ok: live sockets have no varlink registry symlinks, direct streams intact"
