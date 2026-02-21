#!/usr/bin/env bash
#
# opi5_luksify_nvme_one_shot.sh — Orange Pi 5 / 5+
# Joshua Riek Ubuntu (24.04) style layout:
#   - SD: mmcblk1p2 = ext4 rootfs containing /boot/extlinux/extlinux.conf
#   - SD: mmcblk1p1 = tiny vfat (not where extlinux/kernel live)
# Goal:
#   - Root on LUKS2-encrypted NVMe
#   - Bootloader/kernel/initrd/extlinux remain on SD (unencrypted)
#   - Kernel updates keep working automatically (encrypted root updates SD /boot)
#
set -euo pipefail

# =========================
# USER CONFIGURATION
# =========================
NVME_DISK="/dev/nvme0n1"        # NVMe disk that will be wiped
LUKS_NAME="cryptroot"           # luksOpen mapper name
ROOT_LABEL="rootcrypt"          # ext4 label inside LUKS container

# Kernel args (OPi5 default)
KERNEL_CONSOLE="console=ttyS2,1500000 console=tty1"
OPTS_EXTRA="cgroup_enable=cpuset cgroup_memory=1 cgroup_enable=memory quiet splash plymouth.ignore-serial-consoles"

# Optional: if you want to force SD root partition (normally auto-detected)
# SD_ROOT_PARTITION="/dev/mmcblk1p2"
SD_ROOT_PARTITION=""

# =========================
# Helpers
# =========================
say()  { printf "\033[1;34m%s\033[0m\n" "$*"; }
warn() { printf "\033[1;33m%s\033[0m\n" "$*"; }
die()  { printf "\033[1;31m%s\033[0m\n" "$*"; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "Run as root (sudo)."; }

cleanup() {
  set +e
  for i in run sys proc dev/pts dev; do umount "/mnt/cryptroot/$i" 2>/dev/null; done
  umount /mnt/cryptroot 2>/dev/null
  cryptsetup close "$LUKS_NAME" 2>/dev/null
}
trap cleanup EXIT

# =========================
# Steps
# =========================
detect_layout() {
  local root_dev
  root_dev="$(findmnt -no SOURCE /)"
  [[ -n "$root_dev" ]] || die "Could not detect live root device."

  if [[ -z "$SD_ROOT_PARTITION" ]]; then
    SD_ROOT_PARTITION="$root_dev"
  fi

  say "Detected live root device: $root_dev"
  say "Using SD root partition:  $SD_ROOT_PARTITION"
  say "Using NVMe disk:          $NVME_DISK"

  [[ -b "$SD_ROOT_PARTITION" ]] || die "SD root partition not found: $SD_ROOT_PARTITION"
  [[ -b "$NVME_DISK" ]] || die "NVMe disk not found: $NVME_DISK"

  [[ -f /boot/extlinux/extlinux.conf ]] || die "Expected /boot/extlinux/extlinux.conf on SD rootfs, but it was not found."
}

confirm_destruction() {
  say "About to WIPE ${NVME_DISK} and create a LUKS2-encrypted root filesystem."
  lsblk -d -o NAME,SIZE,MODEL,TRAN "$NVME_DISK" || true
  echo
  read -r -p "Type YES to proceed: " ANSWER
  [[ "$ANSWER" == "YES" ]] || die "Aborted."
}

install_deps() {
  apt-get update -y
  # sgdisk is provided by gdisk package (your original script used sgdisk but didn't install it)
  apt-get install -y rsync parted gdisk cryptsetup cryptsetup-initramfs
}

wipe_and_partition_nvme() {
  say "Wiping partition table and signatures…"
  sgdisk -Z "$NVME_DISK" || true
  wipefs -a "$NVME_DISK" || true
  dd if=/dev/zero of="$NVME_DISK" bs=1M count=16 status=progress || true
  sync

  say "Creating GPT + single partition…"
  parted -s "$NVME_DISK" mklabel gpt
  parted -s "$NVME_DISK" mkpart primary 1MiB 100%
  partprobe "$NVME_DISK"
  sleep 2

  if [[ -b "${NVME_DISK}p1" ]]; then
    NVME_PART="${NVME_DISK}p1"
  else
    NVME_PART="${NVME_DISK}1"
  fi
  [[ -b "$NVME_PART" ]] || die "Partition $NVME_PART not found."

  say "Using NVMe partition: $NVME_PART"
}

setup_luks_and_fs() {
  say "Creating LUKS2 container on ${NVME_PART}…"
  cryptsetup luksFormat --type luks2 "$NVME_PART"
  cryptsetup open "$NVME_PART" "$LUKS_NAME"

  say "Formatting ext4 filesystem…"
  mkfs.ext4 -L "$ROOT_LABEL" "/dev/mapper/$LUKS_NAME"

  mkdir -p /mnt/cryptroot
  mount "/dev/mapper/$LUKS_NAME" /mnt/cryptroot
}

