#!/usr/bin/env python3
"""gen_config.py — verify (or regenerate) SREP patch patterns for a Lenovo BIOS.

Downloads a Lenovo BIOS update (or takes a local one), extracts the
H2OFormBrowserDxe DXE driver, and checks whether the three form-set
visibility patterns used by this repo's SREP_Config.cfg are present.

Exit codes:
  0  all three patterns found and patchable (flags 00000000)
  1  firmware unsupported (one or more patterns missing) — open a GitHub
     issue with this output
  2  environment/tool error (missing 7z / uefiextract, bad download, ...)

Dependencies: 7z (p7zip), uefiextract (uefitool). No Python packages.

Usage:
  python3 scripts/gen_config.py                     # pinned SECN26WW
  python3 scripts/gen_config.py --bios secn22ww     # pinned SECN22WW
  python3 scripts/gen_config.py --bios /path/secn26ww.exe
  python3 scripts/gen_config.py --bios https://... --emit SREP_Config.cfg
"""

import argparse
import hashlib
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

# --- firmware known to this repo -------------------------------------------

PINNED_BIOS = {
    "secn26ww": (
        "https://download.lenovo.com/consumer/mobiles/secn26ww.exe",
        "7d0991746cb4f9a51c4f5035c754c1404f397a916fdffce381393cd81924e3ef",
    ),
    "secn22ww": (
        "https://download.lenovo.com/consumer/mobiles/secn22ww.exe",
        "72ca2098294d5cc75acb0b3f1378c8ffe86bcbbdeb11dc358261d39c4b11e69c",
    ),
}

# Form-set GUIDs (byte order as stored in H2OFormBrowserDxe / SREP config),
# 16-byte hex + human label.
KNOWN_PATTERNS = [
    ("732871A65F92C64690B4A40F86A0917B", "Power/Thermal"),
    ("9E76D4C6487F2A4D98E987ADCCF35CCC", "Advanced"),
    ("1AB0E0C17E60754BB8BB0631ECFAACF2", "Third form set"),
]

ENTRY_SIZE = 0x14  # 16-byte GUID + 4-byte isShown flag
FLAGS = {"00000000": "hidden (patchable)", "01000000": "already shown"}


def die(msg: str, code: int = 2) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw)
    except FileNotFoundError:
        die(f"'{cmd[0]}' not found — install it (7z: p7zip; uefiextract: uefitool package)")
    except subprocess.CalledProcessError as e:
        die(f"command failed: {' '.join(cmd)}\n{e.stderr.strip()[:500]}")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def obtain_bios(spec: str, workdir: Path) -> tuple[Path, str | None]:
    """Return (path to BIOS .exe, expected sha256 or None)."""
    if spec in PINNED_BIOS:
        url, want = PINNED_BIOS[spec]
        dest = workdir / f"{spec}.exe"
        if not dest.exists():
            print(f"downloading {url} ...")
            req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
            with urllib.request.urlopen(req, timeout=120) as r, open(dest, "wb") as f:
                shutil.copyfileobj(r, f)
        return dest, want
    p = Path(spec)
    if spec.startswith(("http://", "https://")):
        dest = workdir / spec.rsplit("/", 1)[-1]
        if not dest.exists():
            print(f"downloading {spec} ...")
            req = urllib.request.Request(spec, headers={"User-Agent": "Mozilla/5.0"})
            with urllib.request.urlopen(req, timeout=120) as r, open(dest, "wb") as f:
                shutil.copyfileobj(r, f)
        return dest, None
    if not p.is_file():
        die(f"no such file: {p}")
    return p, None


def extract_rom(exe: Path, workdir: Path) -> Path:
    out = workdir / "rom"
    out.mkdir(exist_ok=True)
    rom = out / "signed_SE.ROM"
    if not rom.exists():
        run(["7z", "x", "-y", f"-o{out}", str(exe), "signed_SE.ROM"])
    if not rom.exists():
        die("signed_SE.ROM not found inside the BIOS package "
            "(unexpected package layout — open an issue)")
    return rom


def extract_driver(rom: Path, workdir: Path) -> Path:
    dump = rom.parent / f"{rom.name}.dump"
    if not dump.is_dir():
        print("running uefiextract (this can take a minute) ...")
        run(["uefiextract", str(rom), "dump"], cwd=rom.parent)
    if not dump.is_dir():
        die("uefiextract produced no dump directory")
    hits = [p for p in dump.rglob("body.bin")
            if "H2OFormBrowserDxe" in str(p.parent)
            and "PE32" in str(p.parent)]
    if not hits:
        die("H2OFormBrowserDxe PE32 section not found in firmware — "
            "this BIOS is not an Insyde H2O layout this tool understands")
    return hits[0]


