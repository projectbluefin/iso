#!/usr/bin/env bash

set -eoux pipefail

IMAGE_INFO="$(cat /usr/share/ublue-os/image-info.json)"
IMAGE_TAG="$(jq -c -r '."image-tag"' <<<"$IMAGE_INFO")"
IMAGE_REF="$(jq -c -r '."image-ref"' <<<"$IMAGE_INFO")"
IMAGE_REF="${IMAGE_REF##*://}"
# sbkey='https://github.com/ublue-os/akmods/raw/main/certs/public_key.der'

# Configure Live Environment

# Setup dock
tee /usr/share/glib-2.0/schemas/zz2-org.gnome.shell.gschema.override <<EOF
[org.gnome.shell]
welcome-dialog-last-shown-version='4294967295'
favorite-apps = ['anaconda.desktop', 'documentation.desktop', 'discourse.desktop', 'org.mozilla.firefox.desktop', 'org.gnome.Nautilus.desktop']
EOF

# Disable suspend/sleep during live environment and initial setup
# This prevents the system from suspending during installation or first-boot user creation
tee /usr/share/glib-2.0/schemas/zz3-bluefin-installer-power.gschema.override <<EOF
[org.gnome.settings-daemon.plugins.power]
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
sleep-inactive-ac-timeout=0
sleep-inactive-battery-timeout=0

[org.gnome.desktop.session]
idle-delay=uint32 0
EOF

glib-compile-schemas /usr/share/glib-2.0/schemas

systemctl disable rpm-ostree-countme.service
systemctl disable tailscaled.service
systemctl disable bootloader-update.service
# systemctl disable brew-upgrade.timer
# systemctl disable brew-update.timer
# systemctl disable brew-setup.service
systemctl disable rpm-ostreed-automatic.timer
systemctl disable uupd.timer
systemctl disable ublue-system-setup.service
# systemctl disable ublue-guest-user.service
# systemctl disable check-sb-key.service
systemctl --global disable podman-auto-update.timer
systemctl --global disable ublue-user-setup.service

# HACK for https://bugzilla.redhat.com/show_bug.cgi?id=2433186
rpm --erase --nodeps --justdb generic-logos
dnf download centos-logos
rpm -i --justdb centos-logos*.rpm

# Configure Anaconda

# remove anaconda-liveinst to be replaced with anaconda-live
dnf remove -y anaconda-liveinst

# Install Anaconda, Webui if >= F42
SPECS=(
    "libblockdev"
    "libblockdev-lvm"
    "libblockdev-dm"
    "anaconda"
    "anaconda-live"
    "anaconda-webui"
    "anaconda-webui"
    "firefox"
    "openssh-server"
)

dnf copr enable -y jreilly1821/anaconda-webui

dnf install -y --nobest --allowerasing "${SPECS[@]}"

rpm --erase --nodeps --justdb centos-logos

# HOTFIX: anaconda-webui 49 (the COPR build) stores the raw D-Bus variant {t, v}
# when the Timezone property changes, so picking a timezone on the Date & Time
# page makes the review screen crash with "Minified React error #31 ... object
# with keys {t, v}". Backport the one-line upstream fix (rhinstaller/anaconda-webui#993,
# released in 50). Skipped automatically once the COPR ships a fixed webui.
webui_js=/usr/share/cockpit/anaconda-webui/index.js.gz
webui_tmp="$(mktemp)"
zcat "${webui_js}" >"${webui_tmp}"
# Exactly one match is patched, none is skipped, and more than one fails the build.
webui_hits="$({ grep -o '\[1\]\.Timezone}' "${webui_tmp}" || true; } | wc -l)"
if [[ "${webui_hits}" -eq 1 ]]; then
    echo "Patching anaconda-webui timezone handler in $(rpm -q anaconda-webui)"
    sed -i 's/\[1\]\.Timezone}/[1].Timezone.v}/' "${webui_tmp}"
    grep -q '\[1\]\.Timezone\.v}' "${webui_tmp}"
    gzip -9 -n -c "${webui_tmp}" >"${webui_js}"
elif [[ "${webui_hits}" -eq 0 ]]; then
    echo "Skipping anaconda-webui timezone patch, not needed in $(rpm -q anaconda-webui)"
else
    echo "ERROR: ${webui_hits} matches for the anaconda-webui timezone patch in $(rpm -q anaconda-webui), expected 1" >&2
    exit 1
fi
rm -f "${webui_tmp}"

# Fix the wrong dir for webui
sed -i 's|/usr/libexec/webui-desktop|/usr/libexec/anaconda/webui-desktop|g' /bin/liveinst

# HOTFIX: Fix Blivet/Dasbus import error in Anaconda Storage Module. We need to bump Blivet
sed -i "s/from blivet.safe_dbus import SafeDBusError/from dasbus.error import DBusError as SafeDBusError/g" /usr/lib64/python3.12/site-packages/pyanaconda/modules/storage/iscsi/discover.py


# Anaconda Profile Detection

# Bluefin
tee /etc/anaconda/profile.d/bluefin-lts.conf <<'EOF'
# Anaconda configuration file for Bluefin LTS

