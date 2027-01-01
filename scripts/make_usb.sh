#!/usr/bin/env bash
# Create the SREP setup USB stick. WIPES the target disk completely.
# The stick boots the UEFI Shell once; startup.nsh registers the SREP driver
# that install_esp.sh already staged on the internal ESP.
# Usage: sudo ./scripts/make_usb.sh /dev/sdX
set -euo pipefail

usage() {
    echo "Usage: sudo $0 /dev/sdX" >&2
    exit 1
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1 (usage: sudo $0 /dev/sdX)"
            ;;
        *)
            break
            ;;
    esac
done

[[ $# -eq 1 ]] || usage

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PAYLOAD_DIR="$REPO_ROOT/payload"
SHELL_EFI="$PAYLOAD_DIR/EFI/Boot/BOOTX64_SHELL.efi"
STARTUP_NSH="$PAYLOAD_DIR/startup.nsh"

for f in "$SHELL_EFI" "$STARTUP_NSH"; do
    [[ -f "$f" ]] || die "payload file missing: $f"
done

for tool in sfdisk mkfs.vfat mmd mcopy; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool (install mtools/dosfstools/util-linux)"
done

[[ $EUID -eq 0 ]] || die "must be run as root: sudo $0 $1"

# --- Soft prerequisite check: is SREP staged on the internal ESP? ------------

# The stick carries no SREP binary; startup.nsh registers the copy that
# install_esp put on the internal ESP. Detect a mounted ESP read-only (no
# mounting, no writes) and warn if SREP is not there yet. Non-fatal.
ESP_MOUNT=""
for mp in /boot/efi /efi /boot; do
    if [[ "$(findmnt -n -o FSTYPE -M "$mp" 2>/dev/null || true)" == "vfat" ]]; then
        ESP_MOUNT="$mp"
        break
    fi
done
if [[ -n "$ESP_MOUNT" && ! -f "$ESP_MOUNT/EFI/SREP/BOOTX64.efi" ]]; then
    cat >&2 <<EOF
WARNING: $ESP_MOUNT has no EFI/SREP/BOOTX64.efi.
         This stick only runs the UEFI Shell autorun; SREP must already be
         staged on the internal ESP. Run scripts/install_esp.sh first, or the
         stick will report FAILED.
EOF
fi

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

echo "Copying setup payload to $PART..." >&2
mmd -i "$PART" ::/EFI ::/EFI/Boot
# The UEFI Shell is the default boot file so the firmware auto-boots it.
mcopy -i "$PART" "$SHELL_EFI" ::/EFI/Boot/BOOTX64.efi
mcopy -i "$PART" "$STARTUP_NSH" ::/startup.nsh
sync

cat <<EOF

Setup stick $DEV is ready.

Next steps:
  1. Make sure scripts/install_esp.sh has been run first - the stick needs
     SREP already staged on the internal ESP (it carries no SREP itself).
  2. Reboot, press F12 (boot menu) and select the USB. The UEFI Shell runs
     startup.nsh automatically and registers the SREP driver.
  3. Remove the stick when the success screen says so. F2 now shows the
     Advanced tab on every boot.
EOF
