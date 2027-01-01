#!/usr/bin/env bash
# Install SREP on the internal EFI System Partition and build the SREP setup
# USB stick - the whole setup in one script.
#
# The config is chosen by matching this machine's DMI against
# configs/catalog.json (python3 is required).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PAYLOAD_DIR="$REPO_ROOT/payload"
SRC_SREP_EFI="$PAYLOAD_DIR/EFI/Boot/BOOTX64.efi"
SHELL_EFI="$PAYLOAD_DIR/EFI/Boot/BOOTX64_SHELL.efi"
STARTUP_NSH="$PAYLOAD_DIR/startup.nsh"
CATALOG="$REPO_ROOT/configs/catalog.json"
DMI_DIR="/sys/class/dmi/id"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: sudo scripts/install.sh [--check] [--esp PATH] [--skip-usb] [USB_DEVICE]

  --check     print the detected machine and the config that
              configs/catalog.json selects for it (0 = supported, 1 = no
              config yet). Diagnostics only: writes nothing, no root needed.
  --esp PATH  ESP mount point or block device (default: auto-detect)
  --skip-usb  do not build the setup USB stick
  USB_DEVICE  whole-disk block device for the stick, e.g. /dev/sdb
              (default: numbered menu of removable USB disks)

The config is chosen by matching this machine's DMI against
configs/catalog.json, so python3 is required.
EOF
}

# --- Arguments ---------------------------------------------------------------
CHECK=0
ESP_ARG=""
SKIP_USB=0
USB_DEV_ARG=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)
            CHECK=1
            shift
            ;;
        --esp)
            [[ $# -ge 2 ]] || die "--esp needs a path argument (see --help)"
            ESP_ARG="$2"
            shift 2
            ;;
        --esp=*)
            ESP_ARG="${1#*=}"
            shift
            ;;
        --skip-usb)
            SKIP_USB=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1 (see --help)"
            ;;
        *)
            [[ -z "$USB_DEV_ARG" ]] || die "unexpected extra argument: $1 (see --help)"
            USB_DEV_ARG="$1"
            shift
            ;;
    esac
