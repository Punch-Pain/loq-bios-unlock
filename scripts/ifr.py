#!/usr/bin/env python3
"""ifr.py — parse the HII/IFR form definitions out of an Insyde H2O SetupUtility.

Stdlib only. Reads the SetupUtility PE32 body extracted from a UEFIExtract dump
of a Lenovo/Insyde H2O firmware image and reconstructs, for every form set:

  * the form-set GUID (raw 16-byte form used by H2OFormBrowserDxe),
  * the form-set title,
  * the tree of forms -> settings (question prompts) with REF-linked subforms
    expanded inline.

H2O format quirks (all verified against SECN22WW/SECN26WW; do not "fix" these
to match the generic UEFI HII model — they are not the generic model):

  1. IFR op header is 2 bytes: `opcode u8` then `u8 length_and_scope`, where
     `length = byte1 & 0x7F` and the *MSB is the scope bit*. Using the whole
     byte1 as length silently desynchronises the opcode stream.
  2. String packages are Insyde-custom ("H2O string package"): u32 total
     length at +0, 0x34 at +8 and +0x0C, then per-language blocks. Strings are
     `0x14` blocks holding a UCS-2 (UTF-16LE) NUL-terminated string, numbered
     sequentially from 1. `en-US` is always the first language block.
     The same image has *two* string packages with independent ID spaces;
     a form package is associated with the nearest preceding string package
     in the PE32 image (offset order), not by GUID reference.
  3. Form packages are H2O-custom too: 8-byte header (u32 package_length,
     u16 package_length-4, u8 0, u8 2) followed by the IFR stream starting
     at EFI_IFR_FORM_SET_OP (0x0E, scoped): GUID(16 bytes) + FormSetTitle
     (u16 string id) + Help (u16 string id).
  4. There are NO standard UEFI HII package-list GUIDs / package headers in
     this image: of the 14 form packages only 10 are discoverable from the
     HII descriptor table, the other 4 have to be found by signature scan
     (the `0E A7` form-set opcode + the 8-byte header sanity check used here).
  5. GUIDs are stored raw (16 bytes, EFI_GUID memory byte order). The bytes
     are *identical* between the IFR and the H2OFormBrowserDxe form-set
     table, so the raw hex is what SREP patterns / the driver table use.
     The canonical display form is `uuid.UUID(bytes_le=raw16)`.

Usage:
  python3 scripts/ifr.py <dump_root_or_SetupUtility_pe32> [--json OUT]
                         [--formset TITLE ...]

Without --json the form-set GUID -> title table is printed. With --json the
settings tree of the named form sets (default: Advanced, Power) is written.
"""

from __future__ import annotations

import argparse
import json
import struct
import sys
import uuid
from dataclasses import dataclass, field
from pathlib import Path

# ---------------------------------------------------------------------------
# Opcodes (UEFI 2.3 / PI 1.2 numbering as emitted by Insyde H2O)
# ---------------------------------------------------------------------------
IFR_FORM_OP = 0x01
IFR_FORM_SET_OP = 0x0E
IFR_REF_OP = 0x0F
IFR_END_OP = 0x29

# Opcodes whose payload begins with (Prompt u16, Help u16). These are the
# questions = the settings a user can actually change. LOCKED (0x0B) never
# occurs; ACTION is 0x0C. Static TEXT (0x03) and SUBTITLE (0x02) are labels,
# REF (0x0F) is a submenu link and handled separately.
QUESTION_OPS = {
    0x05: "ONE_OF",
    0x06: "CHECKBOX",
    0x07: "NUMERIC",
    0x08: "PASSWORD",
    0x0C: "ACTION",
    0x1A: "DATE",
    0x1B: "TIME",
    0x1C: "STRING",
    0x23: "ORDERED_LIST",
}

# H2O string block type 0x14 = UCS-2 NUL-terminated string, no font info.
H2O_SIBT_UCS2 = 0x14