rsync_root_to_nvme() {
  say "Rsyncing SD root → encrypted NVMe…"
  rsync -aAXH --numeric-ids --info=progress2 --delete \
    --exclude={"/mnt/*","/proc/*","/sys/*","/dev/*","/tmp/*","/run/*","/lost+found","/media/*"} \
    / /mnt/cryptroot/
}

configure_crypttab_and_fstab() {
  say "Configuring crypttab + fstab in NVMe root…"

  LUKS_UUID="$(blkid -s UUID -o value "$NVME_PART")"
  [[ -n "$LUKS_UUID" ]] || die "Failed to read LUKS UUID."

  SD_UUID="$(blkid -s UUID -o value "$SD_ROOT_PARTITION")"
  [[ -n "$SD_UUID" ]] || die "Failed to read SD root UUID."

  # crypttab: use initramfs option (cleaner than x-initrd.attach on Ubuntu)
  cat > /mnt/cryptroot/etc/crypttab <<EOF
$LUKS_NAME UUID=${LUKS_UUID} none luks,discard,initramfs
EOF

  # IMPORTANT:
  # We cannot mount the entire SD rootfs at /boot (it would overlay /boot with the whole SD OS).
  # Instead:
  #   - mount SD rootfs somewhere (e.g., /mnt/sdroot)
  #   - bind-mount /mnt/sdroot/boot -> /boot
  # This makes kernel updates write to SD /boot (where U-Boot/extlinux loads from).
  mkdir -p /mnt/cryptroot/mnt/sdroot
  mkdir -p /mnt/cryptroot/boot

  cat > /mnt/cryptroot/etc/fstab <<EOF
/dev/mapper/$LUKS_NAME      /             ext4  defaults  0  1
UUID=$SD_UUID               /mnt/sdroot    ext4  defaults  0  2
/mnt/sdroot/boot            /boot          none  bind      0  0
EOF

  say "LUKS UUID = $LUKS_UUID"
  say "SD UUID   = $SD_UUID"
}

chroot_and_build_initramfs() {
  say "Preparing chroot…"
  for i in dev dev/pts proc sys run; do
    mount --bind "/$i" "/mnt/cryptroot/$i"
  done

  say "Building initramfs inside NVMe root…"
  chroot /mnt/cryptroot bash -euo pipefail -c "
    apt-get update -y
    apt-get install -y cryptsetup cryptsetup-initramfs
    update-initramfs -u
  "

  for i in run sys proc dev/pts dev; do
    umount "/mnt/cryptroot/$i" 2>/dev/null || true
  done
}

copy_kernel_and_initrd_to_sd() {
  say "Copying kernel + initrd from NVMe root → SD /boot…"

  # Prevent the double-mount crash from your original script
  if ! mountpoint -q /mnt/cryptroot; then
    mount "/dev/mapper/$LUKS_NAME" /mnt/cryptroot
  fi

  SRC_BOOT="/mnt/cryptroot/boot"
  DST_BOOT="/boot"

  [[ -d "$SRC_BOOT" ]] || die "Missing $SRC_BOOT in NVMe root."
  [[ -d "$DST_BOOT" ]] || die "Missing $DST_BOOT on SD root."

  cp -a "$SRC_BOOT"/vmlinuz-* "$DST_BOOT"/
  cp -a "$SRC_BOOT"/initrd.img-* "$DST_BOOT"/
  sync
}

patch_extlinux_conf() {
  say "Patching SD extlinux.conf…"

  EXT_CFG="/boot/extlinux/extlinux.conf"
  [[ -f "$EXT_CFG" ]] || die "extlinux.conf not found at $EXT_CFG"

  cp -a "$EXT_CFG" "$EXT_CFG.bak.$(date +%F-%H%M)"

  # This matches your earlier successful approach: use cryptopts with UUID of the LUKS container.
  APPEND="append root=/dev/mapper/$LUKS_NAME rootwait rw cryptopts=target=$LUKS_NAME,source=UUID=$LUKS_UUID,luks $KERNEL_CONSOLE $OPTS_EXTRA"

  # Replace all append lines (including rescue) to avoid booting the wrong target accidentally.
  # If you prefer leaving rescue untouched, tell me and I'll adjust.
  sed -i -E "s@^[[:space:]]*append .*\$@$APPEND@" "$EXT_CFG"

  say "Updated: $EXT_CFG"
}

summary() {
  cat <<EOF

========================================================
✅ DONE — Reboot when ready.

Expected on next boot:
  Please unlock disk $LUKS_NAME:

Notes:
- Boot files remain on SD (unencrypted), at /boot/extlinux + /boot/vmlinuz* + /boot/initrd*
- Root filesystem will be /dev/mapper/$LUKS_NAME (NVMe LUKS2)

After boot, verify:
  findmnt /
  lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT,UUID

========================================================
EOF
}

main() {
  require_root
  detect_layout
  confirm_destruction
  install_deps
  wipe_and_partition_nvme
  setup_luks_and_fs
  rsync_root_to_nvme
  configure_crypttab_and_fstab
  chroot_and_build_initramfs
  copy_kernel_and_initrd_to_sd
  patch_extlinux_conf
  summary
}

main "$@"
