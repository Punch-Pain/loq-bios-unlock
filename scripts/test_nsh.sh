#!/usr/bin/env bash
# test_nsh.sh — boot payload/startup.nsh under QEMU/OVMF and verify both
# branches (SREP installed on ESP / not installed) without any hardware.
#
# This is the only reliable way to validate startup.nsh: the UEFI Shell's
# script dialect has sharp edges that no static linter catches, e.g.
#   - `if exist` and redirect targets NEVER expand variables (loop or env)
#   - `for %a in (a b c)` — parentheses are literal; the set is bare words
#   - `echo.` is a cmd.exe idiom; bare `echo` prints the echo state, not a
#     blank line; `echo ""` prints `<null string>`
#   - `echo` treats any `-`-prefixed token as an unknown flag
#   - relative redirect targets fail; use device-qualified absolute paths
# payload/startup.nsh therefore uses only literal fsX: paths, unrolled.
#
# Requirements: qemu-system-x86_64, edk2-ovmf (OVMF_CODE_4M.fd), mkfs.vfat,
# mtools (mmd/mcopy/mtype), losetup, root or passwordless sudo.
#
# Usage: sudo ./scripts/test_nsh.sh [--ovmf-code /path/to/OVMF_CODE_4M.fd]

set -euo pipefail

OVMF_CODE_SET=0
OVMF_VARS_SET=0
[[ -n "${OVMF_CODE:-}" ]] && OVMF_CODE_SET=1
[[ -n "${OVMF_VARS:-}" ]] && OVMF_VARS_SET=1
OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/OVMF_CODE_4M.fd}"
OVMF_VARS_SRC="${OVMF_VARS:-/usr/share/edk2/OVMF_VARS_4M.fd}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ovmf-code)
            [[ $# -ge 2 && -n "$2" ]] || {
                echo "missing value for --ovmf-code (usage: $0 [--ovmf-code /path/to/OVMF_CODE_4M.fd])" >&2
                exit 2
            }
            OVMF_CODE="$2"
            OVMF_CODE_SET=1
            shift 2
            ;;
        --ovmf-code=*)
            OVMF_CODE="${1#*=}"
            [[ -n "$OVMF_CODE" ]] || {
                echo "missing value for --ovmf-code (usage: $0 [--ovmf-code /path/to/OVMF_CODE_4M.fd])" >&2
                exit 2
            }
            OVMF_CODE_SET=1
            shift
            ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

# Probe the common OVMF locations when the default path is missing.
probe_ovmf() {
    local dir code vars
    for dir in /usr/share/edk2 /usr/share/ovmf /usr/share/OVMF /usr/share/edk2/x64; do
        for code in OVMF_CODE_4M.fd OVMF_CODE.4m.fd OVMF_CODE.4M.fd OVMF_CODE.fd; do
            [[ -f "$dir/$code" ]] || continue
            case "$code" in
                OVMF_CODE_4M.fd) vars=OVMF_VARS_4M.fd ;;
                OVMF_CODE.4m.fd) vars=OVMF_VARS.4m.fd ;;
                OVMF_CODE.4M.fd) vars=OVMF_VARS.4M.fd ;;
                OVMF_CODE.fd)    vars=OVMF_VARS.fd ;;
            esac
            if [[ -f "$dir/$vars" || $OVMF_VARS_SET -eq 1 ]]; then
                OVMF_CODE="$dir/$code"
                [[ $OVMF_VARS_SET -eq 1 ]] || OVMF_VARS_SRC="$dir/$vars"
                return 0
            fi
        done
    done
    return 1
}

if [[ $OVMF_CODE_SET -eq 0 && ! -f "$OVMF_CODE" ]]; then
    probe_ovmf || true
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHELL_EFI="$REPO_ROOT/payload/EFI/Boot/BOOTX64_SHELL.efi"
SREP_EFI="$REPO_ROOT/payload/EFI/Boot/BOOTX64.efi"
NSH="$REPO_ROOT/payload/startup.nsh"

for f in "$SHELL_EFI" "$SREP_EFI" "$NSH"; do
    [[ -f "$f" ]] || { echo "missing: $f" >&2; exit 2; }
done
if [[ ! -f "$OVMF_CODE" ]]; then
    echo "OVMF code image not found: $OVMF_CODE" >&2
    echo "Install edk2-ovmf or pass a code image with --ovmf-code /path/to/OVMF_CODE_4M.fd" >&2
    exit 2
