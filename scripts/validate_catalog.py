#!/usr/bin/env python3
"""Validate the device-config surface of this repository.

Checks configs/catalog.json, every configs/*.cfg SREP config and the
README "Supported devices" table. Prints plain-language findings and exits
0 when clean, 1 when any error or warning is found.
"""
import argparse
import json
import re
import sys
from pathlib import Path

CATALOG_REL = "configs/catalog.json"
CONFIGS_REL = "configs"
README_REL = "README.md"

STRING_FIELDS = (
    "config",
    "device",
    "vendor",
    "mtm",
    "family",
    "bios_prefix",
    "bios_version",
)
KNOWN_FIELDS = set(STRING_FIELDS) | {"verified_bios"}
HEX40 = re.compile(r"^[0-9A-Fa-f]{40}$")


class Report:
    def __init__(self):
        self.findings = []

    def error(self, message):
        self.findings.append(("ERROR", message))

    def warning(self, message):
        self.findings.append(("WARNING", message))

    @property
    def clean(self):
        return not self.findings


def type_name(value):
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "list"
    if isinstance(value, dict):
        return "object"
    return type(value).__name__


def clean_str(value):
    return value.strip() if isinstance(value, str) else ""


def label(entry):
    device = clean_str(entry.get("device"))
    config = clean_str(entry.get("config"))
    if device and config:
        return f"{device} [{config}]"
    return device or config or "unnamed entry"


def load_catalog(catalog_path, report):
    """Return a list of (index, entry) for catalog objects, reporting shape errors."""
    if not catalog_path.is_file():
        report.error(f"{CATALOG_REL}: file is missing")
        return []
    try:
        text = catalog_path.read_text(encoding="utf-8")
    except OSError as exc:
        report.error(f"{CATALOG_REL}: cannot read file ({exc})")
        return []
    try:
        data = json.loads(text)
    except ValueError as exc:
        report.error(f"{CATALOG_REL}: not valid JSON ({exc})")
        return []
    if not isinstance(data, dict):
        report.error(
            f"{CATALOG_REL}: top-level JSON value must be an object, "
            f"got {type_name(data)}")
        return []
    devices = data.get("devices")
    if not isinstance(devices, list):
        report.error(
            f'{CATALOG_REL}: "devices" must be a list, got {type_name(devices)}')
        return []

    entries = []
    for index, entry in enumerate(devices):
        where = f"{CATALOG_REL}: devices[{index}]"
        if not isinstance(entry, dict):
            report.error(f"{where} must be an object, got {type_name(entry)}")
            continue
        entries.append((index, entry))

        for key, value in entry.items():
            if key not in KNOWN_FIELDS:
                report.error(
                    f"{where}: unknown field {key!r} "
                    f"(known fields: {', '.join(sorted(KNOWN_FIELDS))})")
                continue
            if key == "verified_bios":
                if not isinstance(value, list) or not all(
                        isinstance(item, str) for item in value):
                    report.error(
                        f"{where}.verified_bios must be a list of strings "
                        f"(BIOS versions), got {type_name(value)}")
            elif not isinstance(value, str):
                report.error(
                    f"{where}.{key} must be a string, got {type_name(value)}")

        config = entry.get("config")
        if not isinstance(config, str) or not config.strip():
            report.error(f"{where}: required field 'config' is missing or empty")
        elif "/" in config or "\\" in config or config in (".", ".."):
            report.error(
                f"{where}: config {config!r} must be a plain filename inside "
                f"{CONFIGS_REL}/ (no directory separators)")

        device = entry.get("device")
        if not isinstance(device, str) or not device.strip():
            report.error(
                f"{where} ({label(entry)}): required field 'device' is missing "
                "or empty (it must match the README Supported devices table)")

        has_version = any(
            isinstance(entry.get(key), str) and entry.get(key).strip()
            for key in ("bios_prefix", "bios_version"))
        verified = entry.get("verified_bios")
        has_verified = (
            isinstance(verified, list)
            and any(isinstance(item, str) and item.strip() for item in verified))
        if not (has_version or has_verified):
            report.error(
                f"{where} ({label(entry)}): has no firmware key — needs "
                "bios_prefix, bios_version or verified_bios, otherwise the "
                "entry can never match a machine")
    return entries


