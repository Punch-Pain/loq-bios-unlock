#!/usr/bin/env bash
# Collect SREP diagnostics logs (SREP.log) from a USB stick or the internal ESP.
# Usage: sudo ./scripts/collect_logs.sh <usb-device|mountpoint>
#        sudo ./scripts/collect_logs.sh --esp
set -euo pipefail

die() {
    echo "ERROR: $*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 <usb-device|mountpoint>
       $0 --esp

  <usb-device>    /dev/sdX (partition 1 is used), /dev/sdX1, or a mountpoint
  --esp           auto-detect the internal EFI System Partition

Root is only needed when the script has to mount a device; an already-mounted
readable file system can be given as a mountpoint without root.
EOF
}

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="$REPO_ROOT/logs"

TEMP_MOUNT=""
cleanup() {
    if [[ -n "$TEMP_MOUNT" ]]; then
        sync
        umount "$TEMP_MOUNT" 2>/dev/null || true
        rmdir "$TEMP_MOUNT" 2>/dev/null || true
    fi
}
trap cleanup EXIT

if [[ $# -lt 1 ]]; then
    usage >&2
    exit 1
fi

MODE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --esp)
            MODE="esp"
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
            die "unknown option: $1 (usage: sudo $0 <usb-device|mountpoint> | --esp)"
            ;;
        *)
            break
            ;;
    esac
done

