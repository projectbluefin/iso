#!/usr/bin/env bash
# Rootless tests for the system Flatpak space check.
#
# A. The old sizing (du -x) and the new one, on a real overlay mounted in a user
#    namespace (tmpfs lower, tmpfs upper: two filesystems, like squashfs +
#    tmpfs on the live ISO): `du -sxB1` on the merged tree skips every file
#    from the lower layer; `du -sB1` and bluefin-installer-flatpak-size see
#    them. The tree has hard links (as flatpak's repo/objects and deployed
#    checkouts do) and many small files.
# B. "Fail early": bluefin-installer-definitions with
#    BLUEFIN_INSTALLER_ROOT_EXTRA_BYTES gives the root SizeMinBytes=, and the
#    side-built systemd-repart (hanthor/systemd 04591afb, what
#    systemd-sysinstall dry-runs per disk to set "fit") refuses a fake target
#    disk too small for root + Flatpaks, while definitions without it accepted it;
#    a big enough disk still fits.
#
# Usage: SYSINSTALL_TREE=dir tests/lts-gnome-setup/flatpak-space.sh WORKDIR [LTS_IMAGE]
#   SYSINSTALL_TREE  extracted payload/sysinstall.tar (holds usr/libexec/bluefin-sysinstall)
set -euo pipefail
W="${1:?workdir}"
IMG="${2:-ghcr.io/ublue-os/bluefin:lts}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
M="$(cd "${HERE}/../.." && pwd)"
SI="${SYSINSTALL_TREE:?SYSINSTALL_TREE=dir holding usr/libexec/bluefin-sysinstall}"
SIZE="${HERE}/../../iso_files/lts-gnome-setup/usr/libexec/bluefin-installer-flatpak-size"
mkdir -p "${W}"; W="$(realpath "${W}")"
fail=0

echo "=== A. sizing on an overlay (LTS image's GNU coreutils, rootless podman + CAP_SYS_ADMIN in its user namespace)"
if ! podman run --rm -i --network=none --cap-add SYS_ADMIN --security-opt label=disable \
        -v "${SIZE}:/size:ro" "${IMG}" bash -euo pipefail -s <<'EOF'
L=/lower; X=/upperfs; T=/merged
mkdir -p "${L}" "${X}" "${T}"
mount -t tmpfs lower "${L}"; mount -t tmpfs upper "${X}"
mkdir -p "${L}/repo/objects/ab" "${L}/app/org.example.App/x86_64/stable/active/files/share" "${L}/runtime"
for i in $(seq 1 400); do printf 'object %s\n' "${i}" >"${L}/repo/objects/ab/${i}.file"; done
head -c $((3 << 20)) /dev/zero | tr '\0' x >"${L}/repo/objects/ab/big.file"
for i in $(seq 1 400); do ln "${L}/repo/objects/ab/${i}.file" "${L}/app/org.example.App/x86_64/stable/active/files/share/${i}"; done
ln "${L}/repo/objects/ab/big.file" "${L}/app/org.example.App/x86_64/stable/active/files/big"
mkdir -p "${X}/up" "${X}/work"
mount -t overlay overlay -o "lowerdir=${L},upperdir=${X}/up,workdir=${X}/work" "${T}"
echo "$(du --version | head -1); merged tree: $(find "${T}" -type f | wc -l) file paths, $(find "${T}" -type f -printf '%D:%i\n' | sort -u | wc -l) inodes, $(find "${T}" -type d | wc -l) dirs"
echo "st_dev of a directory vs a file in the merged tree: $(stat -c %d "${T}/repo") vs $(stat -c %d "${T}/repo/objects/ab/1.file")"
dx="$(du -sxB1 "${T}" | cut -f1)"; d="$(du -sB1 "${T}" | cut -f1)"; s="$(bash /size "${T}")"
echo "du -sxB1 (old):                 ${dx}"
echo "du -sB1:                        ${d}"
echo "bluefin-installer-flatpak-size: ${s}  (inodes once, 4 KiB blocks, + 4 KiB per directory)"
expect=$(( 400 * 4096 + (3 << 20) + $(find "${T}" -type d | wc -l) * 4096 ))
echo "expected:                       ${expect}"
if [[ "${s}" == "${expect}" ]] && (( dx < s / 10 )); then echo "PASS A: du -x misses the lower layer, the new size counts it"; else echo "FAIL A"; exit 1; fi
EOF
then fail=1; fi

