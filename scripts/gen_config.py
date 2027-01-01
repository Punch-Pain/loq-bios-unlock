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
                e.g. SECN26WW -> SECN, verified_bios = the list of exact BIOS
                tags verified against the config, e.g. ["SECN26WW"]) so that
                scripts/install.sh and scripts/install.ps1 pick it up
                automatically. Legacy entries that still carry a single
                bios_version field are read and accepted everywhere.
                An existing config file with different content is NEVER
                overwritten: the generated config is written next to it as
                configs/<name>_new.cfg and a warning is printed instead.

The three GUIDs already known to this repo (KNOWN_PATTERNS, the ones baked
into configs/lenovo_loq_15irx11_83sc.cfg) are kept purely as a cross-check: if
discovery reproduces them, the run reports "discovery matches known patterns";
if discovery finds different GUIDs, the config is still generated for the new
firmware and a note is printed.

Every failure prints a plain-language message saying what to do about it.
Exit codes (for scripting):
  0  all target form sets found and patchable (flags 00000000)
  1  firmware/data problem (unsupported firmware: a target title is missing
     from the IFR, its GUID is absent from H2OFormBrowserDxe or sits outside
     the visibility table; hash mismatch; no BIOS tag; bad catalog JSON) —
     open a GitHub issue with this output
  2  environment/tool error (missing 7z / uefiextract, bad download, cannot
     read or write a file, ...)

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
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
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


def die(msg: str, code: int = 1) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def _ensure_dir(path: Path) -> None:
    try:
        path.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        die(f"cannot write to {path}: {exc.strerror or exc}", 2)


def _write_text(path: Path, text: str) -> None:
    _ensure_dir(path.parent if str(path.parent) else Path("."))
    try:
        path.write_text(text, encoding="utf-8")
    except OSError as exc:
        die(f"cannot write to {path}: {exc.strerror or exc}", 2)


def _read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as exc:
        die(f"cannot read from {path}: {exc.strerror or exc}", 2)


def _check_writable_target(path: Path) -> None:
    """Fail early if `path` cannot be created, before any other writes."""
    if path.exists():
        if path.is_dir():
            die(f"cannot write to {path}: it is a directory", 2)
        if not os.access(path, os.W_OK):
            die(f"cannot write to {path}: permission denied", 2)
        return
    parent = path.parent if str(path.parent) else Path(".")
    probe = parent
    while not probe.exists():
        if probe.parent == probe:
            die(f"cannot write to {path}: no existing parent directory", 2)
        probe = probe.parent
    if not probe.is_dir():
        die(f"cannot write to {path}: {probe} is not a directory", 2)
    if not os.access(probe, os.W_OK | os.X_OK):
        die(f"cannot write to {path}: {probe} is not writable", 2)


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw)
    except FileNotFoundError:
        die(MISSING_TOOL_HELP.get(
            cmd[0], f"'{cmd[0]}' not found — install it and make sure it is on PATH"), 2)
    except subprocess.CalledProcessError as e:
        die(f"command failed: {' '.join(cmd)}\n{e.stderr.strip()[:500]}", 2)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, dest: Path) -> None:
    _ensure_dir(dest.parent)
    print(f"downloading {url} ...")
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=120) as r, open(dest, "wb") as f:
            shutil.copyfileobj(r, f)
    except Exception as e:  # URLError, HTTPError, timeout, disk error, ...
        try:
            dest.unlink(missing_ok=True)
        except OSError:
            pass
        die(f"download failed: {url}\n  {e}\n"
            "Check your internet connection, or download the BIOS package "
            "manually from Lenovo support and rerun with "
            "--bios /path/to/the-downloaded-file.exe", 2)


def _safe_cache_name(url: str) -> str:
    """Safe local cache filename for a URL (hash-based if basename unusable)."""
    path = urllib.parse.urlsplit(url).path
    name = urllib.parse.unquote(path.rsplit("/", 1)[-1])
    if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}", name) and name not in (".", ".."):
        return name
    digest = hashlib.sha256(url.encode("utf-8")).hexdigest()[:16]
    return f"url-{digest}.bin"


def obtain_bios(spec: str, workdir: Path) -> tuple[Path, str | None]:
    """Return (path to BIOS .exe, expected sha256 or None)."""
    key = spec.strip().lower()
    if key in PINNED_BIOS:
        url, want, _device = PINNED_BIOS[key]
        dest = workdir / f"{key}.exe"
        if not dest.exists():
            download(url, dest)
        return dest, want
    if spec.startswith(("http://", "https://")):
        # Unpinned URL: there is no hash to verify a cached file against, so
        # always download fresh instead of trusting a leftover cache file.
        dest = workdir / _safe_cache_name(spec)
        download(spec, dest)
        return dest, None
    p = Path(spec)
    if not p.is_file():
        die(f"no such file: {p}\n"
            f"Pass a pinned BIOS name ({', '.join(PINNED_BIOS)}), a URL, or a "
            "path to a BIOS .exe downloaded from Lenovo support.", 2)
    return p, None


