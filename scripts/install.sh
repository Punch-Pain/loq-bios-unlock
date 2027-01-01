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
# DMI_DIR can be overridden (DMI_DIR=/path/to/fixture scripts/install.sh ...)
# so tests and CI can run against a fixture directory instead of the real one.
DMI_DIR="${DMI_DIR:-/sys/class/dmi/id}"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: sudo scripts/install.sh [--check] [--esp PATH] [--skip-usb]
                               [--allow-unverified-bios] [USB_DEVICE]

  --check     print the detected machine, the config that
              configs/catalog.json selects for it and whether this BIOS
              version is verified for that config (0 = config matched and
              BIOS verified, 1 = no config, or BIOS version not verified).
              Diagnostics only: writes nothing, no root needed.
  --esp PATH  ESP mount point or block device (default: auto-detect)
  --skip-usb  do not build the setup USB stick
  --allow-unverified-bios
              keep going when this BIOS version is not in the catalog's
              verified list for the matched config (the warning is still
              printed)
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
ALLOW_UNVERIFIED_BIOS=0
USB_DEV_ARG=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)
            CHECK=1
            shift
            ;;
        --esp)
            [[ $# -ge 2 && -n "$2" ]] || die "--esp needs a non-empty path argument (see --help)"
            ESP_ARG="$2"
            shift 2
            ;;
        --esp=*)
            ESP_ARG="${1#*=}"
            [[ -n "$ESP_ARG" ]] || die "--esp needs a non-empty path argument (see --help)"
            shift
            ;;
        --skip-usb)
            SKIP_USB=1
            shift
            ;;
        --allow-unverified-bios)
            ALLOW_UNVERIFIED_BIOS=1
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

# True when at least one of the DMI files is readable. VMs and containers
# often expose none of them.
DMI_READABLE=0
for _dmi_file in sys_vendor product_name product_family bios_version; do
    if [[ -r "$DMI_DIR/$_dmi_file" ]]; then
        DMI_READABLE=1
        break
    fi
done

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

dmi_unavailable_message() {
    cat >&2 <<'EOF'
SMBIOS/DMI data unavailable on this machine — cannot auto-detect the model.
No SMBIOS/DMI product data could be read from /sys/class/dmi/id, so
configs/catalog.json cannot be matched automatically. This is expected in
some VMs and containers; run on the physical machine or in a VM that
exposes SMBIOS data.
EOF
}

