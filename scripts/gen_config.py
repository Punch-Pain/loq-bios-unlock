#!/usr/bin/env python3
"""gen_config.py — discover and verify SREP patch patterns for a Lenovo BIOS.

Downloads a Lenovo BIOS update (or takes a local one), extracts the
H2OFormBrowserDxe DXE driver *and* the SetupUtility driver, parses the HII/IFR
form definitions in SetupUtility to map form-set titles to GUIDs, and locates
those GUIDs in the H2OFormBrowserDxe form-set visibility table. The BIOS
version is then identified from the extracted firmware image.

The form-set GUIDs are discovered, not hardcoded: the target titles
(TARGET_TITLES below) are looked up in the IFR, their raw GUIDs are searched in
the driver, and the SREP patterns are generated from whatever GUIDs come back.
That makes the tool work on future H2O-based BIOS versions and other LOQ
models, not just the two firmware versions verified in this repo.

Output of the generated config:
  --emit PATH   write the config to PATH, exactly as before.
  (default)     compare the generated config against every configs/*.cfg.
                If one is identical, report which config matched ("device
                already supported") and write nothing. Otherwise write
                configs/<name>.cfg, where <name> is the pinned device name if
                the BIOS is known to this repo, else the identified firmware
                version lowercased (e.g. configs/kfcn29ww.cfg), and add or
                refresh the configs/catalog.json entry for it (device name,
                bios_prefix = firmware tag with trailing digits/WW stripped,
                e.g. SECN26WW -> SECN) so that scripts/install.sh and
                scripts/install.ps1 pick it up automatically.

The three GUIDs already known to this repo (KNOWN_PATTERNS, the ones baked
into configs/lenovo_loq_15irx11_83sc.cfg) are kept purely as a cross-check: if
discovery reproduces them, the run reports "discovery matches known patterns";
if discovery finds different GUIDs, the config is still generated for the new
firmware and a note is printed.

Every failure prints a plain-language message saying what to do about it.
Exit codes (for scripting):
  0  all target form sets found and patchable (flags 00000000)
  1  firmware unsupported (a target title is missing from the IFR, or its GUID
     is absent from H2OFormBrowserDxe) — open a GitHub issue with this output
  2  environment/tool error (missing 7z / uefiextract, bad download, ...)

Dependencies: 7z (p7zip), uefiextract (uefitool). No Python packages.

Usage:
  python3 scripts/gen_config.py                     # pinned SECN26WW
  python3 scripts/gen_config.py --bios secn22ww     # pinned SECN22WW
  python3 scripts/gen_config.py --bios /path/secn26ww.exe
  python3 scripts/gen_config.py --bios /dir/with/signed_SE.ROM
  python3 scripts/gen_config.py --bios https://... --emit /tmp/out.cfg
  python3 scripts/gen_config.py --bios /path/other.exe --device "Lenovo LOQ 15IRX9"
  python3 scripts/gen_config.py --doc documentation/loq_83sc.json
"""

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import urllib.request
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ifr  # noqa: E402  (sibling module: scripts/ifr.py)

REPO_ROOT = Path(__file__).resolve().parent.parent
CONFIGS_DIR = REPO_ROOT / "configs"
CATALOG_PATH = CONFIGS_DIR / "catalog.json"

# --- firmware known to this repo -------------------------------------------
# key -> (download URL, expected SHA-256, device config basename)

PINNED_BIOS = {
    "secn26ww": (
        "https://download.lenovo.com/consumer/mobiles/secn26ww.exe",
        "7d0991746cb4f9a51c4f5035c754c1404f397a916fdffce381393cd81924e3ef",
        "lenovo_loq_15irx11_83sc",
    ),
    "secn22ww": (
        "https://download.lenovo.com/consumer/mobiles/secn22ww.exe",
        "72ca2098294d5cc75acb0b3f1378c8ffe86bcbbdeb11dc358261d39c4b11e69c",
        "lenovo_loq_15irx11_83sc",
    ),
}

# Form-set titles that become visible with the SREP patch, in the order the
# patterns are emitted into the config. Do not reorder: the emitted config
# must stay byte-identical to configs/lenovo_loq_15irx11_83sc.cfg for the
# verified BIOSes.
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


BIOS_TAG_RE = re.compile(rb"[A-Z]{4}\d{2}WW")

MISSING_TOOL_HELP = {
    "7z": (
        "7z not found. Install it: sudo pacman -S p7zip (Arch) / "
        "sudo apt install p7zip-full (Debian/Ubuntu). On Windows: extract "
        "signed_SE.ROM from the BIOS .exe manually with 7-Zip into a folder, "
        "then rerun with --bios pointing at that folder."
    ),
    "uefiextract": (
        "uefiextract not found. Install it: yay -S uefitool-bin (Arch) or "
        "download UEFIExtract from https://github.com/LongSoft/UEFITool/releases "
        "and put it on PATH."
    ),
}


