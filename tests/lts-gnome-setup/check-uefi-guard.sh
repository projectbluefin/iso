#!/usr/bin/env bash
# Regression check for the UEFI-required guard (#94): passes on UEFI,
# refuses with the reason on BIOS, dialog prints its message in dry-run,
# and bluefin-installer-live gates before autostarting gnome-setup.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBEXEC="${HERE}/../../iso_files/lts-gnome-setup/usr/libexec"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT
mkdir -p "${tmp}/efi"
BLUEFIN_EFI_DIR="${tmp}/efi" "${LIBEXEC}/bluefin-installer-uefi-check" \
    || fail "UEFI boot should pass the check"
if BLUEFIN_EFI_DIR="${tmp}/missing" "${LIBEXEC}/bluefin-installer-uefi-check" 2>"${tmp}/err"; then
    fail "BIOS boot (no EFI dir) should fail the check"
fi
grep -q "needs UEFI" "${tmp}/err" || fail "refusal should say UEFI is needed"
grep -q "BIOS" "${tmp}/err" || fail "refusal should name BIOS mode"
out="$(BLUEFIN_UEFI_DIALOG_DRYRUN=1 "${LIBEXEC}/bluefin-installer-uefi-dialog")"
printf '%s' "${out}" | grep -q "needs UEFI" || fail "dialog should explain UEFI is needed"
printf '%s' "${out}" | grep -q "legacy BIOS" || fail "dialog should name legacy BIOS"
live="${LIBEXEC}/bluefin-installer-live"
guard_line="$(grep -n 'bluefin-installer-uefi-check' "${live}" | head -1 | cut -d: -f1)"
setup_line="$(grep -n 'bluefin-gnome-setup.desktop' "${live}" | head -1 | cut -d: -f1)"
[[ -n "${guard_line}" && -n "${setup_line}" && "${guard_line}" -lt "${setup_line}" ]] \
    || fail "uefi-check must run before gnome-setup autostart (guard=${guard_line} setup=${setup_line})"
echo "ok: UEFI guard passes on UEFI, refuses with a dialog on BIOS, gates autostart"
