#!/usr/bin/env bash
# Create a bootable SREP USB stick. WIPES the target disk completely.
# Usage: sudo ./scripts/make_usb.sh [--config PATH] /dev/sdX
set -euo pipefail

usage() {
    echo "Usage: sudo $0 [--config PATH] /dev/sdX" >&2
    exit 1
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

CFG_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)
            [[ $# -ge 2 ]] || die "--config needs a path argument (usage: sudo $0 [--config PATH] /dev/sdX)"
            CFG_ARG="$2"
            shift 2
            ;;
        --config=*)
            CFG_ARG="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1 (usage: sudo $0 [--config PATH] /dev/sdX)"
            ;;
        *)
            break
            ;;
    esac
done

[[ $# -eq 1 ]] || usage

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PAYLOAD_DIR="$REPO_ROOT/payload"
SREP_EFI="$PAYLOAD_DIR/EFI/Boot/BOOTX64.efi"
SHELL_EFI="$PAYLOAD_DIR/EFI/Boot/BOOTX64_SHELL.efi"
SREP_CFG="${CFG_ARG:-$REPO_ROOT/configs/lenovo_loq_15irx11_83sc.cfg}"
STARTUP_NSH="$PAYLOAD_DIR/startup.nsh"

[[ -f "$SREP_CFG" ]] || die "config file not found: $SREP_CFG
Pick one from $REPO_ROOT/configs/, or generate one for your BIOS with: python3 scripts/gen_config.py --bios <file>"
for f in "$SREP_EFI" "$SHELL_EFI" "$STARTUP_NSH"; do
    [[ -f "$f" ]] || die "payload file missing: $f"
done

for tool in sfdisk mkfs.vfat mmd mcopy; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool (install mtools/dosfstools/util-linux)"
done

[[ $EUID -eq 0 ]] || die "must be run as root: sudo $0 $1"

# --- Resolve target disk -----------------------------------------------------

[[ -b "$1" ]] || die "block device not found: $1"
DEV="$(realpath "$1")"
NAME="$(basename "$DEV")"

# If a partition was given (e.g. /dev/sdb1, /dev/nvme0n1p1), use its parent disk.
if [[ -e "/sys/class/block/$NAME/partition" ]]; then
    NAME="$(basename "$(realpath "/sys/class/block/$NAME/..")")"
    DEV="/dev/$NAME"
fi

[[ -d "/sys/block/$NAME" ]] || die "$1 is not a whole-disk block device"

# Map any block device name to the whole disk that contains it.
disk_of() {
    local n="$1"
    if [[ -e "/sys/class/block/$n/partition" ]]; then
        basename "$(realpath "/sys/class/block/$n/..")"
    else
        echo "$n"
    fi
}

# Refuse if the disk or any of its partitions is mounted.
MOUNTED_SRC=""
while read -r src _; do
    n="${src#/dev/}"
    [[ "$n" == "$src" ]] && continue
    [[ -e "/sys/class/block/$n" ]] || continue
    if [[ "$(disk_of "$n")" == "$NAME" ]]; then
        MOUNTED_SRC="$src"
        break
    fi
done < /proc/mounts
[[ -z "$MOUNTED_SRC" ]] || die "$DEV is mounted ($MOUNTED_SRC). Unmount all partitions first."

# Refuse if the root filesystem lives on this disk.
ROOT_SRC="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
ROOT_SRC="${ROOT_SRC%%[*}"   # strip btrfs subvolume suffix, e.g. /dev/sda2[/@]
ROOT_DEV="$(realpath -e "$ROOT_SRC" 2>/dev/null || true)"
if [[ -n "$ROOT_DEV" && -e "/sys/class/block/$(basename "$ROOT_DEV")" ]]; then
    ROOT_DISK="$(disk_of "$(basename "$ROOT_DEV")")"
    [[ "$ROOT_DISK" != "$NAME" ]] || die "$DEV hosts the root filesystem ($ROOT_SRC). Refusing to wipe the running system disk."
fi

MODEL="unknown"
if [[ -r "/sys/block/$NAME/device/model" ]]; then
    MODEL="$(tr -s ' ' <"/sys/block/$NAME/device/model" | sed 's/^ *//;s/ *$//')"
    [[ -n "$MODEL" ]] || MODEL="unknown"
fi
SIZE_BYTES=$(( $(cat "/sys/block/$NAME/size") * 512 ))
SIZE_H="$(numfmt --to=iec-i --suffix=B "$SIZE_BYTES")"

# --- Confirm -----------------------------------------------------------------

cat >&2 <<EOF
Target disk : $DEV
Model       : $MODEL
Size        : $SIZE_H ($SIZE_BYTES bytes)

WARNING: EVERYTHING ON $DEV WILL BE PERMANENTLY WIPED.
EOF

read -r -p "Type 'yes' to continue: " CONFIRM || true
[[ "$CONFIRM" == "yes" ]] || die "aborted"

# --- Partition + format ------------------------------------------------------

MIN_BYTES=$((64 * 1024 * 1024))
(( SIZE_BYTES >= MIN_BYTES )) || die "$DEV is too small for a FAT32 partition (need >= 64 MiB)"

echo "Partitioning $DEV (MBR, single FAT32 partition)..." >&2
sfdisk --wipe always --wipe-partitions always "$DEV" >/dev/null <<'SFDISK'
label: dos
, , 0c
SFDISK

# Ask the kernel to rescan the partition table (helps on loop devices and
# slow card readers; harmless on real USB disks).
command -v partprobe >/dev/null 2>&1 && partprobe "$DEV" 2>/dev/null || true

# Partition node: nvme0n1 -> nvme0n1p1, sdb -> sdb1
if [[ "$NAME" =~ [0-9]$ ]]; then
    PART="${DEV}p1"
else
    PART="${DEV}1"
fi

for _ in $(seq 1 20); do
    [[ -b "$PART" ]] && break
    sleep 0.5
done
[[ -b "$PART" ]] || die "partition $PART did not appear after partitioning"

echo "Formatting $PART as FAT32..." >&2
mkfs.vfat -F 32 -n SREP "$PART" >/dev/null

# --- Copy payload with mtools (no mounting) ----------------------------------

echo "Copying payload to $PART..." >&2
mmd -i "$PART" ::/EFI ::/EFI/Boot
mcopy -i "$PART" "$SREP_EFI" "$SHELL_EFI" ::/EFI/Boot/
# SREP reads its config from the device root as SREP_Config.cfg — copy under
# that name regardless of the source config's filename.
mcopy -i "$PART" "$SREP_CFG" ::/SREP_Config.cfg
mcopy -i "$PART" "$STARTUP_NSH" ::/
sync

cat <<EOF

USB stick $DEV is ready.

Next steps (one-shot unlock):
  1. Reboot and press F12 (boot menu), select the USB UEFI entry.
     SREP runs and patches the BIOS setup in memory, then returns to the boot menu.
  2. At the boot menu, press F2 to enter setup - the Advanced tab should be visible.
     NOTE: the patch is memory-only and lasts only for this boot session;
     a fresh reboot loads unpatched firmware.
To make the unlock persistent (active on every boot), see "Persistent install" in README.md.
EOF
