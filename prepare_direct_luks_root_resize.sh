#!/usr/bin/env bash

set -euo pipefail

die() {
  echo "ERROR: $*" >&2
  exit 1
}

warn() {
  echo "WARN: $*" >&2
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

confirm_phrase() {
  local prompt="$1"
  local expected="$2"
  local input
  if [[ -n "${LUKS_RESIZE_CONFIRM_FILE:-}" ]]; then
    read -r input <&9 || die "Could not read confirmation input from LUKS_RESIZE_CONFIRM_FILE."
  else
    [[ -r /dev/tty ]] || die "No interactive terminal is available for confirmation input."
    echo >/dev/tty
    echo "$prompt" >/dev/tty
    printf "Type '%s' to continue: " "$expected" >/dev/tty
    read -r input </dev/tty
  fi
  [[ "$input" == "$expected" ]] || die "Confirmation phrase did not match."
}

strip_sector_suffix() {
  local value="$1"
  echo "${value%s}"
}

extract_parted_line() {
  local disk="$1"
  local partno="$2"
  parted -sm "$disk" unit s print free | awk -F: -v p="$partno" '$1 == p { print; exit }'
}

usage() {
  cat <<'EOF'
Usage:
  sudo ./prepare_direct_luks_root_resize.sh \
    --backup-file /path/on/external-disk/luks-header.img \
    [--output-file ./luks-root-layout.env] \
    [--force]

This script must be run from the installed Ubuntu system, not from a live USB.
It verifies the machine looks like:
  partition 1 -> EFI
  partition 2 -> /boot (ext4)
  partition 3 -> LUKS2 container with ext4 mounted directly at /
EOF
}

BACKUP_FILE=""
OUTPUT_FILE="./luks-root-layout.env"
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup-file)
      [[ $# -ge 2 ]] || die "--backup-file requires a value"
      BACKUP_FILE="$2"
      shift 2
      ;;
    --output-file)
      [[ $# -ge 2 ]] || die "--output-file requires a value"
      OUTPUT_FILE="$2"
      shift 2
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "Unknown argument: $1"
      ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Run this script with sudo or as root."
[[ -n "$BACKUP_FILE" ]] || die "--backup-file is required."

if [[ -n "${LUKS_RESIZE_CONFIRM_FILE:-}" ]]; then
  [[ -r "$LUKS_RESIZE_CONFIRM_FILE" ]] || die "LUKS_RESIZE_CONFIRM_FILE is not readable: $LUKS_RESIZE_CONFIRM_FILE"
  exec 9<"$LUKS_RESIZE_CONFIRM_FILE"
fi

for cmd in findmnt cryptsetup lsblk blkid parted blockdev df mkdir dirname date; do
  require_cmd "$cmd"
done

ROOT_SOURCE=$(findmnt -n -o SOURCE /)
BOOT_SOURCE=$(findmnt -n -o SOURCE /boot || true)
EFI_SOURCE=$(findmnt -n -o SOURCE /boot/efi || true)

[[ "$ROOT_SOURCE" == /dev/mapper/* ]] || die "Root is not mounted from /dev/mapper. This is not the expected direct-LUKS layout."
[[ -n "$BOOT_SOURCE" ]] || die "/boot is not separately mounted. Expected a separate ext4 /boot partition."
[[ "$BOOT_SOURCE" != "$ROOT_SOURCE" ]] || die "/boot is on the same device as /. Expected a separate /boot partition."

ROOT_MAPPER_NAME=${ROOT_SOURCE#/dev/mapper/}
CRYPT_STATUS=$(cryptsetup status "$ROOT_MAPPER_NAME" 2>/dev/null || true)
[[ -n "$CRYPT_STATUS" ]] || die "Could not inspect cryptsetup status for mapper $ROOT_MAPPER_NAME."

LUKS_TYPE=$(awk -F': *' '/^[[:space:]]*type:/{print $2; exit}' <<<"$CRYPT_STATUS")
LUKS_PART=$(awk -F': *' '/^[[:space:]]*device:/{print $2; exit}' <<<"$CRYPT_STATUS")
[[ "$LUKS_TYPE" == "LUKS2" ]] || die "Expected LUKS2, found '$LUKS_TYPE'."
[[ -b "$LUKS_PART" ]] || die "Underlying LUKS device is not a block device: $LUKS_PART"

ROOT_FSTYPE=$(blkid -o value -s TYPE "$ROOT_SOURCE")
BOOT_FSTYPE=$(blkid -o value -s TYPE "$BOOT_SOURCE")
[[ "$ROOT_FSTYPE" == "ext4" ]] || die "Expected ext4 directly on $ROOT_SOURCE, found '$ROOT_FSTYPE'."
[[ "$BOOT_FSTYPE" == "ext4" ]] || die "Expected ext4 on /boot, found '$BOOT_FSTYPE'."

if [[ -n "$EFI_SOURCE" ]]; then
  EFI_FSTYPE=$(blkid -o value -s TYPE "$EFI_SOURCE")
  case "$EFI_FSTYPE" in
    vfat|fat|fat16|fat32) ;;
    *) die "Expected a FAT EFI partition on /boot/efi, found '$EFI_FSTYPE'." ;;
  esac
else
  warn "/boot/efi is not mounted. The script will still continue, but expected EFI validation is weaker."
  EFI_FSTYPE=""
fi

DISK="/dev/$(lsblk -no PKNAME "$LUKS_PART")"
[[ -b "$DISK" ]] || die "Could not determine parent disk for $LUKS_PART."

PARTNUM=$(lsblk -no PARTN "$LUKS_PART")
[[ "$PARTNUM" == "3" ]] || die "Expected the root LUKS container to be partition 3, found partition $PARTNUM."

P1_LINE=$(extract_parted_line "$DISK" 1)
P2_LINE=$(extract_parted_line "$DISK" 2)
P3_LINE=$(extract_parted_line "$DISK" 3)
[[ -n "$P1_LINE" && -n "$P2_LINE" && -n "$P3_LINE" ]] || die "Expected partitions 1, 2, and 3 to exist on $DISK."

P1_PATH=$(lsblk -nrpo NAME,PARTN "$DISK" | awk '$2 == 1 { print $1; exit }')
P2_PATH=$(lsblk -nrpo NAME,PARTN "$DISK" | awk '$2 == 2 { print $1; exit }')
P3_PATH=$(lsblk -nrpo NAME,PARTN "$DISK" | awk '$2 == 3 { print $1; exit }')

[[ "$P3_PATH" == "$LUKS_PART" ]] || die "Partition 3 path mismatch: expected $LUKS_PART, got $P3_PATH."

P1_FSTYPE=$(blkid -o value -s TYPE "$P1_PATH" || true)
P2_FSTYPE=$(blkid -o value -s TYPE "$P2_PATH" || true)
P3_FSTYPE=$(blkid -o value -s TYPE "$P3_PATH" || true)

case "$P1_FSTYPE" in
  vfat|fat|fat16|fat32) ;;
  *) die "Partition 1 does not look like EFI FAT filesystem. Found '$P1_FSTYPE'." ;;
esac
[[ "$P2_FSTYPE" == "ext4" ]] || die "Partition 2 does not look like ext4 /boot. Found '$P2_FSTYPE'."
[[ "$P3_FSTYPE" == "crypto_LUKS" ]] || die "Partition 3 is not detected as crypto_LUKS. Found '$P3_FSTYPE'."

P1_START=$(strip_sector_suffix "$(awk -F: '{print $2}' <<<"$P1_LINE")")
P1_END=$(strip_sector_suffix "$(awk -F: '{print $3}' <<<"$P1_LINE")")
P2_START=$(strip_sector_suffix "$(awk -F: '{print $2}' <<<"$P2_LINE")")
P2_END=$(strip_sector_suffix "$(awk -F: '{print $3}' <<<"$P2_LINE")")
P3_START=$(strip_sector_suffix "$(awk -F: '{print $2}' <<<"$P3_LINE")")
P3_END=$(strip_sector_suffix "$(awk -F: '{print $3}' <<<"$P3_LINE")")

LOGICAL_SECTOR_SIZE=$(blockdev --getss "$DISK")
LUKS_UUID=$(cryptsetup luksUUID "$LUKS_PART")
LUKS_OFFSET_BYTES=$(cryptsetup luksDump "$LUKS_PART" | awk '/offset: .* \[bytes\]/{print $2; exit}')
[[ -n "$LUKS_OFFSET_BYTES" ]] || die "Could not determine LUKS payload offset from luksDump."

ROOT_USED_BYTES=$(df -B1 --output=used / | tail -n1 | tr -d ' ')
ROOT_SIZE_BYTES=$(df -B1 --output=size / | tail -n1 | tr -d ' ')

BACKUP_DIR=$(dirname "$BACKUP_FILE")
mkdir -p "$BACKUP_DIR"

if [[ -e "$BACKUP_FILE" && $FORCE -ne 1 ]]; then
  die "Backup file already exists: $BACKUP_FILE (use --force to overwrite)"
fi

if [[ -e "$OUTPUT_FILE" && $FORCE -ne 1 ]]; then
  die "Output file already exists: $OUTPUT_FILE (use --force to overwrite)"
fi

echo "Detected layout summary:"
echo "  Disk:                $DISK"
echo "  EFI partition:       $P1_PATH ($P1_FSTYPE)"
echo "  /boot partition:     $P2_PATH ($P2_FSTYPE)"
echo "  LUKS partition:      $LUKS_PART ($LUKS_TYPE, UUID $LUKS_UUID)"
echo "  Root mapper:         $ROOT_SOURCE ($ROOT_FSTYPE)"
echo "  Partition 3 start:   $P3_START"
echo "  Partition 3 end:     $P3_END"
echo "  LUKS data offset:    $LUKS_OFFSET_BYTES bytes"
echo "  Root used bytes:     $ROOT_USED_BYTES"
echo "  Root filesystem bytes: $ROOT_SIZE_BYTES"
echo
echo "Header backup will be written to:"
echo "  $BACKUP_FILE"
echo
echo "Layout file will be written to:"
echo "  $OUTPUT_FILE"

confirm_phrase "This will create a binary backup of the LUKS header and write a layout snapshot for the live USB stage." "BACKUP-LUKS-HEADER"

cryptsetup luksHeaderBackup "$LUKS_PART" --header-backup-file "$BACKUP_FILE"

cat >"$OUTPUT_FILE" <<EOF
# Generated by prepare_direct_luks_root_resize.sh on $(date -Is)
EXPECTED_DISK='$DISK'
EXPECTED_EFI_PART='$P1_PATH'
EXPECTED_BOOT_PART='$P2_PATH'
EXPECTED_LUKS_PART='$LUKS_PART'
EXPECTED_ROOT_MAPPER='$ROOT_SOURCE'
EXPECTED_ROOT_FS='$ROOT_FSTYPE'
EXPECTED_EFI_FS='$P1_FSTYPE'
EXPECTED_BOOT_FS='$P2_FSTYPE'
EXPECTED_LUKS_UUID='$LUKS_UUID'
EXPECTED_LUKS_TYPE='$LUKS_TYPE'
EXPECTED_LUKS_DATA_OFFSET_BYTES='$LUKS_OFFSET_BYTES'
EXPECTED_P1_START_SECTOR='$P1_START'
EXPECTED_P1_END_SECTOR='$P1_END'
EXPECTED_P2_START_SECTOR='$P2_START'
EXPECTED_P2_END_SECTOR='$P2_END'
EXPECTED_P3_START_SECTOR='$P3_START'
EXPECTED_P3_END_SECTOR='$P3_END'
EXPECTED_LOGICAL_SECTOR_SIZE='$LOGICAL_SECTOR_SIZE'
EXPECTED_ROOT_USED_BYTES='$ROOT_USED_BYTES'
EXPECTED_ROOT_SIZE_BYTES='$ROOT_SIZE_BYTES'
EOF

echo
echo "Success."
echo "  Header backup: $BACKUP_FILE"
echo "  Layout file:   $OUTPUT_FILE"
echo
echo "Copy both files somewhere accessible from the live USB session."