def validate_srep(path, display_name):
    """Return a list of plain-language problems for one SREP config file."""
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError as exc:
        return [f"{display_name}: cannot read file ({exc})"]

    problems = []
    has_loaded = False
    module_found = False
    has_end = False
    valid_blocks = 0
    block_seen = False
    total = len(lines)

    index = 0
    while index < total:
        stripped = lines[index].strip()
        if stripped == "Op Loaded":
            has_loaded = True
            nxt = index + 1
            while nxt < total and not lines[nxt].strip():
                nxt += 1
            if nxt < total and not lines[nxt].strip().startswith("Op "):
                module_found = True
                index = nxt + 1
            else:
                problems.append(
                    f"{display_name}: 'Op Loaded' at line {index + 1} is not "
                    "followed by a module name line")
                index += 1
            continue

        if stripped in ("Op Patch", "Pattern"):
            block_seen = True
            if stripped == "Op Patch":
                nxt = index + 1
                while nxt < total and not lines[nxt].strip():
                    nxt += 1
                if nxt >= total or lines[nxt].strip() != "Pattern":
                    problems.append(
                        f"{display_name}: 'Op Patch' at line {index + 1} is "
                        "not followed by a 'Pattern' line")
                    index += 1
                    continue
                pattern_line = nxt
            else:
                pattern_line = index

            cursor = pattern_line + 1
            hex_lines = []
            while (cursor < total and lines[cursor].strip()
                   and not lines[cursor].strip().startswith("Op ")):
                hex_lines.append((cursor + 1, lines[cursor].strip()))
                cursor += 1

            if len(hex_lines) != 2:
                problems.append(
                    f"{display_name}: pattern block at line {pattern_line + 1} "
                    "must have exactly two 40-hex-character lines (GUID + flag "
                    f"pairs), found {len(hex_lines)} line(s)")
            else:
                bad = False
                for lineno, value in hex_lines:
                    if not HEX40.match(value):
                        problems.append(
                            f"{display_name}: pattern block at line "
                            f"{pattern_line + 1}, line {lineno}: {value!r} is "
                            "not a 40-hex-character GUID + flag pair")
                        bad = True
                if not bad:
                    valid_blocks += 1
            index = cursor
            continue

        if stripped == "Op End":
            has_end = True
        index += 1

    if not has_loaded:
        problems.append(f"{display_name}: missing 'Op Loaded' line")
    elif not module_found:
        # The specific problem was already reported next to the Op Loaded line.
        if not any("not followed by a module name" in item for item in problems):
            problems.append(
                f"{display_name}: 'Op Loaded' has no module name line")

    if valid_blocks == 0 and not block_seen:
        problems.append(
            f"{display_name}: needs at least one 'Op Patch' + 'Pattern' block "
            "with two 40-hex-character lines (GUID + flag pairs)")
    if not has_end:
        problems.append(f"{display_name}: missing 'Op End' line")
    return problems


def entry_criteria(entry):
    mtm = clean_str(entry.get("mtm")).lower()
    family = clean_str(entry.get("family")).lower()
    literals = set()
    if mtm:
        literals.add(("mtm", mtm))
    if family:
        literals.add(("family", family))
    return literals


def criteria_overlap(a, b):
    """True when some machine (product_name, product_family) matches both.

    An entry matches when product_name == mtm OR product_family == family,
    so cross-pairings (one entry's mtm with the other's family) are
    compatible as well.
    """
    lits_a = entry_criteria(a)
    lits_b = entry_criteria(b)
    if not lits_a or not lits_b:
        return False
    for kind_a, value_a in lits_a:
        for kind_b, value_b in lits_b:
            if kind_a == kind_b:
                if value_a == value_b:
                    return True
            else:
                return True
    return False


def entry_versions(entry):
    versions = set()
    verified = entry.get("verified_bios")
    if isinstance(verified, list):
        for item in verified:
            if isinstance(item, str) and item.strip():
                versions.add(item.strip().upper())
    legacy = clean_str(entry.get("bios_version"))
    if legacy:
        versions.add(legacy.upper())
    return versions


def check_shadowing(entries, report):
    for pos, (index_a, entry_a) in enumerate(entries):
        for index_b, entry_b in entries[pos + 1:]:
            reasons = []
            prefix_a = clean_str(entry_a.get("bios_prefix")).upper()
            prefix_b = clean_str(entry_b.get("bios_prefix")).upper()
            crit_a = entry_criteria(entry_a)
            crit_b = entry_criteria(entry_b)

            if prefix_a and prefix_a == prefix_b and criteria_overlap(entry_a, entry_b):
                reasons.append(
                    f"same bios_prefix {prefix_a} and overlapping mtm/family rules")

            legacy_a = clean_str(entry_a.get("bios_version")).upper()
            legacy_b = clean_str(entry_b.get("bios_version")).upper()
            if legacy_a and legacy_a == legacy_b:
                reasons.append(f"same bios_version {legacy_a}")
            elif not crit_a and not crit_b:
                shared = entry_versions(entry_a) & entry_versions(entry_b)
                if shared:
                    reasons.append(
                        "both match BIOS version(s) " + ", ".join(sorted(shared)))

            if reasons:
                report.warning(
                    "shadowed entries — first match wins: devices"
                    f"[{index_a}] ({label(entry_a)}) and devices[{index_b}] "
                    f"({label(entry_b)}): {'; '.join(reasons)}")


