#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PREP_SCRIPT="$SCRIPT_DIR/prepare_direct_luks_root_resize.sh"
LIVE_SCRIPT="$SCRIPT_DIR/shrink_direct_luks_root_from_live_usb.sh"

[[ $EUID -eq 0 ]] || {
  echo "ERROR: run this test harness as root so it can create temporary /dev/mapper mock nodes." >&2
  exit 1
}

WORKDIR=$(mktemp -d)
MOCK_BIN="$WORKDIR/mock-bin"
STATE_DIR="$WORKDIR/state"
OUTPUT_DIR="$WORKDIR/output"

cleanup() {
  rm -f /dev/mapper/mock_crypt_resize /dev/mapper/mock_busy_mapper 2>/dev/null || true
  rm -f /dev/nvme1n1 /dev/nvme1n1p1 /dev/nvme1n1p2 /dev/nvme1n1p3 2>/dev/null || true
  rm -rf "$WORKDIR"
}

trap cleanup EXIT

mkdir -p "$MOCK_BIN" "$STATE_DIR" "$OUTPUT_DIR"
mkdir -p /dev/mapper
rm -f /dev/nvme1n1 /dev/nvme1n1p1 /dev/nvme1n1p2 /dev/nvme1n1p3
mknod /dev/nvme1n1 b 240 0
mknod /dev/nvme1n1p1 b 240 1
mknod /dev/nvme1n1p2 b 240 2
mknod /dev/nvme1n1p3 b 240 3

cat >"$MOCK_BIN/mock-dispatch" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

cmd=$(basename "$0")
state_dir=${MOCK_STATE_DIR:?}
log_file="$state_dir/commands.log"

log_cmd() {
  printf '%s %s\n' "$cmd" "$*" >>"$log_file"
}

read_fs_bytes() {
  if [[ -f "$state_dir/fs_bytes" ]]; then
    cat "$state_dir/fs_bytes"
  else
    printf '%s\n' "${MOCK_INITIAL_FS_BYTES:-816043786240}"
  fi
}

ensure_mapper_dir() {
  mkdir -p /dev/mapper
}

case "$cmd" in
  findmnt)
    if [[ "$#" -ge 3 && "$1" == "-n" && "$2" == "-o" && "$3" == "SOURCE" && "$4" == "/" ]]; then
      printf '%s\n' "${MOCK_FINDMNT_ROOT_SOURCE:-/dev/mapper/ubuntu-root}"
      exit 0
    fi
    if [[ "$#" -ge 3 && "$1" == "-n" && "$2" == "-o" && "$3" == "SOURCE" && "$4" == "/boot" ]]; then
      printf '%s\n' "/dev/nvme1n1p2"
      exit 0
    fi
    if [[ "$#" -ge 3 && "$1" == "-n" && "$2" == "-o" && "$3" == "SOURCE" && "$4" == "/boot/efi" ]]; then
      printf '%s\n' "/dev/nvme1n1p1"
      exit 0
    fi
    if [[ "$#" -ge 3 && "$1" == "-n" && "$2" == "-o" && "$3" == "FSTYPE" && "$4" == "/" ]]; then
      printf '%s\n' "${MOCK_FINDMNT_ROOT_FSTYPE:-overlay}"
      exit 0
    fi
    if [[ "$#" -ge 3 && "$1" == "-rn" && "$2" == "-S" ]]; then
      exit 1
    fi
    echo "Unhandled findmnt args: $*" >&2
    exit 2
    ;;
  cryptsetup)
    subcmd=${1:-}
    shift || true
    case "$subcmd" in
      status)
        cat <<STATUS
/dev/mapper/ubuntu-root is active and is in use.
  type:    LUKS2
  cipher:  aes-xts-plain64
  keysize: 512 bits
  device:  /dev/nvme1n1p3
STATUS
        ;;
      luksUUID)
        printf '%s\n' "${MOCK_LUKS_UUID:-9f9fc2ef-2ce1-4833-8896-9ac101dc2fa5}"
        ;;
      luksDump)
        cat <<DUMP
LUKS header information
Version:        2
UUID:           ${MOCK_LUKS_UUID:-9f9fc2ef-2ce1-4833-8896-9ac101dc2fa5}
Data segments:
  0: crypt
        offset: ${MOCK_LUKS_OFFSET_BYTES:-16777216} [bytes]
        length: (whole device)