# Print four lines for the catalog entry matching this machine:
#   1. config file name
#   2. device name
#   3. VERIFIED or UNVERIFIED (BIOS version verified for that entry?)
#   4. comma-separated verified BIOS versions, or "none"
# Exit 1 when the catalog has no match, exit 2 when configs/catalog.json is
# missing or invalid.
# Match rules:
#   - an entry with mtm or family matches when bios_version starts with
#     bios_prefix AND (product_name == mtm OR product_family == family)
#   - an entry without mtm/family matches only on an exact BIOS version: the
#     entry's verified_bios list or its legacy bios_version field
#   - an entry with neither mtm/family nor any exact version never matches
# Verification: after an identity match the BIOS version is VERIFIED when it
# is in the entry's verified_bios list or equals its bios_version (case-
# insensitive, trimmed); a bare prefix match for an untested version is
# UNVERIFIED.
match_config() {
    python3 - "$CATALOG" "$MTM" "$FAMILY" "$BIOS_VERSION" <<'PY'
import json
import sys

catalog_path, mtm, family, bios = sys.argv[1:5]


def bad_catalog(detail):
    sys.stderr.write(
        "ERROR: configs/catalog.json is missing or invalid: %s\n" % detail)
    sys.exit(2)


try:
    with open(catalog_path, encoding="utf-8") as fh:
        data = json.load(fh)
except OSError as exc:
    bad_catalog("cannot read %s (%s)" % (catalog_path, exc.strerror or exc))
except ValueError as exc:
    bad_catalog("not valid JSON (%s)" % exc)

if not isinstance(data, dict):
    bad_catalog("top-level JSON value must be an object")
devices = data.get("devices")
if not isinstance(devices, list):
    bad_catalog('the "devices" field must be a list')
for index, entry in enumerate(devices):
    if not isinstance(entry, dict):
        bad_catalog("devices[%d] must be an object" % index)
    for key, value in entry.items():
        if key == "verified_bios":
            if not isinstance(value, list) or not all(
                    isinstance(item, str) for item in value):
                bad_catalog(
                    "devices[%d].verified_bios must be a list of strings"
                    % index)
            continue
        if not isinstance(value, str):
            bad_catalog("devices[%d].%s must be a string" % (index, key))


def norm(value):
    return (value or "").strip()


def entry_versions(entry):
    """Verified BIOS versions of an entry: verified_bios + legacy bios_version."""
    versions = []
    for raw in list(entry.get("verified_bios") or []) + [entry.get("bios_version")]:
        version = norm(raw).upper()
        if version and version not in versions:
            versions.append(version)
    return versions


mtm_l = mtm.strip().lower()
family_l = family.strip().lower()
bios_u = bios.strip().upper()
if not bios_u:
    sys.exit(1)

for entry in devices:
    e_mtm = norm(entry.get("mtm")).lower()
    e_family = norm(entry.get("family")).lower()
    versions = entry_versions(entry)
    if e_mtm or e_family:
        prefix = norm(entry.get("bios_prefix")).upper()
        if not prefix or not bios_u.startswith(prefix):
            continue
        matched = bool(e_mtm and mtm_l == e_mtm) or bool(
            e_family and family_l == e_family)
    else:
        if not versions:
            continue
        matched = bios_u in versions
    if not matched:
        continue
    config = norm(entry.get("config"))
    if not config:
        continue
    status = "VERIFIED" if bios_u in versions else "UNVERIFIED"
    print(config)
    print(norm(entry.get("device")) or config)
    print(status)
    print(", ".join(versions) if versions else "none")
    sys.exit(0)
sys.exit(1)
PY
}

command -v python3 >/dev/null 2>&1 || die "python3 is required (matches this machine against configs/catalog.json)"

MATCH=""
MATCH_RC=0
MATCH="$(match_config)" || MATCH_RC=$?
if [[ $MATCH_RC -eq 2 ]]; then
    # match_config already printed the catalog error.
    exit 1
fi
CFG_NAME=""
DEVICE_LABEL=""
VERIFY_STATUS=""
VERIFIED_LIST=""
if [[ $MATCH_RC -eq 0 && -n "$MATCH" ]]; then
    CFG_NAME="$(sed -n '1p' <<<"$MATCH")"
    DEVICE_LABEL="$(sed -n '2p' <<<"$MATCH")"
    VERIFY_STATUS="$(sed -n '3p' <<<"$MATCH")"
    VERIFIED_LIST="$(sed -n '4p' <<<"$MATCH")"
fi

if [[ -z "$CFG_NAME" ]]; then
    show_machine_info
    if [[ $DMI_READABLE -eq 0 || -z "$BIOS_VERSION" ]]; then
        dmi_unavailable_message
    else
        unsupported_next_steps
    fi
    exit 1
fi

CFG_PATH="$REPO_ROOT/configs/$CFG_NAME"
if [[ ! -f "$CFG_PATH" ]]; then
    show_machine_info
    die "configs/catalog.json selects $CFG_NAME for this machine, but configs/$CFG_NAME is missing. Regenerate it with: python3 scripts/gen_config.py --bios <BIOS .exe>"
fi

show_machine_info
echo "  Config : configs/$CFG_NAME  ($DEVICE_LABEL)"

unverified_guidance() {
    cat <<EOF
BIOS $BIOS_VERSION was not verified for this device (verified: $VERIFIED_LIST). The config may not apply — patterns may have changed.
generate a config for this BIOS with gen_config.py --bios <the new BIOS .exe>, or re-run with --allow-unverified-bios to force
EOF
}

if [[ "$VERIFY_STATUS" == "VERIFIED" ]]; then
    echo "  BIOS   : $BIOS_VERSION is VERIFIED for configs/$CFG_NAME (verified: $VERIFIED_LIST)"