def extract_rom(exe: Path, workdir: Path) -> Path:
    out = workdir / "rom" / exe.stem
    _ensure_dir(out)
    rom = out / "signed_SE.ROM"
    if not rom.exists():
        run(["7z", "x", "-y", f"-o{out}", str(exe), "signed_SE.ROM"])
    if not rom.exists():
        die("signed_SE.ROM not found inside the BIOS package. This package does "
            "not have the expected Lenovo layout; extract the package manually "
            "with 7-Zip, find signed_SE.ROM and rerun with --bios pointing at "
            "the folder containing it, or open an issue with the package URL.", 1)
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
        die("uefiextract produced no dump directory", 2)
    return dump


def find_driver(dump: Path) -> Path:
    hits = [p for p in dump.rglob("body.bin")
            if "H2OFormBrowserDxe" in str(p.parent)
            and "PE32" in str(p.parent)]
    if not hits:
        die("H2OFormBrowserDxe PE32 section not found in firmware — "
            "this BIOS is not an Insyde H2O layout this tool understands", 1)
    return hits[0]


MAX_TABLE_ENTRIES = 64  # sanity bound for the walk in each direction


def _entry_flag(pe: bytes, off: int) -> str | None:
    """Return the 4-byte flag of a plausible [GUID][flag] table entry."""
    if off < 0 or off + ENTRY_SIZE > len(pe):
        return None
    if pe[off:off + 16] == b"\x00" * 16:
        return None  # zero padding is not a form-set entry
    f = pe[off + 16:off + 20]
    if f in (b"\x00\x00\x00\x00", b"\x01\x00\x00\x00"):
        return f.hex()
    return None


def find_table(pe: bytes, anchor_off: int) -> list[tuple[int, str, str]]:
    """Reconstruct the [GUID][flag] table around a known entry (stride 0x14).

    Walks at most MAX_TABLE_ENTRIES entries in each direction and treats an
    all-zero GUID slot as the end of the table, so an adjacent zero-filled
    region cannot yield thousands of bogus entries.
    """
    start = anchor_off
    back = 0
    while back < MAX_TABLE_ENTRIES and _entry_flag(pe, start - ENTRY_SIZE) is not None:
        start -= ENTRY_SIZE
        back += 1
    table: list[tuple[int, str, str]] = []
    limit = back + 1 + MAX_TABLE_ENTRIES
    off = start
    while len(table) < limit:
        flag = _entry_flag(pe, off)
        if flag is None:
            break
        table.append((off, pe[off:off + 16].hex().upper(), flag))
        off += ENTRY_SIZE
    return table


def _find_all(pe: bytes, needle: bytes):
    """Yield every offset where needle occurs in pe."""
    start = 0
    while True:
        off = pe.find(needle, start)
        if off == -1:
            return
        yield off
        start = off + 1


def resolve_targets(pe: bytes, ifr_data: "ifr.IfrData"):
    """Map each TARGET_TITLES form set to its GUID location in the driver.

    Each target GUID is resolved against the reconstructed visibility table,
    not the first raw occurrence in the PE (the same 16 bytes can occur
    coincidentally outside the table). An occurrence outside any plausible
    table is reported as unsupported instead of being used.

    Returns (found, missing, table); found entries are
    (title, raw_guid_hex, canonical_guid, offset, flag_hex).
    """
    found, missing = [], []
    targets = []
    for title in TARGET_TITLES:
        fs = ifr_data.find(title)
        if fs is None:
            missing.append((title, "title not in SetupUtility IFR form-set table"))
        else:
            targets.append((title, fs))

    occurrences = {
        title: list(_find_all(pe, bytes.fromhex(fs.guid_hex)))
        for title, fs in targets
    }

    # Reconstruct a table around every candidate occurrence that looks like a
    # real entry; keep the table covering the most target GUIDs (ties: longer).
    best_hits, best_len = 0, 0
    best_entries: dict[int, tuple[int, str, str]] = {}
    seen_starts: set[int] = set()
    for title, _fs in targets:
        for off in occurrences[title]:
            if _entry_flag(pe, off) is None:
                continue
            table_entries = find_table(pe, off)
            if not table_entries:
                continue
            start = table_entries[0][0]
            if start in seen_starts:
                continue
            seen_starts.add(start)
            entries = {e[0]: e for e in table_entries}
            hits = sum(1 for t, _f in targets
                       if any(o in entries for o in occurrences[t]))
            if (hits, len(table_entries)) > (best_hits, best_len):
                best_hits, best_len = hits, len(table_entries)
                best_entries = entries
    table = [best_entries[k] for k in sorted(best_entries)]

    for title, fs in targets:
        entry = next((best_entries[o] for o in occurrences[title]
                      if o in best_entries), None)
        if entry is not None:
            off, guid_hex, flag = entry
            found.append((title, guid_hex, fs.guid, off, flag))
        elif occurrences[title]:
            missing.append((
                title,
                f"GUID {fs.guid_hex} found outside the visibility table — "
                "unsupported layout"))
        else:
            missing.append((title, f"GUID {fs.guid_hex} not in H2OFormBrowserDxe"))
    return found, missing, table