echo
echo "=== B. too-small target refused by repart's dry run"
cd "${W}"
rm -f payload.raw esp.img boot.img root.img small.raw big.raw
root_bytes=$((2 * 1024 * 1024 * 1024))
truncate -s "$(python3 "${M}/hack/lts-gnome-setup/medium.py" image-size x86_64 "${root_bytes}")" payload.raw
python3 "${M}/hack/lts-gnome-setup/medium.py" layout x86_64 "${root_bytes}" | sfdisk --quiet payload.raw
read -r esp_sz boot_sz root_sz < <(sfdisk --json payload.raw | python3 -c '
import json,sys; t=json.load(sys.stdin)["partitiontable"]; s=t.get("sectorsize",512)
p={x["name"]:x["size"]*s for x in t["partitions"]}; print(p["EFI-SYSTEM"],p["boot"],p["root"])')
truncate -s "${esp_sz}" esp.img; truncate -s "${boot_sz}" boot.img; truncate -s "${root_sz}" root.img
sed 's/^\[\[ -b "\${src}" \]\] ||.*$/:/; s/^udevadm settle.*$/:/' \
    "${M}/iso_files/lts-gnome-setup/usr/libexec/bluefin-installer-definitions" >gen.sh
flatpaks=$((3 * 1024 * 1024 * 1024))       # stands in for the recorded flatpak-bytes
extra=$(( flatpaks + (1 << 30) ))          # + 1 GiB, as bluefin-installer-live does
bash gen.sh "${W}/payload.raw" "${W}/defs-old" "${W}/defs-old-plain" >/dev/null
BLUEFIN_INSTALLER_ROOT_EXTRA_BYTES="${extra}" bash gen.sh "${W}/payload.raw" "${W}/defs" "${W}/defs-plain"
for d in defs defs-plain defs-old defs-old-plain; do
    sed -i -e "s|^CopyBlocks=${W}/payload.raw2$|CopyBlocks=/w/esp.img|" \
           -e "s|^CopyBlocks=${W}/payload.raw3$|CopyBlocks=/w/boot.img|" \
           -e "s|^CopyBlocks=${W}/payload.raw4$|CopyBlocks=/w/root.img|" "${W}/${d}"/*.conf
done
small=$(( esp_sz + boot_sz + root_sz + (1 << 30) ))   # holds the copy, not the Flatpaks
big=$(( esp_sz + boot_sz + root_sz + extra + (64 << 20) ))
truncate -s "${small}" small.raw; truncate -s "${big}" big.raw
echo "payload root ${root_sz}, ESP ${esp_sz}, /boot ${boot_sz}; Flatpaks ${flatpaks} + 1 GiB -> root SizeMinBytes=$(( root_sz + extra ))"
echo "small target ${small} bytes ($(( small >> 20 )) MiB), big target ${big} bytes ($(( big >> 20 )) MiB)"
repart() { # DEFS TARGET -> exit code, output in repart-DEFS-TARGET.txt
    podman run --rm --network=none --security-opt label=disable -v "${W}:/w" -w /w \
        -v "${SI}/usr/libexec/bluefin-sysinstall:/usr/libexec/bluefin-sysinstall:ro" \
        -v "${SI}/usr/lib64/bluefin-sysinstall:/usr/lib64/bluefin-sysinstall:ro" "${IMG}" \
        /usr/libexec/bluefin-sysinstall/systemd-repart --dry-run=yes --empty=force --no-pager \
        --definitions="/w/$1" --json=short "/w/$2" >"repart-$1-${2%.raw}.txt" 2>&1
}
check() { # DEFS TARGET WANT(ok|refused)
    local rc=0; repart "$1" "$2" || rc=$?
    local got=ok; [[ ${rc} -eq 0 ]] || got=refused
    printf '%-14s on %-9s -> %-7s (rc %s, want %s): %s\n' "$1" "$2" "${got}" "${rc}" "$3" \
        "$(grep -v '^\[' "repart-$1-${2%.raw}.txt" | grep -iE 'small|fit|space|refus|minimal' | head -1)"
    [[ "${got}" == "$3" ]] || fail=1
}
check defs-old-plain small.raw ok       # old: accepted, Flatpak copy would fail late
check defs-plain     small.raw refused
check defs           small.raw refused
check defs-plain     big.raw   ok
check defs           big.raw   ok
cat defs/*.conf | grep -A6 "$(printf 'Type=4f68bce3')" | sed 's/^/    root def: /'

echo
echo "=== C. the same dry run over Varlink (io.systemd.Repart.Run, as systemd-sysinstall calls it per disk)"
podman run --rm --network=none --security-opt label=disable -v "${W}:/w" -w /w \
    -v "${SI}/usr/libexec/bluefin-sysinstall:/usr/libexec/bluefin-sysinstall:ro" \
    -v "${SI}/usr/lib64/bluefin-sysinstall:/usr/lib64/bluefin-sysinstall:ro" "${IMG}" bash -c '
for d in defs-old-plain defs-plain defs; do
    echo "--- ${d} on small.raw"
    varlinkctl call --more --json=short exec:/usr/libexec/bluefin-sysinstall/systemd-repart io.systemd.Repart.Run \
        "{\"node\":\"/w/small.raw\",\"empty\":\"force\",\"dryRun\":true,\"definitions\":[\"/w/${d}\"]}" 2>&1 | tail -2
done' | tee varlink.txt
grep -A1 -- '--- defs-plain on' varlink.txt | grep -q 'io.systemd.Repart.DiskTooSmall' &&
    grep -A1 -- '--- defs on' varlink.txt | grep -q 'io.systemd.Repart.DiskTooSmall' &&
    ! grep -A1 -- '--- defs-old-plain on' varlink.txt | grep -q 'DiskTooSmall' || fail=1
echo "(systemd-sysinstall maps io.systemd.Repart.DiskTooSmall to fit=disk-too-small, sysinstall.c:620-625;"
echo " gnome-setup shows it as DiskStatus::TooSmall, which DiskStatus::usable() rejects: models/disk/disk.rs)"
[[ ${fail} -eq 0 ]] && echo "PASS (A, B, C)" || echo "FAIL"
exit "${fail}"