def find_table(pe: bytes, anchor_off: int) -> list[tuple[int, str, str]]:
    """Reconstruct the [GUID][flag] table around a known entry (stride 0x14)."""
    def flag_at(off: int) -> str | None:
        if off < 0 or off + ENTRY_SIZE > len(pe):
            return None
        f = pe[off + 16:off + 20]
        if f in (b"\x00\x00\x00\x00", b"\x01\x00\x00\x00"):
            return f.hex()
        return None

    start = anchor_off
    while flag_at(start - ENTRY_SIZE) is not None:
        start -= ENTRY_SIZE
    table = []
    off = start
    while flag_at(off) is not None:
        table.append((off, pe[off:off + 16].hex().upper(), flag_at(off)))
        off += ENTRY_SIZE
    return table


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--bios", default="secn26ww",
                    help="pinned version key (secn26ww, secn22ww), URL, or path to a BIOS .exe")
    ap.add_argument("--emit", metavar="OUT",
                    help="write a verified SREP_Config.cfg to OUT")
    ap.add_argument("--workdir", type=Path, default=None,
                    help="keep downloads/extraction here (default: temp dir)")
    ap.add_argument("--keep", action="store_true",
                    help="do not delete the work directory")
    args = ap.parse_args()

    workdir = args.workdir or Path(tempfile.mkdtemp(prefix="gen_config_"))
    workdir.mkdir(parents=True, exist_ok=True)
    try:
        exe, want = obtain_bios(args.bios, workdir)
        got = sha256_file(exe)
        print(f"BIOS package : {exe.name}")
        print(f"SHA-256      : {got}")
        if want and got != want:
            die(f"hash mismatch! expected {want} — do not use this file")
        if want:
            print("hash verified against pinned value")

        rom = extract_rom(exe, workdir)
        pe_path = extract_driver(rom, workdir)
        pe = pe_path.read_bytes()
        print(f"driver       : H2OFormBrowserDxe ({len(pe)} bytes, from {pe_path.name})")

        results = []
        for guid_hex, label in KNOWN_PATTERNS:
            guid = bytes.fromhex(guid_hex)
            off = pe.find(guid)
            if off == -1:
                results.append((guid_hex, label, None, None))
                continue
            flag = pe[off + 16:off + 20].hex()
            results.append((guid_hex, label, off, flag))

        print("\nPattern check (config expects GUID + 00000000):")
        patchable = 0
        for guid_hex, label, off, flag in results:
            if off is None:
                print(f"  MISSING   {label:14s} {guid_hex}")
            else:
                state = FLAGS.get(flag, f"UNEXPECTED flag {flag}")
                print(f"  {'ok' if flag == '00000000' else '??'}       "
                      f"{label:14s} {guid_hex} @ 0x{off:X} — {state}")
                if flag == "00000000":
                    patchable += 1

        # Dump the full visibility table for diagnostics.
        anchor = next((o for _, _, o, _ in results if o is not None), None)
        if anchor is not None:
            table = find_table(pe, anchor)
            print(f"\nForm-set visibility table ({len(table)} entries, "
                  f"0x{table[0][0]:X}–0x{table[-1][0] + ENTRY_SIZE:X}):")
            for off, guid_hex, flag in table:
                mark = "*" if guid_hex in {g for g, _ in KNOWN_PATTERNS} else " "
                print(f" {mark} 0x{off:05X}  {guid_hex}  {flag}")

        if patchable == len(KNOWN_PATTERNS):
            print("\nRESULT: all 3 patterns present and patchable — "
                  "this firmware is supported.")
            if args.emit:
                lines = ["Op Loaded", "H2OFormBrowserDxe"]
                for guid_hex, _ in KNOWN_PATTERNS:
                    lines += ["Op Patch", "Pattern",
                              guid_hex + "00000000",
                              guid_hex + "01000000"]
                lines += ["Op End", "", "Op LoadFromFV", "SetupUtilityApp"]
                Path(args.emit).write_text("\n".join(lines) + "\n")
                print(f"wrote {args.emit}")
            sys.exit(0)
        else:
            print("\nRESULT: UNSUPPORTED firmware — one or more form-set GUIDs "
                  "are missing or changed.\nOpen a GitHub issue and paste this "
                  "whole output.")
            sys.exit(1)
    finally:
        if args.keep or args.workdir:
            print(f"\n(workdir kept: {workdir})")
        else:
            shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    main()