def bios_prefix(version: str | None) -> str:
    """Firmware family tag of a BIOS version: trailing digits/WW stripped.

    SECN26WW -> SECN. Returns "" when no version tag is known.
    """
    if not version:
        return ""
    return re.sub(r"\d.*$", "", version.strip().upper())


def update_catalog(config_name: str, device: str, prefix: str,
                   bios_version: str | None) -> str:
    """Add or refresh the configs/catalog.json entry for config_name.

    A new entry records config/device/bios_prefix and verified_bios: the list
    of exact BIOS versions verified against that config (starting with the
    version just analysed). An existing entry keeps its fields (vendor, mtm,
    family, bios_version, verified_bios, ...) and only fills in values that
    are missing. Returns the catalog path relative to the repository root.
    """
    catalog = {"devices": []}
    if CATALOG_PATH.is_file():
        try:
            loaded = json.loads(_read_text(CATALOG_PATH))
        except ValueError as exc:
            die(f"{CATALOG_PATH.relative_to(REPO_ROOT)} is not valid JSON "
                f"({exc}); fix or delete it and rerun", 1)
        if not (isinstance(loaded, dict)
                and isinstance(loaded.get("devices"), list)):
            die(f"{CATALOG_PATH.relative_to(REPO_ROOT)} has no \"devices\" "
                "list; fix or delete it and rerun", 1)
        catalog = loaded
    entry = {"config": config_name, "device": device}
    if prefix:
        entry["bios_prefix"] = prefix
    if bios_version:
        entry["verified_bios"] = [bios_version]
    devices = catalog["devices"]
    for index, existing in enumerate(devices):
        if isinstance(existing, dict) and existing.get("config") == config_name:
            refreshed = dict(existing)
            refreshed["config"] = config_name
            refreshed["device"] = device
            if prefix:
                refreshed["bios_prefix"] = prefix
            if bios_version and not refreshed.get("verified_bios"):
                refreshed["verified_bios"] = [bios_version]
            if bios_version and not refreshed.get("bios_version"):
                # Legacy field, still honoured by the installers.
                refreshed["bios_version"] = bios_version
            devices[index] = refreshed
            break
    else:
        devices.append(entry)
    _write_text(CATALOG_PATH,
                json.dumps(catalog, indent=2, ensure_ascii=False) + "\n")
    return str(CATALOG_PATH.relative_to(REPO_ROOT))