def die(msg: str, code: int = 2) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw)
    except FileNotFoundError:
        die(MISSING_TOOL_HELP.get(
            cmd[0], f"'{cmd[0]}' not found — install it and make sure it is on PATH"))
    except subprocess.CalledProcessError as e:
        die(f"command failed: {' '.join(cmd)}\n{e.stderr.strip()[:500]}")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, dest: Path) -> None:
    print(f"downloading {url} ...")
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=120) as r, open(dest, "wb") as f:
            shutil.copyfileobj(r, f)
    except Exception as e:  # URLError, HTTPError, timeout, disk error, ...
        dest.unlink(missing_ok=True)
        die(f"download failed: {url}\n  {e}\n"
            "Check your internet connection, or download the BIOS package "
            "manually from Lenovo support and rerun with "
            "--bios /path/to/the-downloaded-file.exe")


def obtain_bios(spec: str, workdir: Path) -> tuple[Path, str | None]:
    """Return (path to BIOS .exe, expected sha256 or None)."""
    if spec in PINNED_BIOS:
        url, want, _device = PINNED_BIOS[spec]
        dest = workdir / f"{spec}.exe"
        if not dest.exists():
            download(url, dest)
        return dest, want
    p = Path(spec)
    if spec.startswith(("http://", "https://")):
        dest = workdir / spec.rsplit("/", 1)[-1]
        if not dest.exists():
            download(spec, dest)
        return dest, None
    if not p.is_file():
        die(f"no such file: {p}\n"
            f"Pass a pinned BIOS name ({', '.join(PINNED_BIOS)}), a URL, or a "
            "path to a BIOS .exe downloaded from Lenovo support.")
    return p, None


def extract_rom(exe: Path, workdir: Path) -> Path:
    out = workdir / "rom" / exe.stem
    out.mkdir(parents=True, exist_ok=True)
    rom = out / "signed_SE.ROM"
    if not rom.exists():
        run(["7z", "x", "-y", f"-o{out}", str(exe), "signed_SE.ROM"])
    if not rom.exists():
        die("signed_SE.ROM not found inside the BIOS package. This package does "
            "not have the expected Lenovo layout; extract the package manually "
            "with 7-Zip, find signed_SE.ROM and rerun with --bios pointing at "
            "the folder containing it, or open an issue with the package URL.")
    return rom


def identify_firmware(rom: Path) -> str | None:
    """Return the Lenovo BIOS version tag found in the firmware (e.g. SECN26WW)."""
    hits = BIOS_TAG_RE.findall(rom.read_bytes())
    if not hits:
        return None
    counts = Counter(hits)
    most_common = max(counts.values())
    for hit in hits:  # first occurrence among the most common tags
        if counts[hit] == most_common:
            return hit.decode("ascii")
    return None


def build_config(found) -> str:
    """Render the SREP_Config.cfg content for the discovered form-set GUIDs."""
    lines = ["Op Loaded", "H2OFormBrowserDxe"]
    for _title, guid_hex, _canon, _off, _flag in found:
        lines += ["Op Patch", "Pattern",
                  guid_hex + "00000000",
                  guid_hex + "01000000"]
    lines += ["Op End", "", "Op LoadFromFV", "SetupUtilityApp"]
    return "\n".join(lines) + "\n"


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


def bios_prefix(version: str | None) -> str:
    """Firmware family tag of a BIOS version: trailing digits/WW stripped.

    SECN26WW -> SECN. Returns "" when no version tag is known.
    """
    if not version:
        return ""
    return re.sub(r"\d.*$", "", version.strip().upper())