if [[ "$MODE" == "esp" ]]; then
    [[ $# -eq 0 ]] || die "--esp takes no other arguments"
    TARGET=""
else
    [[ $# -eq 1 ]] || { usage >&2; exit 1; }
    TARGET="$1"
fi

# --- Locate the ESP (same logic as scripts/install.sh (ESP step)) -------------------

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

# True when the whole-disk name is a non-removable internal disk (not a USB
# stick, not a loop/virtual device).
is_internal_disk() {
    local name="$1" rm tran
    [[ -n "$name" && -e "/sys/block/$name" ]] || return 1
    [[ -e "/sys/block/$name/device" ]] || return 1
    rm="$(lsblk -dnro RM "/dev/$name" 2>/dev/null | tr -d '[:space:]' || true)"
    tran="$(lsblk -dnro TRAN "/dev/$name" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ "$rm" == "0" ]] || return 1
    [[ "$tran" != "usb" ]] || return 1
    return 0
}

# Print the device path of the single ESP/vfat partition found on
# non-removable internal disks. Prints an explanation to stderr and returns 1
# when zero or several candidates exist, so a plugged-in USB stick can never
# be picked by accident.
find_esp_partition() {
    local line name ptype fstype pk
    local esp=() vfat=()
    while IFS= read -r line; do
        name="$(sed -n 's/^NAME="\([^"]*\)".*/\1/p' <<<"$line")"
        ptype="$(sed -n 's/.*PARTTYPE="\([^"]*\)".*/\1/p' <<<"$line")"
        fstype="$(sed -n 's/.*FSTYPE="\([^"]*\)".*/\1/p' <<<"$line")"
        pk="$(sed -n 's/.*PKNAME="\([^"]*\)".*/\1/p' <<<"$line")"
        [[ -n "$name" && -n "$pk" ]] || continue
        is_internal_disk "$pk" || continue
        if [[ "${ptype,,}" == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ]]; then
            esp+=("/dev/$name")
        elif [[ "$fstype" == "vfat" ]]; then
            vfat+=("/dev/$name")
        fi
    done < <(lsblk -Pno NAME,PARTTYPE,FSTYPE,PKNAME 2>/dev/null || true)

    if [[ ${#esp[@]} -eq 1 ]]; then
        echo "${esp[0]}"
        return 0
    fi
    if [[ ${#esp[@]} -gt 1 ]]; then
        echo "ERROR: found several EFI System Partitions on internal disks (${esp[*]}); pass the right one explicitly, e.g. sudo scripts/collect_logs.sh /dev/nvme0n1p1" >&2
        return 1
    fi
    if [[ ${#vfat[@]} -eq 1 ]]; then
        echo "${vfat[0]}"
        return 0
    fi
    if [[ ${#vfat[@]} -gt 1 ]]; then
        echo "ERROR: found several vfat partitions on internal disks (${vfat[*]}); pass the right one explicitly, e.g. sudo scripts/collect_logs.sh /dev/nvme0n1p1" >&2
        return 1
    fi
    echo "ERROR: could not locate an EFI System Partition on a non-removable internal disk; pass it explicitly, e.g. sudo scripts/collect_logs.sh /dev/nvme0n1p1" >&2
    return 1
}

# Mount a block device read-only at a temporary mount point (or reuse an
# existing mount point). Sets TEMP_MOUNT and ROOT_MNT.
mount_device() {
    local dev="$1" fstype existing
    [[ -b "$dev" ]] || die "not a block device: $dev"
    existing="$(findmnt -n -o TARGET -S "$dev" 2>/dev/null | head -n 1 || true)"
    if [[ -n "$existing" ]]; then
        ROOT_MNT="$existing"
        return 0
    fi
    [[ $EUID -eq 0 ]] || die "must be run as root to mount $dev; mount it yourself and pass the mount point, or run: sudo $0 $dev"
    fstype="$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)"
    [[ "$fstype" == "vfat" ]] || die "$dev is not a vfat filesystem (detected: ${fstype:-unknown})"
    TEMP_MOUNT="$(mktemp -d /tmp/srep-logs.XXXXXX)"
    mount -t vfat -o ro "$dev" "$TEMP_MOUNT" || die "failed to mount $dev"
    ROOT_MNT="$TEMP_MOUNT"
}

ROOT_MNT=""

if [[ "$MODE" == "esp" ]]; then
    ROOT_MNT="$(find_mounted_esp || true)"
    if [[ -z "$ROOT_MNT" ]]; then
        ESP_DEV=""
        if ! ESP_DEV="$(find_esp_partition)"; then
            exit 1
        fi
        mount_device "$ESP_DEV"
    fi
elif [[ -d "$TARGET" ]]; then
    fstype="$(findmnt -n -o FSTYPE -M "$TARGET" 2>/dev/null || true)"
    [[ "$fstype" == "vfat" ]] || die "$TARGET is not a mounted vfat filesystem"
    ROOT_MNT="$TARGET"
elif [[ -b "$TARGET" ]]; then
    devtype="$(lsblk -dno TYPE "$TARGET" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$devtype" == "disk" ]]; then
        # Use partition 1 of the USB stick.
        part=""
        while read -r name ptype; do
            if [[ "$ptype" == "part" ]]; then
                part="$name"
                break
            fi
        done < <(lsblk -lnpo NAME,TYPE "$TARGET" 2>/dev/null || true)
        [[ -n "$part" ]] || die "no partition found on $TARGET"
        mount_device "$part"
    else
        mount_device "$TARGET"
    fi
else
    die "$TARGET is neither a block device nor a directory"
fi

[[ -d "$ROOT_MNT" ]] || die "mount point not found: $ROOT_MNT"

# --- Copy logs ---------------------------------------------------------------

# The UEFI Shell writes its logs as UTF-16LE (BOM optional, ASCII chars carry
# NUL high bytes). Convert collected copies to UTF-8 when they look UTF-16;
# on any conversion error keep the original untouched.
is_utf16() {
    local f="$1"
    if [[ "$(head -c 2 "$f" | od -An -tx1 | tr -d ' \n')" == "fffe" ]]; then
        return 0
    fi
    # No BOM: a UTF-16LE log of ASCII text contains NUL bytes.
    ! cmp -s <(tr -d '\0' <"$f") "$f"
}

convert_log_to_utf8() {
    local f="$1" tmp
    is_utf16 "$f" || return 0
    tmp="$(mktemp "${f}.utf8.XXXXXX")" || return 0
    if iconv -f UTF-16LE -t UTF-8 "$f" >"$tmp" 2>/dev/null; then
        chmod --reference="$f" "$tmp" 2>/dev/null || chmod 644 "$tmp"
        mv -f "$tmp" "$f"
    else
        rm -f "$tmp"
        echo "WARNING: could not convert $f from UTF-16LE to UTF-8; keeping original" >&2
    fi
}

STAMP="$(date +%Y%m%d-%H%M%S)"
collected=()
while IFS= read -r -d '' src; do
    name="$(basename "$src")"
    dest="$LOG_DIR/${STAMP}_${name}"
    mkdir -p "$LOG_DIR"
    cp -f "$src" "$dest"
    convert_log_to_utf8 "$dest"
    collected+=("$dest")
done < <(find "$ROOT_MNT" -maxdepth 1 -type f -iname '*.log' -print0 | sort -z)

if [[ ${#collected[@]} -eq 0 ]]; then
    echo "No *.log files found at $ROOT_MNT (looked for SREP.log at the filesystem root)." >&2
    echo "Nothing collected. Check that the USB is the one you booted SREP from," >&2
    echo "or pass the correct device/mountpoint (e.g. sudo $0 /dev/sdX1)." >&2
    exit 1
fi

echo "Collected ${#collected[@]} log file(s) from $ROOT_MNT into $LOG_DIR:"
for f in "${collected[@]}"; do
    echo "  ${f#"$REPO_ROOT"/}"
done
echo
echo "Attach these files to a GitHub issue: https://github.com/Punch-Pain/loq-bios-unlock/issues"