done
if [[ $# -gt 0 ]]; then
    [[ -z "$USB_DEV_ARG" ]] || die "unexpected extra argument: $1 (see --help)"
    USB_DEV_ARG="$1"
    shift
fi
[[ $# -eq 0 ]] || die "unexpected extra argument: $1 (see --help)"

# --- Machine detection (DMI) -------------------------------------------------
read_dmi() {
    local f="$DMI_DIR/$1" v=""
    if [[ -r "$f" ]]; then
        v="$(head -n 1 "$f" 2>/dev/null || true)"
    fi
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

VENDOR="$(read_dmi sys_vendor)"
MTM="$(read_dmi product_name)"
FAMILY="$(read_dmi product_family)"
BIOS_VERSION="$(read_dmi bios_version)"

show_machine_info() {
    echo "Machine detected:"
    echo "  Vendor : ${VENDOR:-(unknown)}"
    echo "  Model  : ${MTM:-(unknown)}  (MTM)"
    echo "  Family : ${FAMILY:-(unknown)}"
    echo "  BIOS   : ${BIOS_VERSION:-(unknown)}"
}

unsupported_next_steps() {
    cat <<'EOF'
No config exists for this machine yet. To add support:
  1. Download your model's BIOS update from your vendor's support site
     (Lenovo: https://pcsupport.lenovo.com)
  2. python3 scripts/gen_config.py --bios <downloaded .exe>
     (discovers the form-set patterns and writes configs/<device>.cfg
     plus a catalog entry)
  3. Run this script again.
EOF
}

# Print "<config file name>\n<device name>" for the catalog entry matching
# this machine, or exit 1 when the catalog has no match.
# Match rule: bios_version starts with bios_prefix AND (product_name == mtm
# OR product_family == family); an entry with neither mtm nor family matches
# on bios_prefix alone.
match_config() {
    [[ -f "$CATALOG" ]] || return 1
    python3 - "$CATALOG" "$MTM" "$FAMILY" "$BIOS_VERSION" <<'PY'
import json
import sys

catalog_path, mtm, family, bios = sys.argv[1:5]
mtm_l = mtm.strip().lower()
family_l = family.strip().lower()
bios_u = bios.strip().upper()
if not bios_u:
    sys.exit(1)
try:
    with open(catalog_path, encoding="utf-8") as fh:
        devices = json.load(fh).get("devices", [])
except (OSError, ValueError):
    sys.exit(1)


def norm(value):
    return (value or "").strip()


for entry in devices:
    if not isinstance(entry, dict):
        continue
    prefix = norm(entry.get("bios_prefix")).upper()
    if not prefix or not bios_u.startswith(prefix):
        continue
    e_mtm = norm(entry.get("mtm")).lower()
    e_family = norm(entry.get("family")).lower()
    if not e_mtm and not e_family:
        matched = True
    else:
        matched = bool(e_mtm and mtm_l == e_mtm) or bool(
            e_family and family_l == e_family)
    if not matched:
        continue
    config = norm(entry.get("config"))
    if not config:
        continue
    print(config)
    print(norm(entry.get("device")) or config)
    sys.exit(0)
sys.exit(1)
PY
}

command -v python3 >/dev/null 2>&1 || die "python3 is required (matches this machine against configs/catalog.json)"

MATCH="$(match_config || true)"
CFG_NAME="$(sed -n '1p' <<<"$MATCH")"
DEVICE_LABEL="$(sed -n '2p' <<<"$MATCH")"

if [[ -z "$CFG_NAME" ]]; then
    show_machine_info
    unsupported_next_steps
    exit 1
fi

CFG_PATH="$REPO_ROOT/configs/$CFG_NAME"
if [[ ! -f "$CFG_PATH" ]]; then
    show_machine_info
    die "configs/catalog.json selects $CFG_NAME for this machine, but configs/$CFG_NAME is missing. Regenerate it with: python3 scripts/gen_config.py --bios <BIOS .exe>"
fi

show_machine_info
echo "  Config : configs/$CFG_NAME  ($DEVICE_LABEL)"

if [[ $CHECK -eq 1 ]]; then
    echo "SUPPORTED: this machine matches configs/$CFG_NAME."
    exit 0
fi

[[ $EUID -eq 0 ]] || die "must be run as root: sudo $0"

# --- ESP step ----------------------------------------------------------------
TEMP_MOUNT=""
cleanup() {
    if [[ -n "$TEMP_MOUNT" ]]; then
        sync
        umount "$TEMP_MOUNT" 2>/dev/null || true
        rmdir "$TEMP_MOUNT" 2>/dev/null || true
    fi
}
trap cleanup EXIT

ESP_MOUNT=""

find_mounted_esp() {
    local mp src fstype
    for mp in /boot/efi /efi /boot; do
        fstype="$(findmnt -n -o FSTYPE -M "$mp" 2>/dev/null || true)"
        src="$(findmnt -n -o SOURCE -M "$mp" 2>/dev/null || true)"
        if [[ -n "$src" && "$fstype" == "vfat" ]]; then
            echo "$mp"
            return 0
        fi
    done
    return 1
}

find_esp_partition() {
    local line name ptype
    # Prefer partitions with the EFI System Partition type GUID.
    while IFS= read -r line; do
        name="$(sed -n 's/.*NAME="\([^"]*\)".*/\1/p' <<<"$line")"
        ptype="$(sed -n 's/.*PARTTYPE="\([^"]*\)".*/\1/p' <<<"$line")"
        if [[ -n "$name" && "${ptype,,}" == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ]]; then
            echo "$name"
            return 0
        fi
    done < <(lsblk -Prno NAME,PARTTYPE 2>/dev/null || true)
    # Fallback: first vfat partition.
    local dev
    while IFS= read -r dev; do
        if [[ -n "$dev" ]]; then
            echo "$dev"
            return 0
        fi
    done < <(blkid -t TYPE=vfat -o device 2>/dev/null || true)
    return 1
}

mount_esp_device() {
    local dev="$1" fstype existing
    [[ -b "$dev" ]] || die "not a block device: $dev"
    # Reuse an existing mount point if the device is already mounted.
    existing="$(findmnt -n -o TARGET -S "$dev" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$existing" ]]; then
        ESP_MOUNT="$existing"
        return 0
    fi
    fstype="$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)"
    [[ "$fstype" == "vfat" ]] || die "$dev is not a vfat filesystem (detected: ${fstype:-unknown})"
    TEMP_MOUNT="$(mktemp -d /tmp/srep-esp.XXXXXX)"
    mount -t vfat "$dev" "$TEMP_MOUNT" || die "failed to mount $dev"
    ESP_MOUNT="$TEMP_MOUNT"
}

if [[ -n "$ESP_ARG" ]]; then
    if [[ -d "$ESP_ARG" ]]; then
        fstype="$(findmnt -n -o FSTYPE -M "$ESP_ARG" 2>/dev/null || true)"
        [[ "$fstype" == "vfat" ]] || die "$ESP_ARG is not a mounted vfat filesystem"
        ESP_MOUNT="$ESP_ARG"
    elif [[ -b "$ESP_ARG" ]]; then
        mount_esp_device "$ESP_ARG"
    else
        die "--esp: $ESP_ARG is neither a block device nor a directory"
    fi
else
    ESP_MOUNT="$(find_mounted_esp || true)"
    if [[ -z "$ESP_MOUNT" ]]; then
        ESP_DEV="$(find_esp_partition || true)"
        [[ -n "$ESP_DEV" ]] || die "could not locate an EFI System Partition; pass one explicitly with --esp /dev/nvme0n1p1"
        mount_esp_device "$ESP_DEV"
    fi
fi
[[ -d "$ESP_MOUNT" ]] || die "ESP mount point not found: $ESP_MOUNT"

ESP_STATE="installed"

if [[ -e "$ESP_MOUNT/EFI/SREP/BOOTX64.efi" ]]; then
    echo "SREP is already installed on $ESP_MOUNT."
    choice=""
    if [[ -t 0 ]]; then
        printf 'Choose [k]eep, [r]einstall or [d]elete (remove) [default: keep]: '
        IFS= read -r choice || choice=""
    elif IFS= read -r choice; then
        echo "Using input: ${choice:-keep}"
    else
        echo "No TTY and no input on stdin; defaulting to keep."
        choice="keep"
    fi
    case "${choice,,}" in
        ""|k|keep)          choice="keep" ;;
        r|reinstall)        choice="reinstall" ;;
        d|delete|remove|rm) choice="remove" ;;
        *) die "unknown choice: $choice (expected keep, reinstall or remove)" ;;
    esac
    case "$choice" in
        keep)
            status=0
            echo "Verifying existing installation on $ESP_MOUNT against the payload:"
            if cmp -s "$SRC_SREP_EFI" "$ESP_MOUNT/EFI/SREP/BOOTX64.efi"; then
                echo "  EFI/SREP/BOOTX64.efi matches payload"
            else
                echo "  EFI/SREP/BOOTX64.efi DIFFERS from payload" >&2
                status=1
            fi
            if cmp -s "$CFG_PATH" "$ESP_MOUNT/SREP_Config.cfg"; then
                echo "  SREP_Config.cfg matches config $CFG_NAME"
            else
                echo "  SREP_Config.cfg DIFFERS from config $CFG_NAME" >&2
                status=1
            fi
            if cmp -s "$CFG_PATH" "$ESP_MOUNT/EFI/SREP/SREP_Config.cfg"; then
                echo "  EFI/SREP/SREP_Config.cfg matches config $CFG_NAME"
            else
                echo "  EFI/SREP/SREP_Config.cfg DIFFERS from config $CFG_NAME" >&2
                status=1
            fi
            if [[ $status -ne 0 ]]; then
                die "existing installation does not match the payload/config; re-run and choose reinstall to fix."
            fi
            echo "Existing installation kept; nothing was changed."
            ESP_STATE="kept"
            ;;
        remove)
            rm -rf "$ESP_MOUNT/EFI/SREP"
            rm -f "$ESP_MOUNT/SREP_Config.cfg"
            sync
            cat <<EOF
Removed SREP from the ESP mounted at $ESP_MOUNT:
  EFI/SREP/
  SREP_Config.cfg
Remaining manual step - remove the registered driver entry (the OS cannot
modify UEFI boot variables). The setup stick is still needed for this:
  1. Boot the setup stick and hold ESC at the "skip startup.nsh" prompt to get
     an interactive UEFI Shell.
  2. Run:
       bcfg driver rm 0
       bcfg driver dump
     (bcfg driver dump must no longer list SREP-Patch)
  3. Type exit, remove the stick and reboot.
EOF
            ESP_STATE="removed"
            ;;
        reinstall)
            echo "Reinstalling SREP on $ESP_MOUNT ..."
            ;;
    esac
fi

if [[ "$ESP_STATE" == "installed" ]]; then
    [[ -f "$SRC_SREP_EFI" ]] || die "payload file missing: $SRC_SREP_EFI"
    mkdir -p "$ESP_MOUNT/EFI/SREP"
    cp -f "$SRC_SREP_EFI" "$ESP_MOUNT/EFI/SREP/BOOTX64.efi"
    cp -f "$CFG_PATH" "$ESP_MOUNT/SREP_Config.cfg"
    cp -f "$CFG_PATH" "$ESP_MOUNT/EFI/SREP/SREP_Config.cfg"
    sync
    cat <<EOF
Installed on ESP mounted at $ESP_MOUNT:
  EFI/SREP/BOOTX64.efi   (from payload/EFI/Boot/BOOTX64.efi)
  SREP_Config.cfg        (from configs/$CFG_NAME)
  EFI/SREP/SREP_Config.cfg
EOF
fi

# --- USB step ----------------------------------------------------------------
disk_of() {
    local n="$1"
    if [[ -e "/sys/class/block/$n/partition" ]]; then
        basename "$(realpath "/sys/class/block/$n/..")"
    else
        echo "$n"
    fi
}

# Resolve a (possibly partition) device argument to the whole disk, run the
# safety refusals (whole disk, not mounted, not the running system disk) and
# fill DEV / NAME / MODEL / SIZE_BYTES / SIZE_H.
check_usb_disk() {
    local target="$1"
    [[ -b "$target" ]] || die "block device not found: $target"
    DEV="$(realpath "$target")"
    NAME="$(basename "$DEV")"
    # If a partition was given (e.g. /dev/sdb1, /dev/nvme0n1p1), use its parent disk.
    if [[ -e "/sys/class/block/$NAME/partition" ]]; then
        NAME="$(basename "$(realpath "/sys/class/block/$NAME/..")")"
        DEV="/dev/$NAME"
    fi
    [[ -d "/sys/block/$NAME" ]] || die "$target is not a whole-disk block device"

    # Refuse if the disk or any of its partitions is mounted.
    local src n mounted_src=""
    while read -r src _; do
        n="${src#/dev/}"
        [[ "$n" == "$src" ]] && continue
        [[ -e "/sys/class/block/$n" ]] || continue
        if [[ "$(disk_of "$n")" == "$NAME" ]]; then
            mounted_src="$src"
            break
        fi
    done < /proc/mounts
    [[ -z "$mounted_src" ]] || die "$DEV is mounted ($mounted_src). Unmount all partitions first."

    # Refuse if the root filesystem lives on this disk.
    local root_src root_dev root_disk
    root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
    root_src="${root_src%%[*}"   # strip btrfs subvolume suffix, e.g. /dev/sda2[/@]
    root_dev="$(realpath -e "$root_src" 2>/dev/null || true)"
    if [[ -n "$root_dev" && -e "/sys/class/block/$(basename "$root_dev")" ]]; then
        root_disk="$(disk_of "$(basename "$root_dev")")"
        [[ "$root_disk" != "$NAME" ]] || die "$DEV hosts the root filesystem ($root_src). Refusing to wipe the running system disk."
    fi

    MODEL="unknown"
    if [[ -r "/sys/block/$NAME/device/model" ]]; then
        MODEL="$(tr -s ' ' <"/sys/block/$NAME/device/model" | sed 's/^ *//;s/ *$//')"
        [[ -n "$MODEL" ]] || MODEL="unknown"
    fi
    SIZE_BYTES=$(( $(cat "/sys/block/$NAME/size") * 512 ))
    SIZE_H="$(numfmt --to=iec-i --suffix=B "$SIZE_BYTES")"
    return 0
}

# One "name<TAB>size<TAB>model" line per removable USB disk.
list_usb_disks() {
    lsblk -J -d -o NAME,SIZE,MODEL,TRAN,RM 2>/dev/null | python3 -c '
import json
import sys

try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
for d in data.get("blockdevices", []):
    if (d.get("tran") or "") != "usb":
        continue
    rm = d.get("rm")
    if not (rm is True or rm == 1 or rm == "1"):
        continue
    name = d.get("name") or ""
    if not name:
        continue
    print("\t".join([name, d.get("size") or "?", d.get("model") or "unknown"]))
'
}

usb_step() {
    local disks=() i n s m sel confirm min_bytes part
    USB_DEV=""
    if [[ -n "$USB_DEV_ARG" ]]; then
        USB_DEV="$USB_DEV_ARG"
    else
        mapfile -t disks < <(list_usb_disks)
        [[ ${#disks[@]} -gt 0 ]] || die "no removable USB disks found (TRAN=usb, RM=1). Plug one in or pass the device explicitly: sudo scripts/install.sh /dev/sdX"
        echo "Removable USB disks:"
        for i in "${!disks[@]}"; do
            IFS=$'\t' read -r n s m <<<"${disks[$i]}"
            printf '  %d) /dev/%s  %s  %s\n' "$((i + 1))" "$n" "$s" "$m"
        done
        sel=""
        if [[ -t 0 ]]; then
            printf 'Select the USB stick [1-%d]: ' "${#disks[@]}"
        fi
        IFS= read -r sel || sel=""
        [[ -n "$sel" ]] || die "no USB stick selected - pass the device explicitly: sudo scripts/install.sh /dev/sdX"
        [[ "$sel" =~ ^[0-9]+$ ]] || die "invalid selection: $sel"
        (( sel >= 1 && sel <= ${#disks[@]} )) || die "selection out of range: $sel (expected 1-${#disks[@]})"
        IFS=$'\t' read -r n s m <<<"${disks[$((sel - 1))]}"
        USB_DEV="/dev/$n"
    fi

    check_usb_disk "$USB_DEV"

    echo "Target device : $DEV"
    echo "Model         : $MODEL"
    echo "Size          : $SIZE_H ($SIZE_BYTES bytes)"
    cat <<EOF
WARNING: $DEV ($MODEL, $SIZE_H) will be COMPLETELY FORMATTED.
All data on it will be destroyed and is NOT recoverable.
EOF
    confirm=""
    IFS= read -r -p "Format $DEV? type yes/y to continue: " confirm || true
    case "${confirm,,}" in
        yes|y) ;;
        *) die "aborted - nothing was written to $DEV" ;;
    esac

    [[ -f "$SHELL_EFI" ]] || die "payload file missing: $SHELL_EFI"
    [[ -f "$STARTUP_NSH" ]] || die "payload file missing: $STARTUP_NSH"
    for tool in sfdisk mkfs.vfat mmd mcopy; do
        command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool (install mtools/dosfstools/util-linux)"
    done

    min_bytes=$((64 * 1024 * 1024))
    (( SIZE_BYTES >= min_bytes )) || die "$DEV is too small for a FAT32 partition (need >= 64 MiB)"

    echo "Partitioning $DEV (MBR, single FAT32 partition)..." >&2
    sfdisk --wipe always --wipe-partitions always "$DEV" >/dev/null <<'SFDISK'
label: dos
, , 0c
SFDISK
    # Ask the kernel to rescan the partition table (helps on loop devices and
    # slow card readers; harmless on real USB disks).
    if command -v partprobe >/dev/null 2>&1; then
        partprobe "$DEV" 2>/dev/null || true
    fi

    # Partition node: nvme0n1 -> nvme0n1p1, sdb -> sdb1
    if [[ "$NAME" =~ [0-9]$ ]]; then
        part="${DEV}p1"
    else
        part="${DEV}1"
    fi
    for _ in $(seq 1 20); do
        [[ -b "$part" ]] && break
        sleep 0.5
    done
    [[ -b "$part" ]] || die "partition $part did not appear after partitioning"

    echo "Formatting $part as FAT32..." >&2
    mkfs.vfat -F 32 -n SREPSETUP "$part" >/dev/null

    # Copy the payload with mtools (no mounting).
    echo "Copying setup payload to $part..." >&2
    mmd -i "$part" ::/EFI ::/EFI/Boot
    # The UEFI Shell is the default boot file so the firmware auto-boots it.
    mcopy -i "$part" "$SHELL_EFI" ::/EFI/Boot/BOOTX64.efi
    mcopy -i "$part" "$STARTUP_NSH" ::/startup.nsh
    sync
    echo "Setup stick $DEV is ready."
}

if [[ $SKIP_USB -eq 1 ]]; then
    echo "Skipping the setup USB stick (--skip-usb)."
    echo "Re-run without --skip-usb when a stick is plugged in."
else
    usb_step
fi

if [[ $SKIP_USB -eq 0 && "$ESP_STATE" != "removed" ]]; then
    cat <<'EOF'

Next steps:
  1. Reboot, press F12 (boot menu) and select the USB stick - the UEFI Shell
     setup runs automatically and registers the SREP driver on the internal ESP.
  2. Remove the stick when the success screen says so.
  3. Press F2 during startup - the Advanced (and Power/Thermal) tab is
     available on every boot.
EOF
elif [[ $SKIP_USB -eq 0 ]]; then
    echo
    echo "SREP was removed from the ESP. Use the stick as described above to"
    echo "remove the registered driver entry (bcfg driver rm 0), then reboot."
fi
