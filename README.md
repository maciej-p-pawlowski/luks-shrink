# LUKS Root Shrink Helper

This directory contains two Bash scripts for shrinking a direct `LUKS2 -> ext4 /`
root partition from an installed Ubuntu system down to a smaller size from a live
USB session.

The scripts are intentionally conservative:

- They inspect the live layout instead of trusting old assumptions.
- They record the expected layout from the installed Ubuntu system and compare it
  again from the live session.
- They stop before destructive steps unless you type explicit confirmation phrases.
- They use exact sector math for the partition resize.
- They are meant to be run interactively from a terminal, not with piped stdin.

For automated testing only, the scripts also support `LUKS_RESIZE_CONFIRM_FILE`
as a way to feed confirmation phrases without a TTY. That is used by the mock
test harness and is not intended for normal operation.

## Files

- `prepare_direct_luks_root_resize.sh`
  - Run from the installed Ubuntu system.
  - Verifies the system looks like `EFI + /boot + LUKS2(ext4 root)`.
  - Creates a LUKS header backup.
  - Writes a layout file for the live USB script.

- `shrink_direct_luks_root_from_live_usb.sh`
  - Run only from the Ubuntu live USB session.
  - Re-validates the layout.
  - Runs `e2fsck`, `resize2fs`, calculates the target end sector, shrinks the
    partition, then reopens and verifies the filesystem.

- `run_mock_tests.sh`
  - Run from WSL or Linux.
  - Exercises both scripts against mocked `findmnt`, `lsblk`, `parted`,
    `cryptsetup`, `resize2fs`, and related commands.
  - Does not touch any real block devices.

## Example Workflow

### 1. On the installed Ubuntu system

```bash
chmod +x prepare_direct_luks_root_resize.sh
sudo ./prepare_direct_luks_root_resize.sh \
  --backup-file /media/ubuntu/External/nvme1n1p3.luks-header.img \
  --output-file /media/ubuntu/External/nvme1n1p3.layout.env
```

### 2. On the live USB session

```bash
chmod +x shrink_direct_luks_root_from_live_usb.sh
sudo ./shrink_direct_luks_root_from_live_usb.sh \
  --layout-file /media/ubuntu/External/nvme1n1p3.layout.env \
  --target-partition-size-tib 1 \
  --fs-target 950G
```

### 3. Optional: validate the scripts in WSL/Linux with mocks

```bash
chmod +x run_mock_tests.sh
sudo ./run_mock_tests.sh
```

## Notes

- `--target-partition-size-tib 1` means **1 TiB total partition size**, not 1.0 TB.
- `--fs-target 950G` is the offline `resize2fs` target and is intentionally smaller
  than the final partition payload to leave margin.
- The live USB script does **not** regrow the filesystem to fill the new container.
  That is deliberate. Leaving margin is safer.
- Let Windows create its own partition from the free space unless you have a
  specific reason to format it yourself from Linux.