DUMP
        ;;
      luksHeaderBackup)
        log_cmd "luksHeaderBackup $*"
        device=$1
        backup_flag=$2
        backup_file=$3
        [[ "$backup_flag" == "--header-backup-file" ]] || exit 3
        mkdir -p "$(dirname "$backup_file")"
        printf 'mock header backup for %s\n' "$device" >"$backup_file"
        ;;
      luksOpen)
        log_cmd "luksOpen $*"
        ensure_mapper_dir
        mapper_name=$2
        : >"/dev/mapper/$mapper_name"
        ;;
      luksClose)
        log_cmd "luksClose $*"
        rm -f "/dev/mapper/$1"
        ;;
      *)
        echo "Unhandled cryptsetup subcommand: $subcmd" >&2
        exit 2
        ;;
    esac
    ;;
  blkid)
    device=${@: -1}
    case "$device" in
      /dev/mapper/ubuntu-root|/dev/mapper/mock_crypt_resize) printf '%s\n' "ext4" ;;
      /dev/nvme1n1p1) printf '%s\n' "vfat" ;;
      /dev/nvme1n1p2) printf '%s\n' "ext4" ;;
      /dev/nvme1n1p3) printf '%s\n' "crypto_LUKS" ;;
      *) exit 2 ;;
    esac
    ;;
  lsblk)
    if [[ "$1" == "-no" && "$2" == "PKNAME" && "$3" == "/dev/nvme1n1p3" ]]; then
      printf '%s\n' "nvme1n1"
      exit 0
    fi
    if [[ "$1" == "-no" && "$2" == "PARTN" && "$3" == "/dev/nvme1n1p3" ]]; then
      printf '%s\n' "3"
      exit 0
    fi
    if [[ "$1" == "-nrpo" && "$2" == "NAME,PARTN" && "$3" == "/dev/nvme1n1" ]]; then
      cat <<LSBLK
/dev/nvme1n1p1 1
/dev/nvme1n1p2 2
/dev/nvme1n1p3 3
LSBLK
      exit 0
    fi
    echo "Unhandled lsblk args: $*" >&2
    exit 2
    ;;
  parted)
    if [[ "$*" == *"print free"* ]]; then
      cat <<PARTED
BYT;
/dev/nvme1n1:3907029168s:nvme:512:512:gpt:Mock Disk:;
1:2048s:616447s:614400s:fat32::boot, esp;
2:616448s:9000000s:8383553s:ext4::;
3:9000001s:3907028991s:3898028991s:::;
PARTED
      exit 0
    fi
    if [[ "$#" -eq 6 && "$2" == "unit" && "$3" == "s" && "$4" == "resizepart" ]]; then
      log_cmd "$*"
      printf '%s\n' "$6" >"$state_dir/resizepart_end"
      exit 0
    fi
    echo "Unhandled parted args: $*" >&2
    exit 2
    ;;
  blockdev)
    [[ "$1" == "--getss" ]] || exit 2
    printf '%s\n' "512"
    ;;
  df)
    if [[ "$*" == "-B1 --output=used /" ]]; then
      printf 'Used\n%s\n' "${MOCK_DF_USED_BYTES:-536870912000}"
      exit 0
    fi
    if [[ "$*" == "-B1 --output=size /" ]]; then
      printf '1B-blocks\n%s\n' "${MOCK_DF_SIZE_BYTES:-1717986918400}"
      exit 0
    fi
    echo "Unhandled df args: $*" >&2
    exit 2
    ;;
  e2fsck)
    log_cmd "$*"
    ;;
  resize2fs)
    log_cmd "$*"
    printf '%s\n' "${MOCK_RESIZED_FS_BYTES:-816043786240}" >"$state_dir/fs_bytes"
    ;;
  dumpe2fs)
    fs_bytes=$(read_fs_bytes)
    block_size=4096
    block_count=$((fs_bytes / block_size))
    cat <<DUMP
Filesystem volume name:   mock
Block count:              $block_count
Block size:               $block_size
DUMP
    ;;
  mountpoint)
    [[ "$1" == "-q" ]] || exit 2
    if [[ -f "$state_dir/mounted_path" && "$(cat "$state_dir/mounted_path")" == "$2" ]]; then
      exit 0
    fi
    exit 1
    ;;
  mount)
    log_cmd "$*"
    target=${@: -1}
    mkdir -p "$target"
    printf '%s\n' "$target" >"$state_dir/mounted_path"
    touch "$target/mock-root-file"
    ;;
  umount)
    log_cmd "$*"
    rm -f "$state_dir/mounted_path"
    ;;
  partprobe)
    log_cmd "$*"
    if [[ "${MOCK_PARTPROBE_FAIL:-0}" == "1" ]]; then
      exit 1
    fi
    ;;
  *)
    echo "Unhandled mocked command: $cmd" >&2
    exit 2
    ;;
esac
EOF

chmod +x "$MOCK_BIN/mock-dispatch"

