#!/usr/bin/env bash
# Rootless check of bluefin-sysinstall-post's "Language, keyboard and
# timezone" block: run it inside an LTS image (its matchpathcon, setfattr and
# SELinux file_contexts) against a fake live /etc, shaped as systemd-localed
# and timedated write it after gnome-setup's language and keyboard pages, and
# a fake copied deployment without any of the files (as the image ships).
# Checks contents (byte for byte), mode, owner, the labels the deployment's
# policy gives the final paths, the /etc/localtime link, no temporary files
# left, a second run over existing files, a live session with nothing set
# (target untouched), the live ISO's own state (only an absolute UTC
# /etc/localtime link) and that malformed live files fail the install.
#
# Usage: locale-copy.sh [LTS_IMAGE]
#   The container runs with --security-opt label=disable so the block can set
#   security.selinux on files in the container's own storage.
set -euo pipefail
IMG="${1:-ghcr.io/ublue-os/bluefin:lts}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POST="${HERE}/../../iso_files/lts-gnome-setup/usr/libexec/bluefin-sysinstall-post"
block="$(sed -n '/^# --- Language, keyboard and timezone/,/^# --- System Flatpaks/p' "${POST}" | sed '$d')"
[[ -n "${block}" ]] || { echo "locale block not found in ${POST}" >&2; exit 1; }

{ printf '%s\n' "${block}"; } | podman run --rm -i --network=none --security-opt label=disable "${IMG}" bash -c '
cat >/block.sh
set -euo pipefail
log() { printf "==> %s\n" "$*"; }
fail() { printf "ERROR: %s\n" "$*" >&2; exit 1; }
fc=/etc/selinux/targeted/contexts/files/file_contexts
D=/t/ostree/deploy/default/deploy/0123abcd.0
mkdeploy() {
    rm -rf /t
    mkdir -p "$D/etc" "$D/usr/share/zoneinfo/Europe"
    cp -a /usr/share/zoneinfo/Europe/Berlin "$D/usr/share/zoneinfo/Europe/"
}
label() { getfattr -h --absolute-names --only-values -n security.selinux "$1" | tr -d "\0"; }
check() { # path mode type
    local m t
    m="$(stat -c "%a %u:%g" "$1")"; t="$(label "$1" | cut -d: -f3)"
    [[ "$m" == "$2" && "$t" == "$3" ]] || fail "$1: $m $t, want $2 $3"
    printf "ok   %-45s %s %s\n" "${1#"$D"}" "$m" "$(label "$1")"
}
run() { ( deployments=("$D"); . /block.sh ); }

echo "### 1: Deutsch picked live (locale, VC and X11 keymap, timezone set)"
L=/live/etc; mkdir -p "$L/X11/xorg.conf.d"
printf "LANG=de_DE.UTF-8\n" >"$L/locale.conf"
printf "KEYMAP=de\nFONT=eurlatgr\n" >"$L/vconsole.conf"
cat >"$L/X11/xorg.conf.d/00-keyboard.conf" <<EOF
# Written by systemd-localed(8), read by systemd-localed and Xorg. It'"'"'s
# probably wise not to edit this file manually. Use localectl(1) to
# update this file.
Section "InputClass"
        Identifier "system-keyboard"
        MatchIsKeyboard "on"
        Option "XkbLayout" "de"
EndSection
EOF
ln -s ../usr/share/zoneinfo/Europe/Berlin "$L/localtime"
mkdeploy
BLUEFIN_INSTALLER_LIVE_ETC=$L run
for f in locale.conf vconsole.conf X11/xorg.conf.d/00-keyboard.conf; do cmp "$L/$f" "$D/etc/$f"; done
echo "contents identical to the live files"
check "$D/etc/locale.conf" "644 0:0" locale_t
check "$D/etc/vconsole.conf" "644 0:0" locale_t
check "$D/etc/X11" "755 0:0" "$(matchpathcon -n -m dir -f $fc /etc/X11 | cut -d: -f3)"
check "$D/etc/X11/xorg.conf.d" "755 0:0" xserver_etc_t
check "$D/etc/X11/xorg.conf.d/00-keyboard.conf" "644 0:0" xserver_etc_t
[[ "$(readlink "$D/etc/localtime")" == ../usr/share/zoneinfo/Europe/Berlin ]] || fail "localtime link"
[[ -f "$D/etc/localtime" ]] || fail "localtime does not resolve"
check "$D/etc/localtime" "777 0:0" locale_t
[[ -z "$(find /t -name ".bluefin-*")" ]] || fail "temporary file left: $(find /t -name ".bluefin-*")"
echo "no temporary files left"
echo "matchpathcon of the same paths for reference:"
matchpathcon -f $fc /etc/locale.conf /etc/vconsole.conf /etc/X11/xorg.conf.d/00-keyboard.conf
matchpathcon -m lnk_file -f $fc /etc/localtime