# '\x01\x00' + "en-US" + '\x00' etc: language marker inside a string package.
_LANG_MARKER = b"\x01\x00"
_LANG_LETTERS = frozenset(b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")


def _u16(data: bytes, off: int) -> int:
    return struct.unpack_from("<H", data, off)[0]


def _u32(data: bytes, off: int) -> int:
    return struct.unpack_from("<I", data, off)[0]


def _norm(text: str) -> str:
    """Collapse H2O prompt padding: indentation, trailing spaces, CR/LF runs."""
    return " ".join(text.split())


# ---------------------------------------------------------------------------
# Public data model
# ---------------------------------------------------------------------------
@dataclass
class FormNode:
    """A form, plus the subforms reached from it through REF questions."""

    form_id: int
    title: str
    settings: list[str] = field(default_factory=list)
    subforms: list["FormNode"] = field(default_factory=list)

    def walk(self):
        yield self
        for sub in self.subforms:
            yield from sub.walk()

    def setting_count(self) -> int:
        return sum(len(node.settings) for node in self.walk())

    def to_dict(self, include_form_id: bool = False) -> dict:
        d: dict = {}
        if include_form_id:
            d["form_id"] = self.form_id
        d["title"] = self.title
        d["settings"] = list(self.settings)
        d["subforms"] = [s.to_dict(include_form_id) for s in self.subforms]
        return d


@dataclass
class FormSet:
    """One H2O form package (EFI_IFR_FORM_SET_OP scope)."""

    raw_guid16: bytes
    title: str
    forms: list[FormNode] = field(default_factory=list)

    @property
    def guid(self) -> str:
        """Canonical hyphenated GUID (upper case)."""
        return str(uuid.UUID(bytes_le=self.raw_guid16)).upper()

    @property
    def guid_hex(self) -> str:
        """Raw 16-byte hex as stored in H2OFormBrowserDxe (upper case)."""
        return self.raw_guid16.hex().upper()

    def setting_count(self) -> int:
        return sum(f.setting_count() for f in self.forms)

    def to_dict(self, include_form_id: bool = False) -> dict:
        return {
            "guid": self.guid,
            "forms": [f.to_dict(include_form_id) for f in self.forms],
        }


@dataclass
class IfrData:
    formsets: list[FormSet]
    #: raw 16-byte GUID hex (upper) -> form-set title
    guid_title: dict[str, str]
    #: form-set title -> FormSet (first occurrence wins)
    by_title: dict[str, FormSet]

    def find(self, title: str) -> FormSet | None:
        return self.by_title.get(title)


# ---------------------------------------------------------------------------
# String packages
# ---------------------------------------------------------------------------
def _parse_string_blocks(data: bytes, start: int, limit: int) -> list[str]:
    """Parse consecutive 0x14 UCS-2 string blocks -> list (1-based IDs)."""
    out: list[str] = []
    p = start
    while p < limit and data[p] == H2O_SIBT_UCS2:
        p += 1
        chars: list[str] = []
        while p + 1 < limit:
            ch = _u16(data, p)
            p += 2
            if ch == 0:
                break
            chars.append(chr(ch))
        out.append("".join(chars))
    return out


def _iter_lang_markers(data: bytes, start: int, end: int):
    """Yield (marker_offset, lang_name, strings_start) for `\\x01\\x00xx-YY\\x00`."""
    i = start
    while True:
        i = data.find(_LANG_MARKER, i, end)
        if i < 0:
            return
        lang = data[i + 2:i + 7]
        if (len(lang) == 5 and lang[2:3] == b"-"
                and lang[0] in _LANG_LETTERS and lang[1] in _LANG_LETTERS
                and lang[3] in _LANG_LETTERS and lang[4] in _LANG_LETTERS
                and data[i + 7:i + 8] == b"\x00"):
            yield i, lang.decode("ascii"), i + 8
            i += 8
        else:
            i += 1


def find_string_packages(data: bytes) -> list[dict]:
    """Locate H2O string packages and parse their per-language string tables.

    Header (48 bytes for the first language block):
      +0x00 u32 total_length
      +0x04 u32 (type << 24 | first_language_block_length)
      +0x08 u32 0x34
      +0x0C u32 0x34
      +0x10..+0x2F zeros
      +0x30 u16 language_count
      +0x32 CHAR8[] language name ('en-US'), NUL
      +0x38 string blocks (0x14 + UCS-2 NUL terminated)
    Further language blocks start 0x2C before their language marker.
    """
    packages: list[dict] = []
    seen: set[int] = set()
    for m_off, _lang, _s in _iter_lang_markers(data, 0, len(data)):
        for hdr_back in (0x30, 0x2C):
            start = m_off - hdr_back
            if start < 0 or start in seen:
                continue
            if _u32(data, start + 8) != 0x34 or _u32(data, start + 12) != 0x34:
                continue
            total = _u32(data, start)
            if not (0x100 <= total <= 0x200000) or start + total > len(data):
                continue
            pkg_end = start + total
            langs: dict[str, list[str]] = {}
            for lm_off, lang, str_start in _iter_lang_markers(data, start, pkg_end):
                if data[str_start:str_start + 1] != bytes([H2O_SIBT_UCS2]):
                    continue
                langs[lang] = _parse_string_blocks(data, str_start, pkg_end)
            if "en-US" in langs:
                seen.add(start)
                packages.append({
                    "offset": start,
                    "length": total,
                    "langs": langs,
                    "en": langs["en-US"],
                })
            break
    return packages


# ---------------------------------------------------------------------------
# IFR form packages
# ---------------------------------------------------------------------------
def find_form_packages(data: bytes) -> list[dict]:
    """Scan for H2O IFR form packages (8-byte header + FORM_SET at +8).

    8-byte H2O header:
      +0 u32 package_length
      +4 u16 package_length - 4
      +6 u8  (package_length - 4) >> 16
      +7 u8  2
    followed by EFI_IFR_FORM_SET_OP: opcode 0x0E, length 0x27 | scope 0x80,
    GUID (16 bytes raw), FormSetTitle u16, Help u16.
    """
    out: list[dict] = []
    i = 0
    while True:
        i = data.find(bytes([IFR_FORM_SET_OP, 0xA7]), i)
        if i < 0 or i < 8:
            break
        start = i - 8
        total = _u32(data, start)
        if (_u16(data, start + 4) == (total - 4) & 0xFFFF
                and data[start + 6] == ((total - 4) >> 16) & 0xFF
                and data[start + 7] == 2
                and 0x20 <= total <= 0x100000
                and start + total <= len(data)):
            raw = data[i + 2:i + 18]
            out.append({
                "offset": start,
                "length": total,
                "ifr_offset": i,
                "raw_guid16": raw,
                "guid_hex": raw.hex().upper(),
                "guid": str(uuid.UUID(bytes_le=raw)).upper(),
                "title_ref": _u16(data, i + 18),
                "help_ref": _u16(data, i + 20),
            })
        i += 1
    return out


# ---------------------------------------------------------------------------
# IFR opcode tree
# ---------------------------------------------------------------------------
def _parse_scope(data: bytes, p: int, end: int) -> tuple[list[tuple[int, bytes, list | None]], int]:
    """Parse ops from `p` until the matching END (0x29) or `end`.

    Returns (nodes, next_offset); node = (opcode, payload, children|None).
    """
    nodes: list[tuple[int, bytes, list | None]] = []
    while p + 2 <= end:
        op = data[p]
        b1 = data[p + 1]
        ln = b1 & 0x7F
        if ln < 2 or p + ln > end:
            break
        payload = data[p + 2:p + ln]
        p += ln
        children = None
        if b1 & 0x80:
            children, p = _parse_scope(data, p, end)
        if op == IFR_END_OP:
            return nodes, p
        nodes.append((op, payload, children))
    return nodes, p


def _walk(nodes):
    for node in nodes:
        yield node
        if node[2]:
            yield from _walk(node[2])


def _ref_target(payload: bytes) -> int | None:
    """FormId referenced by an EFI_IFR_REF2 (=0x0F, len 15) question."""
    # payload = Prompt u16, Help u16, QuestionId u16, VarStoreId u16,
    #           VarStoreInfo u16, Flags u8, [FormId u16]
    return _u16(payload, 11) if len(payload) >= 13 else None


def _build_forms(data: bytes, pkg: dict, strings: list[str]):
    """Return (formset_node, by_id, top_order) for one form package."""
    nodes, _ = _parse_scope(data, pkg["ifr_offset"], pkg["offset"] + pkg["length"])
    if not nodes or nodes[0][0] != IFR_FORM_SET_OP:
        raise ValueError(f"form package @ {pkg['offset']:#x}: no FORM_SET op")
    formset = nodes[0]
    n = len(strings)
    S = lambda ref: strings[ref - 1] if 1 <= ref <= n else ""  # noqa: E731

    forms: dict[int, tuple[int, list]] = {}
    order: list[int] = []
    for op, payload, kids in formset[2] or []:
        if op == IFR_FORM_OP and kids is not None and len(payload) >= 4:
            form_id = _u16(payload, 0)
            if form_id not in forms:
                forms[form_id] = (_u16(payload, 2), kids)
                order.append(form_id)
    return formset, forms, order, S


def _node_from_form(form_id: int, forms: dict, S, stack: tuple[int, ...]) -> FormNode:
    title_ref, kids = forms[form_id]
    node = FormNode(form_id=form_id, title=_norm(S(title_ref)))

    def visit(nodes):
        for op, payload, children in nodes:
            if op in QUESTION_OPS and len(payload) >= 4:
                prompt = _norm(S(_u16(payload, 0)))
                if prompt:
                    node.settings.append(prompt)
            elif op == IFR_REF_OP and len(payload) >= 4:
                prompt = _norm(S(_u16(payload, 0)))
                target = _ref_target(payload)
                if target in forms and target not in stack + (form_id,):
                    sub = _node_from_form(target, forms, S, stack + (form_id,))
                    if prompt:
                        sub.title = prompt
                    node.subforms.append(sub)
                elif prompt:
                    # REF to a form that does not exist in this form set (H2O
                    # creates e.g. per-port subforms at runtime): keep the
                    # menu label as a setting so it does not vanish from docs.
                    node.settings.append(prompt)
            if children:
                visit(children)

    visit(kids)
    return node


def parse_setuputility(pe32: bytes) -> IfrData:
    """Parse all H2O form sets out of a SetupUtility PE32 body image."""
    str_pkgs = find_string_packages(pe32)
    form_pkgs = find_form_packages(pe32)

    formsets: list[FormSet] = []
    guid_title: dict[str, str] = {}
    by_title: dict[str, FormSet] = {}
    for pkg in form_pkgs:
        # A form package uses the nearest preceding string package in the image.
        sp = max((s for s in str_pkgs if s["offset"] < pkg["offset"]),
                 key=lambda s: s["offset"], default=None)
        strings = sp["en"] if sp else []
        _formset_node, forms, order, S = _build_forms(pe32, pkg, strings)
        title = _norm(S(pkg["title_ref"]))

        # Roots: forms in this form set that no other form REFs.
        referenced = set()
        for fid in forms:
            _, kids = forms[fid]
            for op, payload, _c in _walk(kids):
                if op == IFR_REF_OP:
                    target = _ref_target(payload)
                    if target in forms and target != fid:
                        referenced.add(target)
        roots = [fid for fid in order if fid not in referenced]
        if not roots:
            roots = order

        fs = FormSet(
            raw_guid16=pkg["raw_guid16"],
            title=title,
            forms=[_node_from_form(fid, forms, S, ()) for fid in roots],
        )
        formsets.append(fs)
        guid_title[fs.guid_hex] = title
        if title in by_title:
            # Keep the first (existing behaviour) but say so loudly: the
            # caller resolves titles like "Advanced"/"Power" by name, so a
            # duplicate title makes the pick ambiguous.
            print(f"warning: duplicate form-set title {title!r}: keeping "
                  f"{by_title[title].guid_hex}, ignoring {fs.guid_hex}",
                  file=sys.stderr)
        else:
            by_title[title] = fs

    return IfrData(formsets=formsets, guid_title=guid_title, by_title=by_title)


# ---------------------------------------------------------------------------
# Locating the SetupUtility PE32 inside a UEFIExtract dump
# ---------------------------------------------------------------------------
def locate_setuputility(dump_root: Path) -> Path | None:
    """Return the SetupUtility PE32 body.bin (largest match), or None.

    `SetupUtilityApp` also matches the name filter; it is much smaller, so the
    largest body.bin under a *SetupUtility*PE32* path is the real setup driver.
    """
    hits = [p for p in dump_root.rglob("body.bin")
            if "SetupUtility" in str(p.parent) and "PE32" in str(p.parent)]
    if not hits:
        return None
    return max(hits, key=lambda p: p.stat().st_size)


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
DEFAULT_TITLES = ["Advanced", "Power"]


def _flatten(groups) -> list[str]:
    out: list[str] = []
    for g in groups or []:
        out.extend(g)
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="Parse H2O HII/IFR form sets from a UEFIExtract dump "
                    "(or a SetupUtility PE32 body.bin) and print the "
                    "GUID -> title table.")
    ap.add_argument("target",
                    help="UEFIExtract dump root directory, or path to the "
                         "SetupUtility PE32 body.bin")
    ap.add_argument("--json", metavar="OUT",
                    help="write the settings tree of the selected form sets")
    ap.add_argument("--formset", metavar="TITLE", action="append", nargs="+",
                    help=f"form-set title to select (repeatable; default: "
                         f"{', '.join(DEFAULT_TITLES)})")
    args = ap.parse_args(argv)

    target = Path(args.target)
    if target.is_dir():
        pe_path = locate_setuputility(target)
        if pe_path is None:
            print(f"error: no SetupUtility PE32 section under {target}",
                  file=sys.stderr)
            return 2
    elif target.is_file():
        pe_path = target
    else:
        print(f"error: no such file or directory: {target}", file=sys.stderr)
        return 2

    try:
        pe = pe_path.read_bytes()
    except OSError as exc:
        print(f"error: cannot read {pe_path}: {exc.strerror or exc}",
              file=sys.stderr)
        return 2
    data = parse_setuputility(pe)

    print(f"SetupUtility PE32 : {pe_path} ({len(pe)} bytes)")
    print(f"form sets         : {len(data.formsets)}")
    print("\nFORM-SET GUID -> TITLE (H2O raw byte order)")
    for fs in data.formsets:
        print(f"  {fs.guid_hex}  {fs.guid}  {fs.title!r}  "
              f"({len(fs.forms)} root form(s), {fs.setting_count()} settings)")

    titles = _flatten(args.formset) if args.formset else list(DEFAULT_TITLES)
    if args.json:
        doc = {"formsets": {}}
        for title in titles:
            fs = data.find(title)
            if fs is None:
                print(f"error: form set {title!r} not found "
                      f"(have: {', '.join(sorted(data.by_title))})",
                      file=sys.stderr)
                return 1
            doc["formsets"][title] = fs.to_dict()
        out_path = Path(args.json)
        try:
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_text(
                json.dumps(doc, indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8")
        except OSError as exc:
            print(f"error: cannot write to {out_path}: "
                  f"{exc.strerror or exc}", file=sys.stderr)
            return 2
        print(f"\nwrote {args.json} "
              f"({', '.join(f'{t}: {data.find(t).setting_count()} settings' for t in titles)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
