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

current_fs_bytes() {
  local dev="$1"
  dumpe2fs -h "$dev" 2>/dev/null | awk -F': *' '
    $1 == "Block count" { blocks = $2 }
    $1 == "Block size"  { bsize = $2 }
    END {
      if (blocks == "" || bsize == "") exit 1
      printf "%.0f\n", blocks * bsize
    }'
}

cleanup() {
  if mountpoint -q "$VERIFY_MOUNTPOINT" 2>/dev/null; then
    umount "$VERIFY_MOUNTPOINT" || true
  fi
  if [[ -e "/dev/mapper/$WORK_MAPPER_NAME" ]]; then
    cryptsetup luksClose "$WORK_MAPPER_NAME" || true
  fi
}

usage() {
  cat <<'EOF'
Usage:
  sudo ./shrink_direct_luks_root_from_live_usb.sh \
    --layout-file /path/to/luks-root-layout.env \
    [--target-partition-size-tib 1] \
    [--fs-target 950G] \
    [--work-mapper-name crypt_resize]

Run this script only from an Ubuntu live USB session.

It will:
  1. Verify the current partition layout matches the layout file.
  2. Open the LUKS partition.
  3. Run e2fsck.
  4. Shrink the ext4 filesystem to the requested target.
  5. Verify the resized filesystem still fits inside the requested final partition.
  6. Close the mapping and shrink the partition using exact sector math.
  7. Re-open and verify the filesystem again.
EOF
}

