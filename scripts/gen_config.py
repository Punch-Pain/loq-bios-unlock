#!/usr/bin/env python3
"""gen_config.py — discover and verify SREP patch patterns for a Lenovo BIOS.

Downloads a Lenovo BIOS update (or takes a local one), extracts the
H2OFormBrowserDxe DXE driver *and* the SetupUtility driver, parses the HII/IFR
form definitions in SetupUtility to map form-set titles to GUIDs, and locates
those GUIDs in the H2OFormBrowserDxe form-set visibility table.

The form-set GUIDs are therefore discovered, not hardcoded: the target titles
(TARGET_TITLES below) are looked up in the IFR, their raw GUIDs are searched in
the driver, and the SREP patterns are generated from whatever GUIDs come back.
That makes the tool work on future H2O-based BIOS versions and other LOQ
models, not just the two firmware versions verified in this repo.

The three GUIDs already known to this repo (KNOWN_PATTERNS, the ones baked
into payload/SREP_Config.cfg) are kept purely as a cross-check: if discovery
reproduces them, the run reports "discovery matches known patterns"; if
discovery finds different GUIDs, the config is still generated for the new
firmware and a note is printed.

Exit codes:
  0  all target form sets found and patchable (flags 00000000)
  1  firmware unsupported (a target title is missing from the IFR, or its GUID
     is absent from H2OFormBrowserDxe) — open a GitHub issue with this output
  2  environment/tool error (missing 7z / uefiextract, bad download, ...)

Dependencies: 7z (p7zip), uefiextract (uefitool). No Python packages.

Usage:
  python3 scripts/gen_config.py                     # pinned SECN26WW
  python3 scripts/gen_config.py --bios secn22ww     # pinned SECN22WW
  python3 scripts/gen_config.py --bios /path/secn26ww.exe
  python3 scripts/gen_config.py --bios https://... --emit SREP_Config.cfg
  python3 scripts/gen_config.py --doc documentation/loq_83sc.json
"""

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ifr  # noqa: E402  (sibling module: scripts/ifr.py)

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

# Form-set titles that become visible with the SREP patch, in the order the
# patterns are emitted into SREP_Config.cfg. Do not reorder: the emitted config
# must stay byte-identical to payload/SREP_Config.cfg for the verified BIOSes.
TARGET_TITLES = ["Power", "Advanced", "Main"]

# Form sets written by --doc (settings documentation, not a research dump).
DOC_TITLES = ["Advanced", "Power"]
DEVICE_NAME = "Lenovo LOQ Essential 15IRX11 (83SC)"

# Form-set GUIDs known to this repo (byte order as stored in
# H2OFormBrowserDxe / SREP config), 16-byte hex + human label. Used only as a
# cross-check against what IFR discovery finds.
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
    out = workdir / "rom" / exe.stem
    out.mkdir(parents=True, exist_ok=True)
    rom = out / "signed_SE.ROM"
    if not rom.exists():
        run(["7z", "x", "-y", f"-o{out}", str(exe), "signed_SE.ROM"])
    if not rom.exists():
        die("signed_SE.ROM not found inside the BIOS package "
            "(unexpected package layout — open an issue)")
    return rom


def extract_dump(rom: Path, workdir: Path) -> Path:
    dump = rom.parent / f"{rom.name}.dump"
    if not dump.is_dir():
        print("running uefiextract (this can take a minute) ...")
        run(["uefiextract", str(rom), "dump"], cwd=rom.parent)
    if not dump.is_dir():
        die("uefiextract produced no dump directory")
    return dump


def find_driver(dump: Path) -> Path:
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


def resolve_targets(pe: bytes, ifr_data: "ifr.IfrData"):
    """Map each TARGET_TITLES form set to its GUID location in the driver.

    Returns (found, missing); found entries are
    (title, raw_guid_hex, canonical_guid, offset, flag_hex).
    """
    found, missing = [], []
    for title in TARGET_TITLES:
        fs = ifr_data.find(title)
        if fs is None:
            missing.append((title, "title not in SetupUtility IFR form-set table"))
            continue
        off = pe.find(bytes.fromhex(fs.guid_hex))
        if off == -1:
            missing.append((title, f"GUID {fs.guid_hex} not in H2OFormBrowserDxe"))
            continue
        flag = pe[off + 16:off + 20].hex()
        found.append((title, fs.guid_hex, fs.guid, off, flag))
    return found, missing


