#!/usr/bin/env bash
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "Run as root: sudo bash $0 /path/to/raye-3.0.1-amd64.iso" >&2
    exit 1
fi

SRC_ISO="${1:-}"
if [ -z "${SRC_ISO}" ] || [ ! -f "${SRC_ISO}" ]; then
    echo "Usage: sudo bash $0 /path/to/raye-3.0.1-amd64.iso" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OVERLAY_DIR="${SCRIPT_DIR}/overlay"
WORK_DIR="${SCRIPT_DIR}/work"
ROOTFS="${WORK_DIR}/squashfs-root"
OUT_ISO="${SCRIPT_DIR}/crystal-os-1.0-amd64.iso"
EXPECTED_SHA256="fad7530dbe41145db9b4c3f76744060de402dda37c64649ce00e607e59423116"

cleanup() {
    set +e
    rm -f "${ROOTFS}/usr/sbin/policy-rc.d" 2>/dev/null || true
    for m in dev/pts dev proc sys run; do
        if mountpoint -q "${ROOTFS}/${m}" 2>/dev/null; then
            umount -lf "${ROOTFS}/${m}" 2>/dev/null || true
        fi
    done
    if [ -e "${WORK_DIR}/resolv.conf.bak" ] || [ -L "${WORK_DIR}/resolv.conf.bak" ]; then
        if [ -d "${ROOTFS}/etc" ]; then
            mv -f "${WORK_DIR}/resolv.conf.bak" "${ROOTFS}/etc/resolv.conf" 2>/dev/null || true
        fi
    fi
}
trap cleanup EXIT

echo "=== [1/6] Checking host tools & Raye 3.0.1 ISO ==="
if ! command -v unsquashfs >/dev/null 2>&1 || ! command -v xorriso >/dev/null 2>&1; then
    apt-get update
    apt-get install -y --no-install-recommends squashfs-tools xorriso rsync
fi

ACTUAL_SHA256="$(sha256sum "${SRC_ISO}" | awk '{print $1}')"
if [ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]; then
    echo "NOTE: ISO SHA-256 is ${ACTUAL_SHA256} (expected ${EXPECTED_SHA256})."
    if [ "${SKIP_VERIFY:-0}" != "1" ]; then
        echo "Re-run with SKIP_VERIFY=1 if you want to proceed anyway." >&2
        exit 1
    fi
fi

echo "=== [2/6] Extracting squashfs from Raye Linux 3.0.1 ==="
rm -rf "${WORK_DIR}"
mkdir -p "${WORK_DIR}/out"

SQUASH_ISO_PATH="$(xorriso -indev "${SRC_ISO}" -find / -name '*.squashfs' 2>/dev/null | tr -d "'" | head -n 1)"
if [ -z "${SQUASH_ISO_PATH}" ]; then
    echo "ERROR: Could not find .squashfs inside ${SRC_ISO}" >&2
    exit 1
fi
SQUASH_DIR="$(dirname "${SQUASH_ISO_PATH}")"

xorriso -osirrox on -indev "${SRC_ISO}" \
    -extract "${SQUASH_ISO_PATH}" "${WORK_DIR}/orig.squashfs"

unsquashfs -d "${ROOTFS}" "${WORK_DIR}/orig.squashfs"
rm -f "${WORK_DIR}/orig.squashfs"

echo "=== [3/6] Mounting chroot filesystems ==="
if [ -e "${ROOTFS}/etc/resolv.conf" ] || [ -L "${ROOTFS}/etc/resolv.conf" ]; then
    mv -f "${ROOTFS}/etc/resolv.conf" "${WORK_DIR}/resolv.conf.bak"
fi
cp -L /etc/resolv.conf "${ROOTFS}/etc/resolv.conf"

cat <<'POLICY_EOF' > "${ROOTFS}/usr/sbin/policy-rc.d"
#!/bin/sh
exit 101
POLICY_EOF
chmod 755 "${ROOTFS}/usr/sbin/policy-rc.d"

mount --bind /dev "${ROOTFS}/dev"
mount --bind /dev/pts "${ROOTFS}/dev/pts"
mount -t proc proc "${ROOTFS}/proc"
mount -t sysfs sysfs "${ROOTFS}/sys"
mount --bind /run "${ROOTFS}/run"

echo "=== [4/6] Installing Crystal Desktop, Tray Applets, ZRAM & Plymouth ==="
chroot "${ROOTFS}" /usr/bin/env DEBIAN_FRONTEND=noninteractive bash -e <<'CHROOT_EOF'
apt-get update
apt-get install -y --no-install-recommends \
    xfce4-session xfwm4 xfce4-panel xfce4-whiskermenu-plugin \
    xfce4-pulseaudio-plugin xfce4-power-manager xfce4-notifyd \
    thunar xfce4-terminal mousepad plank picom \
    zram-tools xserver-xorg-video-fbdev xserver-xorg-video-vesa \
    network-manager-gnome blueman arc-theme papirus-icon-theme \
    librsvg2-common librsvg2-bin plymouth-themes libnotify-bin libglib2.0-bin

systemctl enable zramswap || true
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
CHROOT_EOF

echo "=== [5/6] Applying Crystal OS overlay, Plymouth sprites & branding ==="
cp -a "${OVERLAY_DIR}/." "${ROOTFS}/"
chmod 755 "${ROOTFS}/usr/local/bin/crystal-mode" \
          "${ROOTFS}/usr/local/bin/crystal-session" \
          "${ROOTFS}/usr/local/bin/crystal-apply-wallpaper" \
          "${ROOTFS}/usr/local/bin/crystal-installer" \
          "${ROOTFS}/etc/skel/Desktop/install-crystal.desktop"

