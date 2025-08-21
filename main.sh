#!/usr/bin/env bash
# gentoo-full-gnome-firefox-installer.sh
# One-shot Gentoo install (UEFI + systemd + GNOME + Firefox)
# Run from a live environment as root. This WILL WIPE the target disk.

set -euo pipefail

############################################
#            USER CONFIG (EDIT)           #
############################################
DISK="/dev/nvme0n1"            # Target disk (e.g., /dev/sda or /dev/nvme0n1)
HOSTNAME="gentoo-box"
USERNAME="xmr"
USER_PASSWORD="blackarch"
ROOT_PASSWORD="blackarch"
TIMEZONE="Europe/London"
LOCALE="en_GB.UTF-8 UTF-8"      # Will also enable en_US.UTF-8 as fallback
KEYMAP="uk"                     # Console keymap (e.g., us, uk, de, fr)
SWAP_SIZE_GB="8"                # Swap size in GB
STAGE3_VARIANT="amd64-systemd"  # Do not change unless you know what you're doing
FILE_SYSTEM="ext4"              # ext4 recommended; btrfs/xfs require more tweaks
GRUB_EFI_ID="Gentoo"            # GRUB Boot entry label
MIRROR_BOUNCER="https://bouncer.gentoo.org"
AUTO_VERIFY_DIGESTS="yes"       # yes/no — verify SHA512 from DIGESTS
CONFIRM_DESTROY="yes"           # must be "yes" to proceed (disk will be wiped)
############################################

echo "==> Gentoo Full Installer (UEFI, systemd, GNOME, Firefox)"
[[ "${CONFIRM_DESTROY}" == "yes" ]] || { echo "Edit CONFIRM_DESTROY=yes to proceed."; exit 1; }
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 1; }
[[ -b "${DISK}" ]] || { echo "Disk ${DISK} not found."; exit 1; }

EFI_PART="${DISK}p1"
SWAP_PART="${DISK}p2"
ROOT_PART="${DISK}p3"
if [[ "${DISK}" == /dev/sd* ]]; then
  EFI_PART="${DISK}1"; SWAP_PART="${DISK}2"; ROOT_PART="${DISK}3"
fi

echo "==> Partitioning ${DISK} (GPT: 512M EFI, ${SWAP_SIZE_GB}G swap, rest root ${FILE_SYSTEM})"
wipefs -af "${DISK}"
sgdisk --zap-all "${DISK}"
partprobe "${DISK}"

# Create GPT layout
sgdisk -n 1:0:+512M -t 1:ef00 -c 1:"EFI System Partition" "${DISK}"
sgdisk -n 2:0:+${SWAP_SIZE_GB}G -t 2:8200 -c 2:"swap" "${DISK}"
sgdisk -n 3:0:0 -t 3:8300 -c 3:"rootfs" "${DISK}"
partprobe "${DISK}"

sleep 2

echo "==> Formatting partitions"
mkfs.vfat -F32 "${EFI_PART}"
mkswap "${SWAP_PART}"
swapon "${SWAP_PART}"
case "${FILE_SYSTEM}" in
  ext4) mkfs.ext4 -F "${ROOT_PART}" ;;
  xfs)  mkfs.xfs -f "${ROOT_PART}" ;;
  btrfs) mkfs.btrfs -f "${ROOT_PART}" ;;
  *) echo "Unsupported filesystem: ${FILE_SYSTEM}"; exit 1 ;;
esac

echo "==> Mounting target"
mount "${ROOT_PART}" /mnt/gentoo
mkdir -p /mnt/gentoo/boot
mount "${EFI_PART}" /mnt/gentoo/boot

echo "==> Fetching latest stage3: ${STAGE3_VARIANT}"
cd /mnt/gentoo
STAGE3_BASE_URL="${MIRROR_BOUNCER}/fetch/root/all/releases/amd64/autobuilds/current-stage3-${STAGE3_VARIANT}"
wget -q "${STAGE3_BASE_URL}/latest-stage3-${STAGE3_VARIANT}.txt" -O latest.txt
STAGE3_TARBALL="$(awk '/stage3-.+tar\.(xz|zst)/{print $1; exit}' latest.txt)"
[[ -n "${STAGE3_TARBALL}" ]] || { echo "Could not determine stage3 tarball name."; exit 1; }
wget -q "${STAGE3_BASE_URL}/${STAGE3_TARBALL}"
wget -q "${STAGE3_BASE_URL}/${STAGE3_TARBALL}.DIGESTS"