def write_doc(path: Path, ifr_data: "ifr.IfrData", bios: str, sha256: str) -> None:
    """Write the settings documentation JSON for DOC_TITLES."""
    doc = {
        "device": DEVICE_NAME,
        "bios": bios,
        "source_sha256": sha256,
        "generated_by": "scripts/gen_config.py --doc",
        "formsets": {},
    }
    for title in DOC_TITLES:
        fs = ifr_data.find(title)
        if fs is None:
            die(f"--doc: form set {title!r} not found in the IFR")
        doc["formsets"][title] = fs.to_dict()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n",
                    encoding="utf-8")
    per_set = ", ".join(
        "%s: %d root form(s), %d settings" % (
            t, len(doc["formsets"][t]["forms"]), ifr_data.find(t).setting_count())
        for t in DOC_TITLES)
    print(f"wrote {path} ({path.stat().st_size} bytes; {per_set})")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--bios", default="secn26ww",
                    help="pinned version key (secn26ww, secn22ww), URL, or path to a BIOS .exe")
    ap.add_argument("--emit", metavar="OUT",
                    help="write a verified SREP_Config.cfg to OUT")
    ap.add_argument("--doc", metavar="OUT",
                    help="write the settings documentation JSON "
                         f"(form sets: {', '.join(DOC_TITLES)}) to OUT")
    ap.add_argument("--workdir", type=Path, default=None,
                    help="downloads/extraction cache "
                         "(default: binaryblobs/ inside the repo, gitignored)")
    args = ap.parse_args()

    workdir = args.workdir or Path(__file__).resolve().parent.parent / "binaryblobs"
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
        dump = extract_dump(rom, workdir)
        pe_path = find_driver(dump)
        pe = pe_path.read_bytes()
        print(f"driver       : H2OFormBrowserDxe ({len(pe)} bytes, from {pe_path.name})")

        setup_path = ifr.locate_setuputility(dump)
        if setup_path is None:
            print("\nRESULT: UNSUPPORTED firmware — SetupUtility PE32 section "
                  "not found, cannot discover form-set GUIDs.\nOpen a GitHub "
                  "issue and paste this whole output.")
            sys.exit(1)
        ifr_data = ifr.parse_setuputility(setup_path.read_bytes())
        print(f"IFR          : {len(ifr_data.formsets)} form sets parsed from "
              f"SetupUtility ({setup_path.stat().st_size} bytes)")

        found, missing = resolve_targets(pe, ifr_data)

        print("\nTarget form sets (discovered from the SetupUtility IFR; "
              "config expects GUID + 00000000):")
        for title, guid_hex, guid_canon, off, flag in found:
            state = FLAGS.get(flag, f"UNEXPECTED flag {flag}")
            print(f"  {'ok' if flag == '00000000' else '??'}       "
                  f"{title:9s} {guid_hex} @ 0x{off:X} — {state} "
                  f"({guid_canon})")
        for title, why in missing:
            print(f"  MISSING   {title:9s} {why}")

        # Dump the full visibility table for diagnostics.
        anchor = found[0][3] if found else None
        if anchor is not None:
            table = find_table(pe, anchor)
            discovered_set = {g for _, g, _, _, _ in found}
            print(f"\nForm-set visibility table ({len(table)} entries, "
                  f"0x{table[0][0]:X}–0x{table[-1][0] + ENTRY_SIZE:X}):")
            for off, guid_hex, flag in table:
                mark = "*" if guid_hex in discovered_set else " "
                print(f" {mark} 0x{off:05X}  {guid_hex}  {flag}")

        patchable = sum(1 for *_, flag in found if flag == "00000000")
        if missing or patchable != len(TARGET_TITLES):
            print("\nRESULT: UNSUPPORTED firmware — one or more form-set GUIDs "
                  "are missing or changed.\nOpen a GitHub issue and paste this "
                  "whole output.")
            sys.exit(1)

        # Cross-check discovery against the GUIDs already known to this repo.
        known = [g for g, _ in KNOWN_PATTERNS]
        discovered = [g for _, g, _, _, _ in found]
        if discovered == known:
            print("\ndiscovery matches known patterns")
        else:
            print("\nnote: new form-set GUIDs discovered — firmware supported "
                  "via generated config")
            for title, guid_hex, _canon, _off, _flag in found:
                if guid_hex not in known:
                    print(f"  {title}: {guid_hex} is not in the known patterns")

        print("\nRESULT: all 3 patterns present and patchable — "
              "this firmware is supported.")
        if args.emit:
            lines = ["Op Loaded", "H2OFormBrowserDxe"]
            for _title, guid_hex, _canon, _off, _flag in found:
                lines += ["Op Patch", "Pattern",
                          guid_hex + "00000000",
                          guid_hex + "01000000"]
            lines += ["Op End", "", "Op LoadFromFV", "SetupUtilityApp"]
            Path(args.emit).write_text("\n".join(lines) + "\n")
            print(f"wrote {args.emit}")
        if args.doc:
            bios_name = (args.bios.upper() if args.bios in PINNED_BIOS
                         else exe.stem.upper())
            write_doc(Path(args.doc), ifr_data, bios_name, got)
        sys.exit(0)
    finally:
        print(f"\n(cache: {workdir})")


if __name__ == "__main__":
    main()
