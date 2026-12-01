#!/usr/bin/env bash
# Side-build the installer pieces on CentOS Stream 10 (rootless podman is
# enough) and export them for iso_files/configure_lts_iso_gnome_setup.sh:
#   payload/sysinstall.tar   hack/lts-gnome-setup/Containerfile stage "sysinstall"
#                            (hanthor/systemd 04591afb: systemd-sysinstall,
#                            -repart, -cryptenroll, libsystemd-shared tag
#                            bluefin-sysinstall, polkit actions)
#   payload/gnome-setup.tar  stage "gnome-setup" (hanthor/gnome-setup dac255e
#                            + patches/gnome-setup/0001-0005, blueprint-compiler,
#                            GNOME 50 COPR -devel)
# Both hold out/usr/... . Builds run one after the other (one heavy build at a
# time). Network: CS10 mirrors, CRB, EPEL, COPR, github.com, gitlab.gnome.org,
# crates.io.
#
# Usage: [STAGES="sysinstall gnome-setup"] hack/lts-gnome-setup/build-payload.sh [LOG_DIR]
#   STAGES  which tarballs to rebuild (default both); SHA256SUMS always
#           covers both tarballs as they are on disk afterwards.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG="${1:-${HERE}/payload}"
mkdir -p "${HERE}/payload" "${LOG}"
read -r -a stages <<<"${STAGES:-sysinstall gnome-setup}"
for stage in "${stages[@]}"; do
    [[ "${stage}" == sysinstall || "${stage}" == gnome-setup ]] || { echo "unknown stage ${stage}" >&2; exit 1; }
    tag="localhost/lts-gnome-setup-${stage}-build"
    (cd "${HERE}" && podman build --target "${stage}" -f Containerfile -t "${tag}" .) 2>&1 | tee "${LOG}/build-${stage}.log"
    c="$(podman create "${tag}" true)"
    podman cp "${c}:/out" - >"${HERE}/payload/${stage}.tar"
    podman rm "${c}" >/dev/null
done
(cd "${HERE}/payload" && sha256sum sysinstall.tar gnome-setup.tar | tee SHA256SUMS)
