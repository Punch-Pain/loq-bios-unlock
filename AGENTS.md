# AGENTS.md

Small repo — read `README.md` first. This file is for AI coding agents
working in the tree.

## Validate before any commit

- shell: `bash -n scripts/*.sh && shellcheck --severity=error scripts/*.sh`
- python: `python3 -m py_compile scripts/gen_config.py scripts/ifr.py`
- powershell: parse `scripts/*.ps1` with pwsh
  (`[System.Management.Automation.Language.Parser]::ParseFile` with
  pre-declared `[ref]` variables — newer pwsh rejects undeclared `[ref]`)
- detection: `sudo scripts/install.sh --check` — zero writes, prints the
  matched config
- autorun: `sudo scripts/test_nsh.sh` — boots `payload/startup.nsh` under
  QEMU/OVMF and asserts both branches. NEVER ship a `startup.nsh` change
  without a passing run; the nsh dialect's traps are documented in that
  script's header.
- firmware: `python3 scripts/gen_config.py --bios secn26ww` — uses the
  gitignored `binaryblobs/` cache; must print
  `matches configs/lenovo_loq_15irx11_83sc.cfg` and write nothing.

## Things that will bite you

- `payload/startup.nsh` must use literal `fsX:` paths only: `if exist` and
  redirect targets never expand variables (loop or env); `for` sets take no
  parentheses; `echo` has no blank-line form and treats dash-prefixed
  tokens as flags. All of this is harness-enforced — see
  `scripts/test_nsh.sh`.
- `configs/catalog.json`: entries with `mtm`/`family` match on
  `bios_prefix` + (`mtm` OR `family`); entries without match on exact
  `bios_version`. `gen_config.py` writes new entries and refuses to
  overwrite a differing verified config (writes `<device>_new.cfg`
  instead). Never hand-edit the verified config.
- Keep Linux/Windows parity: every user-facing step in `install.sh` has a
  counterpart in `install.ps1` (and `collect_logs` likewise).
- No binaries in the repo. `binaryblobs/` and `logs/` are gitignored caches.
- CI: lint on every push; the QEMU harness only on `startup.nsh`, the
  shell binary, or the harness itself.
- PR titles follow `CONTRIBUTING.md` (`device:`, `fix:`, `docs:` prefixes).
