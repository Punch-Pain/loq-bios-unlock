# AGENTS.md

Small repo — read `README.md` first. This file is for AI coding agents
working in the tree.

## Test your work before any commit

- shell: `bash -n scripts/*.sh && shellcheck --severity=error scripts/*.sh`
- python: `python3 -m py_compile scripts/gen_config.py scripts/ifr.py`
- powershell: parse `scripts/*.ps1` with pwsh
  (`[System.Management.Automation.Language.Parser]::ParseFile` with
  pre-declared `[ref]` variables)
- detection: `sudo scripts/install.sh --check` — zero writes, prints the
  matched config
- autorun: `sudo scripts/test_nsh.sh` — boots `payload/startup.nsh` under
  QEMU/OVMF and asserts both branches. Never ship a `startup.nsh` change
  without a passing run.
- firmware: `python3 scripts/gen_config.py --bios secn26ww` — must print
  `matches configs/lenovo_loq_15irx11_83sc.cfg` and write nothing.

## General rules

- Follow the existing coding format of the file you are editing. Match
  style, naming and error-message conventions; do not reformat untouched
  code.
- Do not break other devices. Configs in `configs/` are per-device: run
  the checks above after any change to shared scripts (`install.sh`,
  `install.ps1`, `gen_config.py`, `catalog.json` handling) so the 83SC
  path keeps matching and the autorun keeps passing.
- `payload/startup.nsh` runs in a real UEFI Shell whose dialect differs
  from bash and cmd in both parsing and redirection — the rules are
  documented in `scripts/test_nsh.sh`'s header, and the harness enforces
  them.
- `configs/catalog.json`: entries with `mtm`/`family` match on
  `bios_prefix` + (`mtm` OR `family`); entries without match on exact
  `bios_version`. `gen_config.py` writes new entries; never hand-edit a
  verified config.
- Keep Linux/Windows parity: every user-facing step in `install.sh` has a
  counterpart in `install.ps1` (and `collect_logs` likewise).
- No binaries in the repo. `binaryblobs/` and `logs/` are gitignored
  caches.
- CI: lint on every push; the QEMU harness only on `startup.nsh`, the
  shell binary, or the harness itself.
- PR titles follow `CONTRIBUTING.md`.