echo "### 2: second run over existing files (en_US now), replaces them"
printf "LANG=en_US.UTF-8\n" >"$L/locale.conf"
printf "KEYMAP=us\n" >"$L/vconsole.conf"
sed -i s/\"de\"/\"us\"/ "$L/X11/xorg.conf.d/00-keyboard.conf"
BLUEFIN_INSTALLER_LIVE_ETC=$L run
for f in locale.conf vconsole.conf X11/xorg.conf.d/00-keyboard.conf; do cmp "$L/$f" "$D/etc/$f"; done
check "$D/etc/locale.conf" "644 0:0" locale_t
[[ -z "$(find /t -name ".bluefin-*")" ]] || fail "temporary file left"
echo "replaced, identical"

echo "### 3: nothing set in the live session"
mkdeploy; mkdir -p /empty/etc
BLUEFIN_INSTALLER_LIVE_ETC=/empty/etc run
[[ -z "$(ls -A "$D/etc")" ]] || fail "target /etc changed: $(ls -A "$D/etc")"
echo "target /etc untouched"

echo "### 3b: the live ISO as booted: only /etc/localtime -> /usr/share/zoneinfo/UTC (absolute)"
mkdeploy; cp -a /usr/share/zoneinfo/UTC "$D/usr/share/zoneinfo/"; mkdir -p /iso/etc
ln -s /usr/share/zoneinfo/UTC /iso/etc/localtime
BLUEFIN_INSTALLER_LIVE_ETC=/iso/etc run
[[ "$(ls -A "$D/etc")" == localtime ]] || fail "target /etc: $(ls -A "$D/etc")"
[[ "$(readlink "$D/etc/localtime")" == ../usr/share/zoneinfo/UTC ]] || fail "UTC link: $(readlink "$D/etc/localtime")"
check "$D/etc/localtime" "777 0:0" locale_t
echo "UTC copied as the relative link, nothing else written"

echo "### 4: malformed live files fail the install"
for bad in "locale.conf:garbage line" "vconsole.conf:KEYMAP=de\n\$(reboot)" "locale.conf:"; do
    mkdeploy; rm -rf /bad; mkdir -p /bad/etc
    printf "${bad#*:}\n" >"/bad/etc/${bad%%:*}"
    if BLUEFIN_INSTALLER_LIVE_ETC=/bad/etc run 2>/tmp/err; then fail "accepted ${bad}"; fi
    echo "refused ${bad%%:*} \"${bad#*:}\": $(cat /tmp/err)"
done
mkdeploy; rm -rf /bad; mkdir -p /bad/etc; cp /usr/share/zoneinfo/UTC /bad/etc/localtime
if BLUEFIN_INSTALLER_LIVE_ETC=/bad/etc run 2>/tmp/err; then fail "accepted a regular localtime"; fi
echo "refused a regular /etc/localtime: $(cat /tmp/err)"
mkdeploy; rm -rf /bad; mkdir -p /bad/etc; ln -s /tmp/x /bad/etc/localtime
if BLUEFIN_INSTALLER_LIVE_ETC=/bad/etc run 2>/tmp/err; then fail "accepted a non-zoneinfo localtime"; fi
echo "refused localtime -> /tmp/x: $(cat /tmp/err)"
mkdeploy; rm -rf /bad; mkdir -p /bad/etc; ln -s ../usr/share/zoneinfo/Asia/Tokyo /bad/etc/localtime
if BLUEFIN_INSTALLER_LIVE_ETC=/bad/etc run 2>/tmp/err; then fail "accepted a zone missing from the deployment"; fi
echo "refused a zone missing from the deployment: $(cat /tmp/err)"
echo "PASS: locale, keymaps and timezone copied with mode, owner and labels from the deployment policy"
'