def norm_device_name(value):
    value = re.sub(r"\(\s*type\s+", "(", value, flags=re.IGNORECASE)
    value = re.sub(r"\s+", " ", value)
    return value.strip().casefold()


def readme_supported_table(readme_path, report):
    if not readme_path.is_file():
        report.error(f"{README_REL}: file is missing")
        return None
    try:
        lines = readme_path.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        report.error(f"{README_REL}: cannot read file ({exc})")
        return None
    heading_re = re.compile(r"^##\s+Supported devices\s*$", re.IGNORECASE)
    heading_no = None
    for number, line in enumerate(lines):
        if heading_re.match(line.strip()):
            heading_no = number
            break
    if heading_no is None:
        report.error(
            f"{README_REL}: no '## Supported devices' section found")
        return None
    table_lines = []
    for line in lines[heading_no + 1:]:
        if re.match(r"^#{1,6}\s", line):
            break
        if line.strip().startswith("|"):
            table_lines.append(line)
    if not table_lines:
        report.error(
            f"{README_REL}: the 'Supported devices' section has no Markdown table")
        return None
    return "\n".join(table_lines)


def validate_repo(repo_root):
    report = Report()
    configs_dir = repo_root / CONFIGS_REL
    catalog_path = repo_root / CATALOG_REL
    readme_path = repo_root / README_REL

    entries = load_catalog(catalog_path, report)

    referenced_configs = set()
    for index, entry in entries:
        config = clean_str(entry.get("config"))
        if not config:
            continue
        referenced_configs.add(config)
        if any(sep in config for sep in ("/", "\\")) or config in (".", ".."):
            continue  # already reported as a malformed config name
        config_path = configs_dir / config
        if not config_path.is_file():
            report.error(
                f"{CATALOG_REL}: devices[{index}] ({label(entry)}): config "
                f"{config!r} does not exist in {CONFIGS_REL}/")

    # Duplicate config references.
    seen_configs = {}
    for index, entry in entries:
        config = clean_str(entry.get("config"))
        if not config:
            continue
        if config in seen_configs:
            report.error(
                f"{CATALOG_REL}: devices[{seen_configs[config]}] and "
                f"devices[{index}] both use config {config!r}")
        else:
            seen_configs[config] = index

    check_shadowing(entries, report)

    # Validate every config file (referenced or not; orphans get their own finding).
    config_files = {}
    if configs_dir.is_dir():
        for path in sorted(configs_dir.glob("*.cfg")):
            if path.is_file():
                config_files[path.name] = path
    for name in sorted(referenced_configs):
        if any(sep in name for sep in ("/", "\\")) or name in (".", ".."):
            continue
        path = configs_dir / name
        if path.is_file():
            config_files.setdefault(name, path)
    for name in sorted(config_files):
        for problem in validate_srep(config_files[name], f"{CONFIGS_REL}/{name}"):
            report.error(problem)

    # README consistency: table rows and orphan config files.
    table_text = readme_supported_table(readme_path, report)
    if table_text is not None:
        table_norm = norm_device_name(table_text)
        for index, entry in entries:
            device = clean_str(entry.get("device"))
            if not device:
                continue  # reported as missing required field
            if norm_device_name(device) not in table_norm:
                report.error(
                    f"{README_REL}: devices[{index}] ({label(entry)}): device "
                    f"{device!r} is not listed in the 'Supported devices' "
                    "table (add a table row for it)")

    for name in sorted(config_files):
        if name not in referenced_configs:
            report.error(
                f"{CONFIGS_REL}/{name}: config file exists but no entry in "
                f"{CATALOG_REL} references it (orphan config)")

    return report, len(entries), len(config_files)


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Validate configs/catalog.json, configs/*.cfg and README.md")
    parser.add_argument(
        "--repo-root",
        default=str(Path(__file__).resolve().parent.parent),
        help="repository root (default: parent of the script's directory)")
    args = parser.parse_args(argv)
    repo_root = Path(args.repo_root).resolve()

    report, entry_count, config_count = validate_repo(repo_root)
    for severity, message in report.findings:
        print(f"{severity}: {message}", file=sys.stderr if severity == "ERROR" else sys.stdout)
    if not report.clean:
        errors = sum(1 for severity, _ in report.findings if severity == "ERROR")
        warnings = len(report.findings) - errors
        print(
            f"FAILED: {errors} error(s), {warnings} warning(s) in "
            f"{CATALOG_REL}, {CONFIGS_REL}/ and {README_REL}",
            file=sys.stderr)
        return 1
    print(
        f"OK: {entry_count} catalog entr{'y' if entry_count == 1 else 'ies'}, "
        f"{config_count} config file(s), README table consistent")
    return 0


if __name__ == "__main__":
    sys.exit(main())