[Profile]
# Define the profile.
profile_id = bluefin

[Profile Detection]
# Match os-release values
os_id = bluefin-lts

[Network]
default_on_boot = FIRST_WIRED_WITH_LINK

[Bootloader]
efi_dir = centos
menu_auto_hide = True

[Storage]
file_system_type = xfs
default_partitioning =
    /     (min 5 GiB, max 70 GiB)
    /var  (min 5 GiB)

[User Interface]
custom_stylesheet = /usr/share/anaconda/pixmaps/silverblue/fedora-silverblue.css
hidden_spokes =
    NetworkSpoke
    PasswordSpoke
    UserSpoke
hidden_webui_pages =
    anaconda-screen-accounts

[Localization]
use_geolocation = False
EOF

sed -i 's/^ID=.*/ID=bluefin-lts/' /usr/lib/os-release
echo "VARIANT_ID=bluefin-lts" >>/usr/lib/os-release

# Configure
. /etc/os-release
# if [[ "$IMAGE_TAG" =~ gts ]]; then
#     echo "Bluefin ${IMAGE_TAG^^} release $VERSION_ID (${VERSION_CODENAME:=Big Bird})" >/etc/system-release
# else
echo "Bluefin release $VERSION_ID Achillobator" >/etc/system-release
sed -i 's/ANACONDA_PRODUCTVERSION=.*/ANACONDA_PRODUCTVERSION=""/' /usr/{,s}bin/liveinst || true
sed -i 's|^Icon=.*|Icon=/usr/share/pixmaps/fedora-logo-icon.png|' /usr/share/applications/liveinst.desktop || true
sed -i 's| Fedora| Bluefin|' /usr/share/anaconda/gnome/fedora-welcome || true
sed -i 's|Activities|in the dock|' /usr/share/anaconda/gnome/fedora-welcome || true

# Get Artwork
git clone --depth=1 https://github.com/projectbluefin/branding.git /tmp/branding
mkdir -p /usr/share/anaconda/pixmaps/silverblue
cp -r /tmp/branding/anaconda/* /usr/share/anaconda/pixmaps/silverblue/
rm -rf /tmp/branding

# Interactive Kickstart
tee -a /usr/share/anaconda/interactive-defaults.ks <<EOF
ostreecontainer --url=$IMAGE_REF:$IMAGE_TAG --transport=containers-storage --no-signature-verification
%include /usr/share/anaconda/post-scripts/install-configure-upgrade.ks
%include /usr/share/anaconda/post-scripts/install-flatpaks.ks
EOF

# Signed Images
tee /usr/share/anaconda/post-scripts/install-configure-upgrade.ks <<EOF
%post --erroronfail
bootc switch --mutate-in-place --enforce-container-sigpolicy --transport registry $IMAGE_REF:$IMAGE_TAG
%end
EOF

# # Disable Fedora Flatpak
# tee /usr/share/anaconda/post-scripts/disable-fedora-flatpak.ks <<'EOF'
# %post --erroronfail
# systemctl disable flatpak-add-fedora-repos.service
# %end
# EOF

# Install Flatpaks
tee /usr/share/anaconda/post-scripts/install-flatpaks.ks <<'EOF'
%post --erroronfail --nochroot
deployment="$(ostree rev-parse --repo=/mnt/sysimage/ostree/repo ostree/0/1/0)"
target="/mnt/sysimage/ostree/deploy/default/deploy/$deployment.0/var/lib/"
mkdir -p "$target"
rsync -aAXUHKP /var/lib/flatpak "$target"
%end
EOF

# Fetch the Secureboot Public Key
# curl --retry 15 -Lo /etc/sb_pubkey.der "$sbkey"

# # Enroll Secureboot Key
# tee /usr/share/anaconda/post-scripts/secureboot-enroll-key.ks <<'EOF'
# %post --erroronfail --nochroot
# set -oue pipefail

# readonly ENROLLMENT_PASSWORD="universalblue"
# readonly SECUREBOOT_KEY="/etc/sb_pubkey.der"

# if [[ ! -d "/sys/firmware/efi" ]]; then
#     echo "EFI mode not detected. Skipping key enrollment."
#     exit 0
# fi

# if [[ ! -f "$SECUREBOOT_KEY" ]]; then
#     echo "Secure boot key not provided: $SECUREBOOT_KEY"
#     exit 0
# fi

# SYS_ID="$(cat /sys/devices/virtual/dmi/id/product_name)"
# if [[ ":Jupiter:Galileo:" =~ ":$SYS_ID:" ]]; then
#     echo "Steam Deck hardware detected. Skipping key enrollment."
#     exit 0
# fi

# mokutil --timeout -1 || :
# echo -e "$ENROLLMENT_PASSWORD\n$ENROLLMENT_PASSWORD" | mokutil --import "$SECUREBOOT_KEY" || :
# %end
# EOF

sed -i -e "s/Fedora/Bluefin/g" -e "s/CentOS/Bluefin/g" /usr/share/anaconda/gnome/org.fedoraproject.welcome-screen.desktop