LAYOUT_FILE=""
TARGET_PARTITION_SIZE_TIB=1
FS_TARGET="950G"
WORK_MAPPER_NAME="crypt_resize"
VERIFY_MOUNTPOINT="/mnt/crypt_resize_verify"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --layout-file)
      [[ $# -ge 2 ]] || die "--layout-file requires a value"
      LAYOUT_FILE="$2"
      shift 2
      ;;
    --target-partition-size-tib)
      [[ $# -ge 2 ]] || die "--target-partition-size-tib requires a value"
      TARGET_PARTITION_SIZE_TIB="$2"
      shift 2
      ;;
    --fs-target)
      [[ $# -ge 2 ]] || die "--fs-target requires a value"
      FS_TARGET="$2"
      shift 2
      ;;
    --work-mapper-name)
      [[ $# -ge 2 ]] || die "--work-mapper-name requires a value"
      WORK_MAPPER_NAME="$2"
      shift 2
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
[[ -n "$LAYOUT_FILE" ]] || die "--layout-file is required."
[[ -f "$LAYOUT_FILE" ]] || die "Layout file not found: $LAYOUT_FILE"
[[ "$TARGET_PARTITION_SIZE_TIB" =~ ^[0-9]+$ ]] || die "--target-partition-size-tib must be an integer."

if [[ -n "${LUKS_RESIZE_CONFIRM_FILE:-}" ]]; then
  [[ -r "$LUKS_RESIZE_CONFIRM_FILE" ]] || die "LUKS_RESIZE_CONFIRM_FILE is not readable: $LUKS_RESIZE_CONFIRM_FILE"
  exec 9<"$LUKS_RESIZE_CONFIRM_FILE"
fi

for cmd in findmnt cryptsetup lsblk blkid parted blockdev e2fsck resize2fs dumpe2fs mount umount mountpoint partprobe mkdir; do
  require_cmd "$cmd"
done

# shellcheck disable=SC1090
source "$LAYOUT_FILE"

: "${EXPECTED_DISK:?Missing EXPECTED_DISK in layout file}"
: "${EXPECTED_EFI_PART:?Missing EXPECTED_EFI_PART in layout file}"
: "${EXPECTED_BOOT_PART:?Missing EXPECTED_BOOT_PART in layout file}"
: "${EXPECTED_LUKS_PART:?Missing EXPECTED_LUKS_PART in layout file}"
: "${EXPECTED_ROOT_MAPPER:?Missing EXPECTED_ROOT_MAPPER in layout file}"
: "${EXPECTED_LUKS_UUID:?Missing EXPECTED_LUKS_UUID in layout file}"
: "${EXPECTED_LUKS_DATA_OFFSET_BYTES:?Missing EXPECTED_LUKS_DATA_OFFSET_BYTES in layout file}"
: "${EXPECTED_P1_START_SECTOR:?Missing EXPECTED_P1_START_SECTOR in layout file}"
: "${EXPECTED_P2_START_SECTOR:?Missing EXPECTED_P2_START_SECTOR in layout file}"
: "${EXPECTED_P3_START_SECTOR:?Missing EXPECTED_P3_START_SECTOR in layout file}"
: "${EXPECTED_LOGICAL_SECTOR_SIZE:?Missing EXPECTED_LOGICAL_SECTOR_SIZE in layout file}"

trap cleanup EXIT

LIVE_ROOT_SOURCE=$(findmnt -n -o SOURCE /)
LIVE_ROOT_FSTYPE=$(findmnt -n -o FSTYPE /)

if [[ "$LIVE_ROOT_SOURCE" == "$EXPECTED_ROOT_MAPPER" ]]; then
  die "The target root filesystem is currently mounted as /. Boot from a live USB instead."
fi

case "$LIVE_ROOT_FSTYPE" in
  overlay|squashfs|tmpfs) ;;
  *)
    warn "Root filesystem type is '$LIVE_ROOT_FSTYPE', not the usual live USB overlay/squashfs."
    confirm_phrase "If you are absolutely sure this is a safe offline environment, continue." "LIVE-ENV-OK"
    ;;
esac

[[ -b "$EXPECTED_DISK" ]] || die "Expected disk not present: $EXPECTED_DISK"
[[ -b "$EXPECTED_EFI_PART" ]] || die "Expected EFI partition not present: $EXPECTED_EFI_PART"
[[ -b "$EXPECTED_BOOT_PART" ]] || die "Expected /boot partition not present: $EXPECTED_BOOT_PART"
[[ -b "$EXPECTED_LUKS_PART" ]] || die "Expected LUKS partition not present: $EXPECTED_LUKS_PART"

if [[ -e "/dev/mapper/$WORK_MAPPER_NAME" ]]; then
  die "Mapper already exists: /dev/mapper/$WORK_MAPPER_NAME"
fi

findmnt -rn -S "$EXPECTED_LUKS_PART" >/dev/null 2>&1 && die "$EXPECTED_LUKS_PART is mounted."

CURRENT_EFI_FS=$(blkid -o value -s TYPE "$EXPECTED_EFI_PART" || true)
CURRENT_BOOT_FS=$(blkid -o value -s TYPE "$EXPECTED_BOOT_PART" || true)
CURRENT_LUKS_FS=$(blkid -o value -s TYPE "$EXPECTED_LUKS_PART" || true)
CURRENT_LUKS_UUID=$(cryptsetup luksUUID "$EXPECTED_LUKS_PART")
CURRENT_LOGICAL_SECTOR_SIZE=$(blockdev --getss "$EXPECTED_DISK")
CURRENT_LUKS_OFFSET_BYTES=$(cryptsetup luksDump "$EXPECTED_LUKS_PART" | awk '/offset: .* \[bytes\]/{print $2; exit}')

[[ "$CURRENT_EFI_FS" == "$EXPECTED_EFI_FS" ]] || die "EFI filesystem changed. Expected '$EXPECTED_EFI_FS', got '$CURRENT_EFI_FS'."
[[ "$CURRENT_BOOT_FS" == "$EXPECTED_BOOT_FS" ]] || die "/boot filesystem changed. Expected '$EXPECTED_BOOT_FS', got '$CURRENT_BOOT_FS'."
[[ "$CURRENT_LUKS_FS" == "crypto_LUKS" ]] || die "Expected crypto_LUKS on $EXPECTED_LUKS_PART, got '$CURRENT_LUKS_FS'."
[[ "$CURRENT_LUKS_UUID" == "$EXPECTED_LUKS_UUID" ]] || die "LUKS UUID changed. Expected '$EXPECTED_LUKS_UUID', got '$CURRENT_LUKS_UUID'."
[[ "$CURRENT_LOGICAL_SECTOR_SIZE" == "$EXPECTED_LOGICAL_SECTOR_SIZE" ]] || die "Logical sector size changed. Expected '$EXPECTED_LOGICAL_SECTOR_SIZE', got '$CURRENT_LOGICAL_SECTOR_SIZE'."
[[ "$CURRENT_LUKS_OFFSET_BYTES" == "$EXPECTED_LUKS_DATA_OFFSET_BYTES" ]] || die "LUKS data offset changed. Expected '$EXPECTED_LUKS_DATA_OFFSET_BYTES', got '$CURRENT_LUKS_OFFSET_BYTES'."

P1_LINE=$(extract_parted_line "$EXPECTED_DISK" 1)
P2_LINE=$(extract_parted_line "$EXPECTED_DISK" 2)
P3_LINE=$(extract_parted_line "$EXPECTED_DISK" 3)
[[ -n "$P1_LINE" && -n "$P2_LINE" && -n "$P3_LINE" ]] || die "Expected partitions 1, 2, and 3 to exist on $EXPECTED_DISK."

CURRENT_P1_START=$(strip_sector_suffix "$(awk -F: '{print $2}' <<<"$P1_LINE")")
CURRENT_P2_START=$(strip_sector_suffix "$(awk -F: '{print $2}' <<<"$P2_LINE")")
CURRENT_P3_START=$(strip_sector_suffix "$(awk -F: '{print $2}' <<<"$P3_LINE")")
CURRENT_P3_END=$(strip_sector_suffix "$(awk -F: '{print $3}' <<<"$P3_LINE")")

[[ "$CURRENT_P1_START" == "$EXPECTED_P1_START_SECTOR" ]] || die "Partition 1 start sector changed."
[[ "$CURRENT_P2_START" == "$EXPECTED_P2_START_SECTOR" ]] || die "Partition 2 start sector changed."
[[ "$CURRENT_P3_START" == "$EXPECTED_P3_START_SECTOR" ]] || die "Partition 3 start sector changed."

TARGET_PARTITION_BYTES=$((TARGET_PARTITION_SIZE_TIB * 1024 * 1024 * 1024 * 1024))
(( TARGET_PARTITION_BYTES % CURRENT_LOGICAL_SECTOR_SIZE == 0 )) || die "Target partition size is not divisible by the disk logical sector size."
TARGET_PARTITION_SECTORS=$((TARGET_PARTITION_BYTES / CURRENT_LOGICAL_SECTOR_SIZE))
TARGET_P3_END=$((CURRENT_P3_START + TARGET_PARTITION_SECTORS - 1))
TARGET_PAYLOAD_BYTES=$((TARGET_PARTITION_BYTES - CURRENT_LUKS_OFFSET_BYTES))
CURRENT_P3_SIZE_SECTORS=$((CURRENT_P3_END - CURRENT_P3_START + 1))

(( TARGET_PARTITION_SECTORS > 0 )) || die "Calculated target partition size is invalid."
(( TARGET_P3_END < CURRENT_P3_END )) || die "Target partition end is not smaller than the current end."
(( TARGET_P3_END > CURRENT_P3_START )) || die "Target partition end is not beyond the partition start."
(( TARGET_PARTITION_BYTES > CURRENT_LUKS_OFFSET_BYTES )) || die "Target partition is smaller than the LUKS metadata offset."

echo "Layout verification passed."
echo "  Disk:                    $EXPECTED_DISK"
echo "  LUKS partition:          $EXPECTED_LUKS_PART"
echo "  Current partition 3 end: $CURRENT_P3_END"
echo "  Target partition 3 end:  $TARGET_P3_END"
echo "  Current p3 sectors:      $CURRENT_P3_SIZE_SECTORS"
echo "  Target p3 sectors:       $TARGET_PARTITION_SECTORS"
echo "  Target partition bytes:  $TARGET_PARTITION_BYTES"
echo "  LUKS data offset bytes:  $CURRENT_LUKS_OFFSET_BYTES"
echo "  Max payload bytes after shrink: $TARGET_PAYLOAD_BYTES"
echo "  Requested ext4 shrink target:   $FS_TARGET"

confirm_phrase "The script will now open the LUKS container and run an offline filesystem check." "OPEN-AND-FSCK"

cryptsetup luksOpen "$EXPECTED_LUKS_PART" "$WORK_MAPPER_NAME"
e2fsck -f "/dev/mapper/$WORK_MAPPER_NAME"

confirm_phrase "The next step will shrink the ext4 filesystem to '$FS_TARGET'. This is destructive if the target is too small." "SHRINK-FILESYSTEM"

resize2fs "/dev/mapper/$WORK_MAPPER_NAME" "$FS_TARGET"
e2fsck -f "/dev/mapper/$WORK_MAPPER_NAME"

ACTUAL_FS_BYTES=$(current_fs_bytes "/dev/mapper/$WORK_MAPPER_NAME")
MARGIN_BYTES=$((TARGET_PAYLOAD_BYTES - ACTUAL_FS_BYTES))

(( MARGIN_BYTES > 0 )) || die "Resized filesystem does not fit inside the requested final partition."

echo
echo "Resized filesystem summary:"
echo "  Actual ext4 bytes:       $ACTUAL_FS_BYTES"
echo "  Available payload bytes: $TARGET_PAYLOAD_BYTES"
echo "  Margin bytes:            $MARGIN_BYTES"

if (( MARGIN_BYTES < 134217728 )); then
  warn "Margin is below 128 MiB. That is tighter than this script considers comfortable."
  confirm_phrase "Proceed only if you have checked the math and accept the narrow margin." "TIGHT-MARGIN-ACCEPTED"
fi

confirm_phrase "The next step will close the LUKS mapping and shrink partition 3 to end sector $TARGET_P3_END." "SHRINK-PARTITION"

cryptsetup luksClose "$WORK_MAPPER_NAME"
parted "$EXPECTED_DISK" unit s resizepart 3 "$TARGET_P3_END"
partprobe "$EXPECTED_DISK" || die "partprobe failed. Reboot the live USB before attempting any further changes."

cryptsetup luksOpen "$EXPECTED_LUKS_PART" "$WORK_MAPPER_NAME"
e2fsck -f "/dev/mapper/$WORK_MAPPER_NAME"

mkdir -p "$VERIFY_MOUNTPOINT"
mount -o ro "/dev/mapper/$WORK_MAPPER_NAME" "$VERIFY_MOUNTPOINT"

echo
echo "Mounted read-only for a quick sanity check at $VERIFY_MOUNTPOINT"
find "$VERIFY_MOUNTPOINT" -mindepth 1 -maxdepth 1 | sed -n '1,20p'

umount "$VERIFY_MOUNTPOINT"
cryptsetup luksClose "$WORK_MAPPER_NAME"

echo
echo "Success."
echo "Partition shrink completed and the filesystem passed post-shrink checks."
echo "You should still reboot and inspect the system before allocating the freed space to Windows."