else
    echo "  BIOS   : $BIOS_VERSION is UNVERIFIED for configs/$CFG_NAME"
    unverified_guidance
    if [[ $CHECK -eq 1 ]]; then
        echo "UNVERIFIED: this machine matches configs/$CFG_NAME, but BIOS $BIOS_VERSION has not been verified against it."
        exit 1
    fi
    if [[ $ALLOW_UNVERIFIED_BIOS -eq 1 ]]; then
        echo "  --allow-unverified-bios given: continuing despite the unverified BIOS."
    else
        answer=""
        if [[ -t 0 ]]; then
            printf 'Continue anyway? [y/N] '
        fi
        if ! IFS= read -r answer; then
            answer=""
        fi
        case "${answer,,}" in
            y|yes)
                echo "Continuing despite the unverified BIOS."
                ;;
            *)
                die "aborted - BIOS $BIOS_VERSION is not verified for this device (see the guidance above)"
                ;;
        esac
    fi
fi

if [[ $CHECK -eq 1 ]]; then
    echo "SUPPORTED: this machine matches configs/$CFG_NAME and BIOS $BIOS_VERSION is verified."
    exit 0
fi

[[ $EUID -eq 0 ]] || die "must be run as root: sudo $0"

# --- USB helpers -------------------------------------------------------------

disk_of() {
    local n="$1"
    if [[ -e "/sys/class/block/$n/partition" ]]; then
        basename "$(realpath "/sys/class/block/$n/..")"
    else
        echo "$n"
    fi
}

# Print the whole-disk names backing a block device. Walks PKNAME up (for
# partitions/md members) and also reports the bottom disks from lsblk's
# inverse tree, because PKNAME is empty for dm/LVM/LUKS devices and md arrays
# have several parents.
backing_disks_of() {
    local cur="$1" pk nm
    [[ -b "$cur" ]] || return 0
    while [[ -b "$cur" ]]; do
        pk="$(lsblk -no PKNAME "$cur" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
        if [[ -n "$pk" ]]; then
            cur="/dev/$pk"
            continue
        fi
        nm="$(basename "$(readlink -f "$cur" 2>/dev/null || printf '%s' "$cur")")"
        printf '%s\n' "$nm"
        break
    done
    lsblk -srno NAME,TYPE "$1" 2>/dev/null | awk '$2 == "disk" || $2 == "loop" { print $1 }' || true
}

# Resolve a (possibly partition) device argument to the whole disk, run the
# safety refusals (whole disk, USB only, not mounted, not the running system
# disk, big enough) and fill DEV / NAME / MODEL / SIZE_BYTES / SIZE_H.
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

    # Only USB sticks may be wiped; an explicit device argument must not be
    # able to bypass this check. Loop devices are accepted because they are
    # virtual test devices and can never be the internal system disk.
    local devtype rm tran
    devtype="$(lsblk -dnro TYPE "$DEV" 2>/dev/null | tr -d '[:space:]' || true)"
    rm="$(lsblk -dnro RM "$DEV" 2>/dev/null | tr -d '[:space:]' || true)"
    tran="$(lsblk -dnro TRAN "$DEV" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$devtype" != "loop" && "$tran" != "usb" && "$rm" != "1" ]]; then
        die "refusing to write to $DEV: this script only writes to USB sticks (need TRAN=usb or RM=1; detected TYPE=${devtype:-unknown}, TRAN=${tran:-none}, RM=${rm:-unknown}). Nothing was written."
    fi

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

    # Refuse if the root filesystem lives on this disk, also when it is
    # stacked on LVM/LUKS/md on top of this disk.
    local root_src root_dev root_disk
    root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
    root_src="${root_src%%[*}"   # strip btrfs subvolume suffix, e.g. /dev/sda2[/@]
    root_dev="$(realpath -e "$root_src" 2>/dev/null || true)"
    if [[ -n "$root_dev" && -b "$root_dev" ]]; then
        while IFS= read -r root_disk; do
            [[ -n "$root_disk" ]] || continue
            [[ "$root_disk" != "$NAME" ]] || die "$DEV hosts the root filesystem ($root_src). Refusing to wipe the running system disk."
        done < <(backing_disks_of "$root_dev")
    fi

    MODEL="unknown"
    if [[ -r "/sys/block/$NAME/device/model" ]]; then
        MODEL="$(tr -s ' ' <"/sys/block/$NAME/device/model" | sed 's/^ *//;s/ *$//')"
        [[ -n "$MODEL" ]] || MODEL="unknown"
    fi
    SIZE_BYTES=$(( $(cat "/sys/block/$NAME/size") * 512 ))
    SIZE_H="$(numfmt --to=iec-i --suffix=B "$SIZE_BYTES")"

    local min_bytes=$((64 * 1024 * 1024))
    (( SIZE_BYTES >= min_bytes )) || die "$DEV is too small for a FAT32 partition (need >= 64 MiB)"
    return 0
}