for mocked in findmnt cryptsetup blkid lsblk parted blockdev df e2fsck resize2fs dumpe2fs mountpoint mount umount partprobe; do
  ln -s "$MOCK_BIN/mock-dispatch" "$MOCK_BIN/$mocked"
done

run_test() {
  local name="$1"
  shift
  printf '==> %s\n' "$name"
  "$@"
  printf 'PASS %s\n\n' "$name"
}

assert_file_contains() {
  local file="$1"
  local needle="$2"
  grep -F "$needle" "$file" >/dev/null || {
    echo "Expected '$needle' in $file" >&2
    exit 1
  }
}

assert_equals() {
  local expected="$1"
  local actual="$2"
  [[ "$expected" == "$actual" ]] || {
    echo "Expected '$expected' but got '$actual'" >&2
    exit 1
  }
}

test_prepare_success() {
  : >"$STATE_DIR/commands.log"
  local backup_file="$OUTPUT_DIR/header-backup.img"
  local layout_file="$OUTPUT_DIR/layout.env"
  local confirm_file="$OUTPUT_DIR/prepare-confirm.txt"
  printf 'BACKUP-LUKS-HEADER\n' >"$confirm_file"

  env \
    PATH="$MOCK_BIN:/usr/sbin:/usr/bin:/sbin:/bin" \
    MOCK_STATE_DIR="$STATE_DIR" \
    MOCK_FINDMNT_ROOT_SOURCE="/dev/mapper/ubuntu-root" \
    LUKS_RESIZE_CONFIRM_FILE="$confirm_file" \
    "$PREP_SCRIPT" \
    --backup-file "$backup_file" \
    --output-file "$layout_file"

  [[ -f "$backup_file" ]] || exit 1
  [[ -f "$layout_file" ]] || exit 1
  assert_file_contains "$layout_file" "EXPECTED_LUKS_UUID='9f9fc2ef-2ce1-4833-8896-9ac101dc2fa5'"
}

test_live_rejects_layout_mismatch() {
  local layout_file="$OUTPUT_DIR/layout.env"
  if env \
    PATH="$MOCK_BIN:/usr/sbin:/usr/bin:/sbin:/bin" \
    MOCK_STATE_DIR="$STATE_DIR" \
    MOCK_FINDMNT_ROOT_SOURCE="overlay" \
    MOCK_FINDMNT_ROOT_FSTYPE="overlay" \
    MOCK_LUKS_UUID="00000000-0000-0000-0000-000000000000" \
    "$LIVE_SCRIPT" \
    --layout-file "$layout_file" \
    --work-mapper-name mock_busy_mapper \
    >/tmp/live-mismatch.out 2>/tmp/live-mismatch.err; then
    echo "Live script unexpectedly succeeded on layout mismatch" >&2
    exit 1
  fi

  assert_file_contains /tmp/live-mismatch.err "LUKS UUID changed"
}

test_live_success() {
  : >"$STATE_DIR/commands.log"
  rm -f "$STATE_DIR/fs_bytes" "$STATE_DIR/resizepart_end" "$STATE_DIR/mounted_path"

  local layout_file="$OUTPUT_DIR/layout.env"
  local confirm_file="$OUTPUT_DIR/live-confirm.txt"
  printf 'OPEN-AND-FSCK\nSHRINK-FILESYSTEM\nSHRINK-PARTITION\n' >"$confirm_file"

  env \
    PATH="$MOCK_BIN:/usr/sbin:/usr/bin:/sbin:/bin" \
    MOCK_STATE_DIR="$STATE_DIR" \
    MOCK_FINDMNT_ROOT_SOURCE="overlay" \
    MOCK_FINDMNT_ROOT_FSTYPE="overlay" \
    MOCK_RESIZED_FS_BYTES="816043786240" \
    LUKS_RESIZE_CONFIRM_FILE="$confirm_file" \
    "$LIVE_SCRIPT" \
    --layout-file "$layout_file" \
    --target-partition-size-tib 1 \
    --fs-target 950G \
    --work-mapper-name mock_crypt_resize \
    >/tmp/live-success.out 2>/tmp/live-success.err

  local resize_end
  resize_end=$(cat "$STATE_DIR/resizepart_end")
  assert_equals "2156483648" "$resize_end"
  assert_file_contains "$STATE_DIR/commands.log" "resize2fs /dev/mapper/mock_crypt_resize 950G"
  assert_file_contains "$STATE_DIR/commands.log" "parted /dev/nvme1n1 unit s resizepart 3 2156483648"
}

run_test "prepare_success" test_prepare_success
run_test "live_rejects_layout_mismatch" test_live_rejects_layout_mismatch
run_test "live_success" test_live_success

echo "All mock tests passed."