def update_catalog(config_name: str, device: str, prefix: str) -> str:
    """Add or refresh the configs/catalog.json entry for config_name.

    Keeps any other fields an entry already has (vendor, mtm, family, ...).
    Returns the catalog path relative to the repository root.
    """
    catalog = {"devices": []}
    if CATALOG_PATH.is_file():
        try:
            loaded = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        except ValueError as exc:
            die(f"{CATALOG_PATH.relative_to(REPO_ROOT)} is not valid JSON "
                f"({exc}); fix or delete it and rerun")
        if not (isinstance(loaded, dict)
                and isinstance(loaded.get("devices"), list)):
            die(f"{CATALOG_PATH.relative_to(REPO_ROOT)} has no \"devices\" "
                "list; fix or delete it and rerun")
        catalog = loaded
    entry = {"config": config_name, "device": device}
    if prefix:
        entry["bios_prefix"] = prefix
    devices = catalog["devices"]
    for index, existing in enumerate(devices):
        if isinstance(existing, dict) and existing.get("config") == config_name:
            refreshed = dict(existing)
            refreshed["config"] = config_name
            refreshed["device"] = device
            if prefix:
                refreshed["bios_prefix"] = prefix
            devices[index] = refreshed
            break
    else:
        devices.append(entry)
    CATALOG_PATH.write_text(
        json.dumps(catalog, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8")
    return str(CATALOG_PATH.relative_to(REPO_ROOT))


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
                    help="pinned version key (secn26ww, secn22ww), URL, path to "
                         "a BIOS .exe, or a directory containing signed_SE.ROM")
    ap.add_argument("--emit", metavar="OUT",
                    help="write the generated SREP config to OUT (default: match "
                         "against configs/*.cfg and auto-write configs/<device>.cfg)")
    ap.add_argument("--device", default="", metavar="NAME",
                    help="friendly device name for the new configs/catalog.json "
                         "entry (default: the pinned device name, else the "
                         "firmware version)")
    ap.add_argument("--doc", metavar="OUT",
                    help="write the settings documentation JSON "
                         f"(form sets: {', '.join(DOC_TITLES)}) to OUT")
    ap.add_argument("--workdir", type=Path, default=None,
                    help="downloads/extraction cache "
                         "(default: binaryblobs/ inside the repo, gitignored)")
    args = ap.parse_args()

    workdir = args.workdir or REPO_ROOT / "binaryblobs"
    workdir.mkdir(parents=True, exist_ok=True)
    try:
        if Path(args.bios).is_dir():
            rom = Path(args.bios) / "signed_SE.ROM"
            if not rom.is_file():
                die(f"{args.bios} does not contain signed_SE.ROM\n"
                    "Extract the BIOS package with 7-Zip, copy signed_SE.ROM into "
                    "a folder, and pass that folder to --bios.")
            got = sha256_file(rom)
            print(f"firmware     : {rom} (pre-extracted, not hash-pinned)")
            print(f"SHA-256      : {got}")
            exe = rom
        else:
            exe, want = obtain_bios(args.bios, workdir)
            got = sha256_file(exe)
            print(f"BIOS package : {exe.name}")
            if args.bios in PINNED_BIOS:
                print(f"device       : {PINNED_BIOS[args.bios][2]}")
            print(f"SHA-256      : {got}")
            if want and got != want:
                die(f"hash mismatch! expected {want}\n"
                    "This is NOT the BIOS this config was verified against — do "
                    "not use this file. Delete it from "
                    f"{workdir} and download the package again from Lenovo support.")
            if want:
                print("hash verified against pinned value")

            rom = extract_rom(exe, workdir)

        version = identify_firmware(rom)
        print(f"firmware identifies as: {version or '(no Lenovo BIOS version tag found)'}")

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
        config_text = build_config(found)
        if args.emit:
            out = Path(args.emit)
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(config_text)
            print(f"wrote {args.emit}")
        else:
            CONFIGS_DIR.mkdir(exist_ok=True)
            matched = None
            for cfg in sorted(CONFIGS_DIR.glob("*.cfg")):
                if cfg.read_text() == config_text:
                    matched = cfg
                    break
            if matched:
                print(f"\nmatches {matched.relative_to(REPO_ROOT)} — device "
                      "already supported")
            else:
                if args.bios in PINNED_BIOS:
                    device = PINNED_BIOS[args.bios][2]
                    friendly = args.device or DEVICE_NAME
                elif version:
                    device = version.lower()
                    friendly = args.device or device
                else:
                    die("could not identify a BIOS version tag in the firmware, "
                        "so the new config has no automatic name — rerun with "
                        "--emit PATH to pick the filename yourself")
                out = CONFIGS_DIR / f"{device}.cfg"
                out.write_text(config_text)
                rel = out.relative_to(REPO_ROOT)
                catalog_rel = update_catalog(out.name, friendly,
                                             bios_prefix(version))
                print(f"\nwrote {rel} (new device)")
                print(f"catalog: {catalog_rel} entry for {out.name} "
                      f"added/refreshed (device: {friendly}, bios_prefix: "
                      f"{bios_prefix(version) or '(none)'})")
                print("Next: re-run scripts/install.sh (Linux) or "
                      "install.ps1 (Windows) — it will detect your machine "
                      "and use this config.")
                print("If it works on your device, open a PR adding this config "
                      "file, its catalog entry and a row to the Supported "
                      "devices table in README.md.")
        if args.doc:
            bios_name = (args.bios.upper() if args.bios in PINNED_BIOS
                         else (version or exe.stem.upper()))
            write_doc(Path(args.doc), ifr_data, bios_name, got)
        sys.exit(0)
    finally:
        print(f"\n(cache: {workdir})")


if __name__ == "__main__":
    main()