check_usb_tools() {
    local tool
    for tool in sfdisk mkfs.vfat mmd mcopy numfmt; do
        command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool (install mtools/dosfstools/util-linux/coreutils)"
    done
}

check_usb_payload() {
    [[ -f "$SHELL_EFI" ]] || die "payload file missing: $SHELL_EFI"
    [[ -f "$STARTUP_NSH" ]] || die "payload file missing: $STARTUP_NSH"
}

# Validate an explicit USB device argument before the ESP is touched, so a
# bad target (non-USB disk, mounted disk, root disk, too small) is refused
# before anything is written anywhere.
if [[ -n "$USB_DEV_ARG" && $SKIP_USB -eq 0 ]]; then
    check_usb_tools
    check_usb_payload
    check_usb_disk "$USB_DEV_ARG"
fi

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
        echo "ERROR: found several EFI System Partitions on internal disks (${esp[*]}); pass the right one explicitly with --esp /dev/..." >&2
        return 1
    fi
    if [[ ${#vfat[@]} -eq 1 ]]; then
        echo "${vfat[0]}"
        return 0
    fi
    if [[ ${#vfat[@]} -gt 1 ]]; then
        echo "ERROR: found several vfat partitions on internal disks (${vfat[*]}); pass the right one explicitly with --esp /dev/..." >&2
        return 1
    fi
    echo "ERROR: could not locate an EFI System Partition on a non-removable internal disk; pass it explicitly with --esp /dev/nvme0n1p1" >&2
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
        ESP_DEV=""
        if ! ESP_DEV="$(find_esp_partition)"; then
            exit 1
        fi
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
modify UEFI boot variables).
EOF
            if [[ $SKIP_USB -eq 0 ]]; then
                cat <<'EOF'
The setup stick is still needed for this:
  1. Boot the setup stick and hold ESC at the "skip startup.nsh" prompt to get
     an interactive UEFI Shell.
  2. Run:
       bcfg driver rm 0
       bcfg driver dump
     (bcfg driver dump must no longer list SREP-Patch)
  3. Type exit, remove the stick and reboot.
EOF
            else
                cat <<'EOF'
No setup stick is being built (--skip-usb). When you have a UEFI Shell
(normally booted from the SREP setup stick):
  1. Boot the setup stick and hold ESC at the "skip startup.nsh" prompt to get
     an interactive UEFI Shell.
  2. Run:
       bcfg driver rm 0
       bcfg driver dump
     (bcfg driver dump must no longer list SREP-Patch)
  3. Type exit, remove the stick and reboot.
EOF
            fi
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
    local disks=() i n s m sel confirm part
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

    # All tool, payload and size checks run before the destructive prompt.
    check_usb_tools
    check_usb_payload
    check_usb_disk "$USB_DEV"

    echo "Target device : $DEV"
    echo "Model         : $MODEL"
    echo "Size          : $SIZE_H ($SIZE_BYTES bytes)"
    cat <<EOF
WARNING: $DEV ($MODEL, $SIZE_H) will be COMPLETELY FORMATTED.
All data on it will be destroyed and is NOT recoverable.
EOF
    confirm=""
    IFS= read -r -p "Format $DEV? type yes/y to continue: " confirm || confirm=""
    case "${confirm,,}" in
        yes|y) ;;
        *) die "aborted - nothing was written to $DEV" ;;
    esac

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
