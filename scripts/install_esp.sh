#!/usr/bin/env bash
# Install the SREP driver files onto the internal EFI System Partition (persistent).
# Usage: sudo ./scripts/install_esp.sh [--config PATH] [/dev/nvme0n1p1 | /boot/efi]
set -euo pipefail

die() {
    echo "ERROR: $*" >&2
    exit 1
}

CFG_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)
            [[ $# -ge 2 ]] || die "--config needs a path argument (usage: sudo $0 [--config PATH] [/dev/nvme0n1p1 | /boot/efi])"
            CFG_ARG="$2"
            shift 2
            ;;
        --config=*)
            CFG_ARG="${1#*=}"
            shift
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1 (usage: sudo $0 [--config PATH] [/dev/nvme0n1p1 | /boot/efi])"
            ;;
        *)
            break
            ;;
    esac
done

[[ $EUID -eq 0 ]] || die "must be run as root: sudo $0"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC_EFI="$REPO_ROOT/payload/EFI/Boot/BOOTX64.efi"
SRC_CFG="${CFG_ARG:-$REPO_ROOT/configs/lenovo_loq_15irx11_83sc.cfg}"

[[ -f "$SRC_EFI" ]] || die "payload file missing: $SRC_EFI"
[[ -f "$SRC_CFG" ]] || die "config file not found: $SRC_CFG
Pick one from $REPO_ROOT/configs/, or generate one for your BIOS with: python3 scripts/gen_config.py --bios <file>"

TEMP_MOUNT=""
cleanup() {
    if [[ -n "$TEMP_MOUNT" ]]; then
        sync
        umount "$TEMP_MOUNT" 2>/dev/null || true
        rmdir "$TEMP_MOUNT" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# --- Locate the ESP ----------------------------------------------------------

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
    local dev="$1" fstype
    [[ -b "$dev" ]] || die "not a block device: $dev"
    # Reuse an existing mount point if the device is already mounted.
    local existing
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

if [[ $# -ge 1 ]]; then
    if [[ -d "$1" ]]; then
        fstype="$(findmnt -n -o FSTYPE -M "$1" 2>/dev/null || true)"
        [[ "$fstype" == "vfat" ]] || die "$1 is not a mounted vfat filesystem"
        ESP_MOUNT="$1"
    elif [[ -b "$1" ]]; then
        mount_esp_device "$1"
    else
        die "$1 is neither a block device nor a directory"
    fi
else
    ESP_MOUNT="$(find_mounted_esp || true)"
    if [[ -z "$ESP_MOUNT" ]]; then
        ESP_DEV="$(find_esp_partition || true)"
        [[ -n "$ESP_DEV" ]] || die "could not locate an EFI System Partition; pass one explicitly, e.g. $0 /dev/nvme0n1p1"
        mount_esp_device "$ESP_DEV"
    fi
fi

[[ -d "$ESP_MOUNT" ]] || die "ESP mount point not found: $ESP_MOUNT"

# --- Detect an existing installation -----------------------------------------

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
            if cmp -s "$SRC_EFI" "$ESP_MOUNT/EFI/SREP/BOOTX64.efi"; then
                echo "  EFI/SREP/BOOTX64.efi matches payload"
            else
                echo "  EFI/SREP/BOOTX64.efi DIFFERS from payload" >&2
                status=1
            fi
            if cmp -s "$SRC_CFG" "$ESP_MOUNT/SREP_Config.cfg"; then
                echo "  SREP_Config.cfg matches config $SRC_CFG"
            else
                echo "  SREP_Config.cfg DIFFERS from config $SRC_CFG" >&2
                status=1
            fi
            if cmp -s "$SRC_CFG" "$ESP_MOUNT/EFI/SREP/SREP_Config.cfg"; then
                echo "  EFI/SREP/SREP_Config.cfg matches config $SRC_CFG"
            else
                echo "  EFI/SREP/SREP_Config.cfg DIFFERS from config $SRC_CFG" >&2
                status=1
            fi
            if [[ $status -eq 0 ]]; then
                echo "Existing installation kept; nothing was changed."
            else
                echo "Existing installation kept, but it does not match the payload/config; re-run and choose reinstall to fix."
            fi
            exit "$status"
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
modify UEFI boot variables):
  1. Boot the setup stick and hold ESC at the "skip startup.nsh" prompt to get
     an interactive UEFI Shell.
  2. Run:
       bcfg driver rm 0
       bcfg driver dump
     (bcfg driver dump must no longer list SREP-Patch)
  3. Type exit, remove the stick and reboot.
EOF
            exit 0
            ;;
        reinstall)
            echo "Reinstalling SREP on $ESP_MOUNT ..."
            ;;
    esac
fi

# --- Copy payload ------------------------------------------------------------

mkdir -p "$ESP_MOUNT/EFI/SREP"
cp -f "$SRC_EFI" "$ESP_MOUNT/EFI/SREP/BOOTX64.efi"
cp -f "$SRC_CFG" "$ESP_MOUNT/SREP_Config.cfg"
cp -f "$SRC_CFG" "$ESP_MOUNT/EFI/SREP/SREP_Config.cfg"
sync

cat <<EOF

Installed on ESP mounted at $ESP_MOUNT:
  EFI/SREP/BOOTX64.efi
  SREP_Config.cfg
  EFI/SREP/SREP_Config.cfg

Remaining manual step - register the driver in the UEFI boot variables:
  1. Boot the USB with the UEFI Shell (F12). startup.nsh on the USB registers
     the driver automatically.
  2. Or run it manually from the UEFI Shell:
       bcfg driver add 0 fsX:\\EFI\\SREP\\BOOTX64.efi "SREP-Patch"
       bcfg driver dump
     (replace fsX with the internal ESP, e.g. fs0)
  3. Reboot and press F2 - the Advanced tab should now be visible.
EOF