fi
if [[ ! -f "$OVMF_VARS_SRC" ]]; then
    echo "OVMF vars image not found: $OVMF_VARS_SRC" >&2
    echo "Install edk2-ovmf, set OVMF_VARS=/path/to/OVMF_VARS_4M.fd, or pass --ovmf-code /path/to/OVMF_CODE_4M.fd" >&2
    exit 2
fi
for t in qemu-system-x86_64 mkfs.vfat mmd mcopy mtype losetup; do
    command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
[[ $EUID -eq 0 ]] || { echo "run as root (sudo) — image builds need losetup" >&2; exit 2; }
SUDO=""

WORK="$(mktemp -d)"
LOOP=""
cleanup() {
    [[ -n "$LOOP" ]] && $SUDO losetup -d "$LOOP" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# build_img <file> <with_srep:yes|no>
build_img() {
    local img="$1" with_srep="$2" part
    rm -f "$img"; truncate -s 64M "$img"
    LOOP=$($SUDO losetup -f -P --show "$img")
    $SUDO sfdisk --wipe always --wipe-partitions always "$LOOP" >/dev/null <<'EOF'
label: dos
, , 0c
EOF
    command -v partprobe >/dev/null && $SUDO partprobe "$LOOP" 2>/dev/null || true
    local _; for _ in $(seq 1 20); do [[ -b "${LOOP}p1" ]] && break; sleep 0.5; done
    [[ -b "${LOOP}p1" ]] || { echo "partition never appeared on $LOOP" >&2; exit 2; }
    part="${LOOP}p1"
    # udev race: the partition node can exist before the kernel binds it
    # (mkfs gets ENXIO). Retry a few times.
    local _a
    for _a in 1 2 3 4 5; do
        if $SUDO mkfs.vfat -F 32 -n SREPTEST "$part" >/dev/null 2>&1; then break; fi
        [[ $_a -eq 5 ]] && { $SUDO mkfs.vfat -F 32 -n SREPTEST "$part"; exit 2; }
        sleep 1
    done
    $SUDO mmd -i "$part" ::/EFI ::/EFI/Boot
    $SUDO mcopy -i "$part" "$SHELL_EFI" ::/EFI/Boot/BOOTX64.EFI
    $SUDO mcopy -i "$part" "$NSH" ::/
    if [[ "$with_srep" == yes ]]; then
        $SUDO mmd -i "$part" ::/EFI/SREP
        $SUDO mcopy -i "$part" "$SREP_EFI" ::/EFI/SREP/BOOTX64.efi
    fi
    $SUDO losetup -d "$LOOP"; LOOP=""
}

# run_vm <img> <serial-out>
run_vm() {
    cp "$OVMF_VARS_SRC" "$WORK/VARS.fd"
    timeout 150 qemu-system-x86_64 -m 512 -machine q35 \
        -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
        -drive if=pflash,format=raw,file="$WORK/VARS.fd" \
        -drive file="$1",format=raw \
        -serial "file:$2" -display none -net none -no-reboot >/dev/null 2>&1 || true
}

strip_ansi() { tr -d '\r' < "$1" | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\x1b\[=3h//g'; }

FAILURES=0
check() { # check <description> <haystack-file> <needle>
    if grep -q "$3" <(strip_ansi "$2"); then
        echo "  PASS: $1"
    else
        echo "  FAIL: $1 (missing: '$3')" >&2
        FAILURES=$((FAILURES + 1))
    fi
}

echo "== building success-variant image (SREP on ESP) =="
build_img "$WORK/ok.img" yes
echo "== booting success variant under OVMF (~2 min incl. countdown) =="
run_vm "$WORK/ok.img" "$WORK/ok.serial"
check "scan found SREP"            "$WORK/ok.serial" "Found SREP on fs0"
check "driver registered"         "$WORK/ok.serial" "Add Driver0000"
check "success message"           "$WORK/ok.serial" "SUCCESS, the SREP driver is registered"
check "countdown ran"             "$WORK/ok.serial" "Exiting in 60 seconds"

echo "== building failure-variant image (no SREP anywhere) =="
build_img "$WORK/fail.img" no
echo "== booting failure variant =="
run_vm "$WORK/fail.img" "$WORK/fail.serial"
check "failure message"           "$WORK/fail.serial" "FAILED, SREP is not installed"
check "failure log note"          "$WORK/fail.serial" "Details were saved on this USB stick"

echo
if [[ $FAILURES -eq 0 ]]; then
    echo "ALL CHECKS PASSED — startup.nsh is safe to put on a stick."
    exit 0
else
    echo "$FAILURES check(s) FAILED — do NOT ship this startup.nsh."
    echo "serial logs kept in $WORK"
    trap - EXIT
    exit 1
fi