# Render Plymouth PNG sprites inside chroot and activate Crystal boot theme
chroot "${ROOTFS}" bash -e <<'PLY_RENDER_EOF'
PLY_DIR="/usr/share/plymouth/themes/crystal"
rsvg-convert -w 128 -h 128 /usr/share/icons/hicolor/scalable/apps/crystal-logo.svg -o "${PLY_DIR}/logo.png"

cat <<'TRACK_SVG' > /tmp/track.svg
<svg xmlns="http://www.w3.org/2000/svg" width="240" height="6"><rect width="240" height="6" rx="3" fill="#293552"/></svg>
TRACK_SVG
rsvg-convert -w 240 -h 6 /tmp/track.svg -o "${PLY_DIR}/track.png"

cat <<'FILL_SVG' > /tmp/fill.svg
<svg xmlns="http://www.w3.org/2000/svg" width="240" height="6"><rect width="240" height="6" rx="3" fill="#60CDFF"/></svg>
FILL_SVG
rsvg-convert -w 240 -h 6 /tmp/fill.svg -o "${PLY_DIR}/fill.png"

rm -f /tmp/track.svg /tmp/fill.svg

if command -v plymouth-set-default-theme >/dev/null 2>&1; then
    plymouth-set-default-theme -R crystal || true
fi
PLY_RENDER_EOF

if [ -d "${ROOTFS}/etc/sddm.conf.d" ] || [ -x "${ROOTFS}/usr/bin/sddm" ]; then
    mkdir -p "${ROOTFS}/etc/sddm.conf.d"
    cat <<'SDDM_EOF' > "${ROOTFS}/etc/sddm.conf.d/zz-crystal-session.conf"
[Autologin]
Session=crystal.desktop
SDDM_EOF
fi

if [ -d "${ROOTFS}/etc/lightdm" ]; then
    mkdir -p "${ROOTFS}/etc/lightdm/lightdm.conf.d"
    cat <<'LIGHTDM_EOF' > "${ROOTFS}/etc/lightdm/lightdm.conf.d/zz-crystal-session.conf"
[Seat:*]
user-session=crystal
LIGHTDM_EOF
fi

if [ -f "${ROOTFS}/etc/os-release" ]; then
    sed -i 's/^PRETTY_NAME=.*/PRETTY_NAME="Crystal OS 1.0 (Raye 3.0.1 Base)"/' "${ROOTFS}/etc/os-release"
fi
echo "Crystal OS 1.0 (Based on Raye Linux 3.0.1)" > "${ROOTFS}/etc/crystal-release"

# Check if chroot produced an updated initrd carrying Crystal Plymouth
INITRD_NEW="$(ls -1t "${ROOTFS}"/boot/initrd.img-* 2>/dev/null | head -n 1 || true)"
if [ -n "${INITRD_NEW}" ] && [ -e "${INITRD_NEW}" ]; then
    cp -L "${INITRD_NEW}" "${WORK_DIR}/out/initrd"
    if [ "$(stat -c%s "${WORK_DIR}/out/initrd")" -lt 15000000 ]; then
        rm -f "${WORK_DIR}/out/initrd"
    fi
fi

cleanup
trap - EXIT

echo "=== [6/6] Packing squashfs & rebuilding hybrid ISO with xorriso ==="
mksquashfs "${ROOTFS}" "${WORK_DIR}/out/filesystem.squashfs" \
    -comp zstd -Xcompression-level 15 -b 1M -noappend

printf '%s' "$(du -sx --block-size=1 "${ROOTFS}" | cut -f1)" > "${WORK_DIR}/out/filesystem.size"
chroot "${ROOTFS}" dpkg-query -W --showformat='${Package} ${Version}\n' > "${WORK_DIR}/out/filesystem.manifest"

rm -f "${OUT_ISO}"
XORRISO_ARGS=(
    -indev "${SRC_ISO}"
    -outdev "${OUT_ISO}"
    -update "${WORK_DIR}/out/filesystem.squashfs" "${SQUASH_ISO_PATH}"
    -update "${WORK_DIR}/out/filesystem.size" "${SQUASH_DIR}/filesystem.size"
    -update "${WORK_DIR}/out/filesystem.manifest" "${SQUASH_DIR}/filesystem.manifest"
)

if [ -f "${WORK_DIR}/out/initrd" ]; then
    XORRISO_ARGS+=(-update "${WORK_DIR}/out/initrd" "/casper/initrd")
fi
if [ -f "${SCRIPT_DIR}/grub.cfg" ]; then
    XORRISO_ARGS+=(-update "${SCRIPT_DIR}/grub.cfg" "/boot/grub/grub.cfg")
fi
if [ -f "${SCRIPT_DIR}/disk-info" ]; then
    XORRISO_ARGS+=(-update "${SCRIPT_DIR}/disk-info" "/.disk/info")
fi

XORRISO_ARGS+=(
    -boot_image any replay
    -compliance no_emul_toc
    -padding included
)

xorriso "${XORRISO_ARGS[@]}"
sha256sum "${OUT_ISO}" > "${OUT_ISO}.sha256"

echo "SUCCESS: ${OUT_ISO}"
ls -lh "${OUT_ISO}"
