#!/usr/bin/env bash
# Diagnose and repair a UEFI Ubuntu install from the live USB ("Try Ubuntu").
#   sudo bash fix-boot.sh         report only, changes no boot files
#   sudo bash fix-boot.sh --fix   reinstall the bootloader
# It never formats or repartitions anything.
set -euo pipefail

MODE="${1:-}"
LOG=/tmp/fix-boot.log
MNT=/mnt/target

die() { echo "ERROR: $*" >&2; exit 1; }
section() { printf '\n=== %s ===\n' "$*"; }

[[ $EUID -eq 0 ]] || die "run with sudo"
grep -q 'boot=casper' /proc/cmdline || die "run this from the live USB, not an installed system"
exec > >(tee "$LOG") 2>&1

cleanup() {
  cd /
  umount -R "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

section "Firmware mode"
[[ -d /sys/firmware/efi ]] || die "USB booted in Legacy mode. Set Boot Mode to UEFI in BIOS, then reinstall."
echo "UEFI"

section "Disks"
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MODEL,TRAN

section "Finding the installed Ubuntu"
mkdir -p "$MNT"
roots=()
while read -r dev fstype; do
  [[ $fstype == ext4 ]] || continue
  mount -o ro "$dev" "$MNT" 2>/dev/null || continue
  if [[ -f $MNT/etc/os-release && -f $MNT/etc/fstab ]]; then roots+=("$dev"); fi
  umount "$MNT"
done < <(lsblk -pnro NAME,FSTYPE)

[[ ${#roots[@]} -gt 0 ]] || die "no installed Ubuntu found. The install did not finish: reinstall first."
[[ ${#roots[@]} -eq 1 ]] || die "several installs found (${roots[*]}). Not guessing."
ROOT=${roots[0]}
echo "Root partition: $ROOT"

section "Filesystem check (read-only)"
e2fsck -fn "$ROOT" || echo "WARNING: root filesystem reported problems"

mount -o ro "$ROOT" "$MNT"
esp_spec=$(awk '$1 !~ /^#/ && $2 == "/boot/efi" {print $1}' "$MNT/etc/fstab")
case $esp_spec in
  UUID=*) ESP=$(blkid -U "${esp_spec#UUID=}" || true) ;;
  /dev/*) ESP=$(readlink -f "$esp_spec" || true) ;;
  *) ESP="" ;;
esac
[[ -b ${ESP:-} ]] || die "could not find the EFI partition listed in fstab ('$esp_spec')"
echo "EFI partition: $ESP"

section "Kernels"
ls -lh "$MNT"/boot/vmlinuz* "$MNT"/boot/initrd* || echo "WARNING: no kernel found"

section "EFI files"
mount -o ro "$ESP" "$MNT/boot/efi"
find "$MNT/boot/efi/EFI" -type f -printf '%P  (%s bytes)\n' || true

section "Firmware boot entries"
efibootmgr -v || true

section "Secure Boot"
mokutil --sb-state || true

section "Disk errors in this session"
dmesg | grep -iE 'I/O error|squashfs.*(error|unable)|ata[0-9].*failed' | tail -n 20 || echo "none seen"

cleanup

if [[ $MODE != --fix ]]; then
  echo
  echo "Report only. Run again with --fix to repair. Log: $LOG"
  exit 0
fi

section "Repairing"
mount "$ROOT" "$MNT"
mount "$ESP" "$MNT/boot/efi"
for d in /dev /proc /sys /run; do
  mount --rbind "$d" "$MNT$d"
  mount --make-rslave "$MNT$d"
done

chroot "$MNT" /bin/bash -euo pipefail <<'CHROOT'
export DEBIAN_FRONTEND=noninteractive
dpkg --configure -a
apt-get update
apt-get install --reinstall -y shim-signed grub-efi-amd64-signed grub-efi-amd64-bin
update-initramfs -u -k all
grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=ubuntu
update-grub

# Fallback path, without fbx64.efi (it caused the "Reset System" loop).
mkdir -p /boot/efi/EFI/BOOT
cp /boot/efi/EFI/ubuntu/shimx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI
cp /boot/efi/EFI/ubuntu/grubx64.efi /boot/efi/EFI/ubuntu/mmx64.efi /boot/efi/EFI/BOOT/
rm -f /boot/efi/EFI/BOOT/fbx64.efi
CHROOT

section "Result"
find "$MNT/boot/efi/EFI" -type f -printf '%P\n'
sync
echo
echo "Done. Now do the BIOS 'trusted file' step. Log: $LOG"
