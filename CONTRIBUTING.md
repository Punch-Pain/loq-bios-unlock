# Contributing

## Adding support for a device

1. Download the BIOS update matching the firmware installed on the machine
   from Lenovo support: https://pcsupport.lenovo.com
2. Generate the config:

   ```
   python3 scripts/gen_config.py --bios <downloaded.exe> --device "Friendly Name"
   ```

   Needs `p7zip` and `uefitool` — the script says how to install them if
   either is missing.
3. Check the match: `sudo scripts/install.sh --check` (Linux) or
   `.\scripts\install.ps1 -Check` (Windows).
4. Test on the real machine: run the installer, boot the stick, confirm the
   Advanced tab appears in F2.
5. Open a PR with three things:
   - `configs/<device>.cfg` — the generated config
   - the `configs/catalog.json` entry — also generated
   - a row in the Supported devices table in the README

PR title: `device: <model> (<BIOS version>)` — e.g. `device: LOQ 15IRX9 (KFCN29WW)`

## Bug fixes

Reproduce first:

- autorun problems → `sudo scripts/test_nsh.sh` (boots the autorun under
  QEMU/OVMF, no hardware needed)
- detection problems → `sudo scripts/install.sh --check`
- firmware problems → `python3 scripts/gen_config.py --bios <file>`

Then fix and run the checks your change touches:

- shell: `bash -n scripts/*.sh && shellcheck --severity=error scripts/*.sh`
- python: `python3 -m py_compile scripts/gen_config.py scripts/ifr.py`
- powershell: parse `scripts/*.ps1`

CI runs lint on every push; the QEMU harness runs when the autorun or the
shell binary changes.

PR title: `fix: <area>: <what>` — e.g. `fix: install.sh: ESP fallback picks USB sticks`

## Rules

- One thing per PR: a device, a fix, or a doc change — never mixed.
- No binaries in the repo. Firmware and third-party tools are downloaded on
  demand by the scripts.
- Error messages are plain language: what failed and how to fix it.
- Linux and Windows stay in parity — every user-facing step exists in both.
- Keep the repo minimal. Nineteen files is a feature, not an accident.

## Reporting a bug

Open an issue with:

- the installer's machine detection (`install.sh --check` output)
- `SREP.log` and `SREP_setup.log`, collected with the `collect_logs` scripts
- what you expected and what happened