if [[ "${AUTO_VERIFY_DIGESTS}" == "yes" ]]; then
  echo "==> Verifying stage3 SHA512"
  SHA_LINE="$(awk '/SHA512 HASH/{flag=1; next} /BLAKE2B/{flag=0} flag && /'"${STAGE3_TARBALL##*/}"'/{print $1; exit}' "${STAGE3_TARBALL}.DIGESTS")"
  [[ -n "${SHA_LINE}" ]] || { echo "Could not read SHA512 from DIGESTS."; exit 1; }
  echo "${SHA_LINE}  ${STAGE3_TARBALL##*/}" | sha512sum -c -
fi

echo "==> Extracting stage3"
tar xpf "${STAGE3_TARBALL}" --xattrs-include='*.*' --numeric-owner

echo "==> Basic Portage setup"
# Copy DNS
mkdir -p /mnt/gentoo/etc
cp -L /etc/resolv.conf /mnt/gentoo/etc/

# Make sure required mounts exist
mount -t proc /proc /mnt/gentoo/proc
mount --rbind /sys /mnt/gentoo/sys
mount --make-rslave /mnt/gentoo/sys
mount --rbind /dev /mnt/gentoo/dev
mount --make-rslave /mnt/gentoo/dev
mount --rbind /run /mnt/gentoo/run || true
mount --make-rslave /mnt/gentoo/run || true

# Configure make.conf
cat >/mnt/gentoo/etc/portage/make.conf <<'EOF'
COMMON_FLAGS="-O2 -pipe"
CFLAGS="${COMMON_FLAGS}"
CXXFLAGS="${COMMON_FLAGS}"
FCFLAGS="${COMMON_FLAGS}"
FFLAGS="${COMMON_FLAGS}"
MAKEOPTS="-j$(nproc)"
ACCEPT_LICENSE="*"
EOF

# Enable mirrors (best-effort)
if command -v mirrorselect >/dev/null 2>&1; then
  mirrorselect -s5 -b10 -D -o >>/mnt/gentoo/etc/portage/make.conf || true
else
  echo 'GENTOO_MIRRORS="https://mirror.bytemark.co.uk/gentoo/ https://ftp.halifax.rwth-aachen.de/gentoo/"' >>/mnt/gentoo/etc/portage/make.conf
fi

# Locale & timezone
mkdir -p /mnt/gentoo/etc
echo -e "${LOCALE}\nen_US.UTF-8 UTF-8" >/mnt/gentoo/etc/locale.gen
echo "LANG=$(echo "${LOCALE}" | awk '{print $1}')" >/mnt/gentoo/etc/locale.conf
echo "KEYMAP=${KEYMAP}" >/mnt/gentoo/etc/vconsole.conf
echo "${TIMEZONE}" >/mnt/gentoo/etc/timezone

# fstab (by UUIDs)
echo "==> Generating /etc/fstab"
ROOT_UUID="$(blkid -s UUID -o value "${ROOT_PART}")"
SWAP_UUID="$(blkid -s UUID -o value "${SWAP_PART}")"
EFI_UUID="$(blkid -s UUID -o value "${EFI_PART}")"
cat >/mnt/gentoo/etc/fstab <<EOF
# <fs>                                  <mountpoint> <type>  <opts>                           <dump> <pass>
UUID=${ROOT_UUID}                        /            ${FILE_SYSTEM}  noatime,discard=async,defaults 0 1
UUID=${EFI_UUID}                         /boot        vfat    umask=0077                          0 2
UUID=${SWAP_UUID}                        none         swap    sw                                  0 0
EOF

# Chroot helper script to keep the main script readable
cat >/mnt/gentoo/root/post-chroot.sh <<"CHROOTSCRIPT"
#!/usr/bin/env bash
set -euo pipefail

HOSTNAME_PLACEHOLDER="__HOSTNAME__"
USERNAME_PLACEHOLDER="__USERNAME__"
USER_PASSWORD_PLACEHOLDER="__USERPW__"
ROOT_PASSWORD_PLACEHOLDER="__ROOTPW__"
TIMEZONE_PLACEHOLDER="__TIMEZONE__"

echo "==> Inside chroot: syncing Portage"
source /etc/profile
export PS1="(chroot) ${PS1}"

# Set timezone
ln -sf "/usr/share/zoneinfo/${TIMEZONE_PLACEHOLDER}" /etc/localtime
emerge --config sys-libs/timezone-data || true

# Generate locales
locale-gen

echo "${HOSTNAME_PLACEHOLDER}" > /etc/hostname

echo "==> Syncing repositories"
emerge --quiet --sync

echo "==> Installing base tools"
emerge -q app-editors/nano net-misc/dhcpcd sys-kernel/linux-firmware

echo "==> Setting systemd GNOME desktop profile"
eselect profile set default/linux/amd64/23.0/desktop/gnome/systemd

echo "==> World update for profile"
emerge -q -uDN @world

echo "==> Kernel: gentoo-kernel-bin (no manual config)"
emerge -q sys-kernel/gentoo-kernel-bin

echo "==> Bootloader & system tools"
emerge -q sys-boot/grub:2 sys-boot/efibootmgr dosfstools

echo "==> NetworkManager (GNOME integration)"
emerge -q net-misc/networkmanager
systemctl enable NetworkManager

echo "==> GNOME Desktop + GDM"
emerge -q gnome-base/gnome gnome-base/gdm
systemctl enable gdm.service
systemctl set-default graphical.target

echo "==> Firefox"
emerge -q www-client/firefox

echo "==> Users & passwords"
echo "root:${ROOT_PASSWORD_PLACEHOLDER}" | chpasswd
useradd -m -G wheel,video,audio,plugdev,cdrom -s /bin/bash "${USERNAME_PLACEHOLDER}"
echo "${USERNAME_PLACEHOLDER}:${USER_PASSWORD_PLACEHOLDER}" | chpasswd
# Allow wheel to sudo without password (optional, comment out if undesired)
emerge -q app-admin/sudo
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

echo "==> Locale & keymap already configured; setting systemd-timesyncd for time"
systemctl enable systemd-timesyncd

echo "==> Installing GRUB (UEFI)"
# Ensure ESP is mounted at /boot
grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id="__GRUBID__" --recheck
grub-mkconfig -o /boot/grub/grub.cfg

echo "==> Cleaning up"
env-update && source /etc/profile
echo "Chroot phase complete."
CHROOTSCRIPT

# Fill in placeholders in chroot script
sed -i "s/__HOSTNAME__/${HOSTNAME}/g" /mnt/gentoo/root/post-chroot.sh
sed -i "s/__USERNAME__/${USERNAME}/g" /mnt/gentoo/root/post-chroot.sh
sed -i "s/__USERPW__/${USER_PASSWORD}/g" /mnt/gentoo/root/post-chroot.sh
sed -i "s/__ROOTPW__/${ROOT_PASSWORD}/g" /mnt/gentoo/root/post-chroot.sh
sed -i "s/__TIMEZONE__/${TIMEZONE//\//\\/}/g" /mnt/gentoo/root/post-chroot.sh
sed -i "s/__GRUBID__/${GRUB_EFI_ID}/g" /mnt/gentoo/root/post-chroot.sh
chmod +x /mnt/gentoo/root/post-chroot.sh

echo "==> Entering chroot"
chroot /mnt/gentoo /bin/bash -c "/root/post-chroot.sh"

echo "==> Finalizing"
umount -R /mnt/gentoo/boot || true
mount "${EFI_PART}" /mnt/gentoo/boot
# Ensure all writes flushed
sync

echo "==> Installation finished. You can now reboot."
echo "On reboot, GDM should greet you into GNOME. Username: ${USERNAME}"