def write_doc(path: Path, ifr_data: "ifr.IfrData", bios: str, sha256: str,
              device: str) -> None:
    """Write the settings documentation JSON for DOC_TITLES."""
    doc = {
        "device": device,
        "bios": bios,
        "source_sha256": sha256,
        "generated_by": "scripts/gen_config.py --doc",
        "formsets": {},
    }
    for title in DOC_TITLES:
        fs = ifr_data.find(title)
        if fs is None:
            die(f"--doc: form set {title!r} not found in the IFR", 1)
        doc["formsets"][title] = fs.to_dict()
    _write_text(path, json.dumps(doc, indent=2, ensure_ascii=False) + "\n")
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

    # Pinned keys are case-insensitive; paths/URLs are left untouched.
    pinned_key = args.bios.strip().lower()
    pinned = PINNED_BIOS.get(pinned_key)

    # Validate the --doc target BEFORE any config/catalog write, so a failure
    # here cannot leave half-done state behind.
    if args.doc:
        _check_writable_target(Path(args.doc))

    workdir = args.workdir or REPO_ROOT / "binaryblobs"
    _ensure_dir(workdir)
    try:
        if Path(args.bios).is_dir():
            rom = Path(args.bios) / "signed_SE.ROM"
            if not rom.is_file():
                die(f"{args.bios} does not contain signed_SE.ROM\n"
                    "Extract the BIOS package with 7-Zip, copy signed_SE.ROM into "
                    "a folder, and pass that folder to --bios.", 2)
            got = sha256_file(rom)
            print(f"firmware     : {rom} (pre-extracted, not hash-pinned)")
            print(f"SHA-256      : {got}")
            exe = rom
        else:
            exe, want = obtain_bios(args.bios, workdir)
            got = sha256_file(exe)
            print(f"BIOS package : {exe.name}")
            if pinned:
                print(f"device       : {pinned[2]}")
            print(f"SHA-256      : {got}")
            if want and got != want:
                die(f"hash mismatch! expected {want}\n"
                    "This is NOT the BIOS this config was verified against — do "
                    "not use this file. Delete it from "
                    f"{workdir} and download the package again from Lenovo support.",
                    1)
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

        found, missing, table = resolve_targets(pe, ifr_data)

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
        if table:
            discovered_set = {g for _, g, _, _, _ in found}
            print(f"\nForm-set visibility table ({len(table)} entries, "
                  f"0x{table[0][0]:X}–0x{table[-1][0] + ENTRY_SIZE:X}):")
            for off, guid_hex, flag in table:
                mark = "*" if guid_hex in discovered_set else " "
                print(f" {mark} 0x{off:05X}  {guid_hex}  {flag}")
        else:
            print("\n(no form-set visibility table found in H2OFormBrowserDxe)")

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
            _write_text(out, config_text)
            print(f"wrote {args.emit}")
        else:
            _ensure_dir(CONFIGS_DIR)
            matched = None
            for cfg in sorted(CONFIGS_DIR.glob("*.cfg")):
                if _read_text(cfg) == config_text:
                    matched = cfg
                    break
            if matched:
                print(f"\nmatches {matched.relative_to(REPO_ROOT)} — device "
                      "already supported")
            else:
                if pinned:
                    device = pinned[2]
                    friendly = args.device or DEVICE_NAME
                elif version:
                    device = version.lower()
                    friendly = args.device or device
                else:
                    die("could not identify a BIOS version tag in the firmware, "
                        "so the new config has no automatic name — rerun with "
                        "--emit PATH to pick the filename yourself", 1)
                out = CONFIGS_DIR / f"{device}.cfg"
                if out.exists() and _read_text(out) != config_text:
                    # Never overwrite an existing config with different
                    # content (a wrong-GUID discovery must not clobber a
                    # verified config): emit beside it instead.
                    new_out = CONFIGS_DIR / f"{device}_new.cfg"
                    rel = new_out.relative_to(REPO_ROOT)
                    if (new_out.exists()
                            and _read_text(new_out) != config_text):
                        die(f"cannot write to {new_out}: it already exists "
                            f"with different content; review and remove "
                            f"{new_out} and rerun", 2)
                    _write_text(new_out, config_text)
                    print(f"\nWARNING: generated config differs from the "
                          f"existing {out.relative_to(REPO_ROOT)}.")
                    print(f"WARNING: the verified config was NOT overwritten; "
                          f"review {rel}")
                    print(f"wrote {rel} (not added to catalog — compare it "
                          f"with {out.relative_to(REPO_ROOT)} first)")
                else:
                    _write_text(out, config_text)
                    rel = out.relative_to(REPO_ROOT)
                    catalog_rel = update_catalog(out.name, friendly,
                                                 bios_prefix(version), version)
                    print(f"\nwrote {rel} (new device)")
                    print(f"catalog: {catalog_rel} entry for {out.name} "
                          f"added/refreshed (device: {friendly}, "
                          f"bios_prefix: {bios_prefix(version) or '(none)'}, "
                          f"verified_bios: [{version or '(none)'}])")
                    print("Next: re-run scripts/install.sh (Linux) or "
                          "install.ps1 (Windows) — it will detect your machine "
                          "and use this config.")
                    print("If it works on your device, open a PR adding this "
                          "config file, its catalog entry and a row to the "
                          "Supported devices table in README.md.")
        if args.doc:
            bios_name = (pinned_key.upper() if pinned
                         else (version or exe.stem.upper()))
            doc_device = (args.device
                          or (DEVICE_NAME if pinned else None)
                          or version
                          or exe.stem.upper())
            write_doc(Path(args.doc), ifr_data, bios_name, got, doc_device)
        sys.exit(0)
    finally:
        print(f"\n(cache: {workdir})")


if __name__ == "__main__":
    try:
        main()
    except OSError as exc:
        die(f"cannot access {exc.filename or 'file'}: "
            f"{exc.strerror or exc}", 2)
