#!/usr/bin/env bash
# Rootless smoke test for the LTS gnome-setup ISO's install step, runnable
# without sudo or loop devices (the real run, phase-a.sh, needs root).
#
# 1. Builds a small GPT "payload" file with medium.py's layout (BIOS-BOOT,
#    ESP, /boot, root) and real vfat/ext4/xfs filesystems made by the LTS
#    image's own tools, written at the partition offsets.
# 2. Runs bluefin-installer-definitions' generator logic on the payload's
#    sfdisk JSON (the -b check is bypassed for a regular file).
# 3. Runs the side-built systemd-repart (hanthor/systemd 04591afb) inside the
#    LTS image, unencrypted, with those definitions, except that CopyBlocks=
#    names the per-partition filesystem files (a regular file has no
#    partition nodes without a loop device).
# 4. Checks the target: BIOS-BOOT skipped, ESP and /boot exact size, root
#    grown to the rest, labels/types kept; then the post-install's xfs steps
#    that work on an unmounted file: xfs_repair -n, xfs_admin -U generate.
#
# Usage: rootless-copyblocks.sh WORKDIR [LTS_IMAGE]
set -euo pipefail
W="${1:?workdir}"
IMG="${2:-ghcr.io/ublue-os/bluefin:lts}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
M="$(cd "${HERE}/../.." && pwd)"
SI="${SYSINSTALL_TREE:?SYSINSTALL_TREE=dir holding usr/libexec/bluefin-sysinstall (extracted sysinstall.tar out/)}"
mkdir -p "${W}"; W="$(realpath "${W}")"
cd "${W}"
rm -f payload.raw esp.img boot.img root.img target.raw root-part.img
root_bytes=$((2 * 1024 * 1024 * 1024))
size="$(python3 "${M}/hack/lts-gnome-setup/medium.py" image-size x86_64 "${root_bytes}")"
truncate -s "${size}" payload.raw
python3 "${M}/hack/lts-gnome-setup/medium.py" layout x86_64 "${root_bytes}" | sfdisk --quiet payload.raw
sfdisk --json payload.raw >payload.json
read -r esp_sz boot_sz root_sz < <(python3 -c '
import json,sys; t=json.load(open("payload.json"))["partitiontable"]; s=t.get("sectorsize",512)
p={x["name"]:x["size"]*s for x in t["partitions"]}; print(p["EFI-SYSTEM"],p["boot"],p["root"])')
truncate -s "${esp_sz}" esp.img; truncate -s "${boot_sz}" boot.img; truncate -s "${root_sz}" root.img
run() { podman run --rm --network=none --security-opt label=disable -v "${W}:/w" -w /w \
        -v "${SI}/usr/libexec/bluefin-sysinstall:/usr/libexec/bluefin-sysinstall:ro" \
        -v "${SI}/usr/lib64/bluefin-sysinstall:/usr/lib64/bluefin-sysinstall:ro" "${IMG}" bash -euxc "$1"; }
run 'mkfs.fat -F 32 -n EFI-SYSTEM esp.img >/dev/null; mkfs.ext4 -q -L boot boot.img; mkfs.xfs -q -f -L root root.img
     echo hello >/tmp/hello; blkid esp.img boot.img root.img'
# Lay the filesystems into the payload at their partition offsets.
python3 - <<'PY'
import json
t=json.load(open("payload.json"))["partitiontable"]; s=t.get("sectorsize",512)
src={"EFI-SYSTEM":"esp.img","boot":"boot.img","root":"root.img"}
with open("payload.raw","r+b") as out:
    for p in t["partitions"]:
        f=src.get(p.get("name"))
        if not f: continue
        with open(f,"rb") as i:
            out.seek(p["start"]*s)
            while True:
                b=i.read(1<<20)
                if not b: break
                if b.count(0)==len(b): out.seek(len(b),1)
                else: out.write(b)
PY
# Generator logic on the payload (regular file: bypass the block-device check).
sed 's/^\[\[ -b "\${src}" \]\] ||.*$/:/; s/^udevadm settle.*$/:/' \
    "${M}/iso_files/lts-gnome-setup/usr/libexec/bluefin-installer-definitions" >gen.sh
bash gen.sh "${W}/payload.raw" "${W}/defs" "${W}/defs-plain"
# Point CopyBlocks= at the per-partition files (no partition nodes rootless).
for d in defs defs-plain; do
    sed -i -e "s|^CopyBlocks=${W}/payload.raw2$|CopyBlocks=/w/esp.img|" \
           -e "s|^CopyBlocks=${W}/payload.raw3$|CopyBlocks=/w/boot.img|" \
           -e "s|^CopyBlocks=${W}/payload.raw4$|CopyBlocks=/w/root.img|" "${W}/${d}"/*.conf
done
head -50 defs/*.conf defs-plain/*.conf
truncate -s 16G target.raw
run '/usr/libexec/bluefin-sysinstall/systemd-repart --dry-run=no --empty=require --definitions=/w/defs-plain --json=pretty /w/target.raw' >repart.json
sfdisk --dump target.raw | tee target-sfdisk.txt
sfdisk --json target.raw >target.json
python3 - <<'PY'
import json
s=512
t=json.load(open("target.json"))["partitiontable"]["partitions"]
src={p["name"]:p for p in json.load(open("payload.json"))["partitiontable"]["partitions"]}
assert len(t)==3, f"expected 3 partitions (BIOS-BOOT skipped), got {len(t)}"
for p in t:
    q=src[p["name"]]
    assert p["type"].lower()==q["type"].lower(), p
    if p["name"]!="root": assert p["size"]==q["size"], (p["name"],p["size"],q["size"])
    print(p["name"], p["type"], p["size"]*s, "bytes (payload", q["size"]*s, ")")
root=[p for p in t if p["name"]=="root"][0]
assert root["size"]*s > 14*1024**3, root  # 16G target minus ESP and /boot
open("root-offset","w").write(f'{root["start"]*s} {root["size"]*s}\n')
print("PASS: layout")
PY
read -r off _len <root-offset
dd if=target.raw of=root-part.img bs=1M iflag=skip_bytes,count_bytes skip="${off}" count="${root_sz}" conv=sparse status=none
run 'old=$(blkid -p -s UUID -o value root-part.img); xfs_repair -n root-part.img; xfs_admin -U generate root-part.img;
     new=$(blkid -p -s UUID -o value root-part.img); echo "xfs UUID ${old} -> ${new}"; test -n "$new" -a "$old" != "$new";
     xfs_db -r -c version -c "sb 0" -c "p meta_uuid" -c "p uuid" root-part.img'
echo "PASS: rootless CopyBlocks + xfs re-UUID"
