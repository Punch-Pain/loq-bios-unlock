# Lenovo LOQ Essential 15IRX11 — Advanced BIOS Unlock

Unlocks the hidden Advanced and Power/Thermal form sets in the stock F2 BIOS
setup by patching `H2OFormBrowserDxe` in memory with SREP. Nothing is flashed.

> [!WARNING]
> Patching firmware-related code carries risk. This is verified only on the
> devices and BIOS versions listed under **Supported devices** below. It is
> not tested on any other hardware or firmware build. This
> repository is licensed under GPL-3.0 with no warranty, and the third-party
> payload is not covered by that license (see `THIRD_PARTY_NOTICES.md`). You are
> responsible for any consequences of running it.

## How it works

- SREP (SmokelessRuntimeEFIPatcher 0.1.4c) is a UEFI application booted from the
  USB stick. It loads `H2OFormBrowserDxe` and applies `SREP_Config.cfg`.
- `SREP_Config.cfg` patches the form-set visibility table inside
  `H2OFormBrowserDxe` in memory, flipping the `isShown` flag from `00000000`
  (hidden) to `01000000` (shown) for three form sets:
  - Advanced — `C6D4769E-7F48-4D2A-98E9-87ADCCF35CCC`
  - Power/Thermal — `A6712873-925F-46C6-90B4-A40F86A0917B`
  - third form set — `C1E0B01A-607E-4B75-B8BB-0631ECFAACF2`
- The patch is in memory only: nothing is flashed and no NVRAM is written.
- While the patch is active, the F2 BIOS setup shows the Advanced and
  Power/Thermal tabs.
- The patch lasts for the current boot session. To make SREP run on every
  boot, register it as a DXE driver on the internal ESP (see Persistent
  install).

## Supported devices

| Device | BIOS | Status |
|---|---|---|
| Lenovo LOQ Essential 15IRX11 (machine type 83SC) | SECN22WW | Verified |
| Lenovo LOQ Essential 15IRX11 (83SC) | SECN26WW | Verified — `H2OFormBrowserDxe` is byte-identical to SECN22WW, so one `SREP_Config.cfg` covers both |
| Other LOQ models / machine types | any | Not verified — run `scripts/gen_config.py`; form-set GUIDs are discovered automatically from the SetupUtility IFR, so if the BIOS is an Insyde H2O layout the generated config should work. Add your device to this table via a PR or issue. |

`scripts/gen_config.py` downloads a BIOS (default: pinned SECN26WW from
`https://download.lenovo.com/consumer/mobiles/secn26ww.exe`, SHA-256
`7d0991746cb4f9a51c4f5035c754c1404f397a916fdffce381393cd81924e3ef`), extracts
`H2OFormBrowserDxe` and `SetupUtility`, parses the HII/IFR form definitions in
`SetupUtility` to resolve the GUIDs of the Power, Advanced and Main form sets,
and locates those GUIDs in the `H2OFormBrowserDxe` form-set visibility table.
The SREP patterns are generated from the GUIDs found, so the same command
covers future BIOS versions and other H2O-based LOQ models. The three GUIDs
baked into `payload/SREP_Config.cfg` are kept as a cross-check: the run prints
`discovery matches known patterns` on the verified builds, otherwise it notes
that new form-set GUIDs were discovered and still emits a config for them.

```
python3 scripts/gen_config.py              # downloads the pinned SECN26WW
python3 scripts/gen_config.py --bios /path/to/secnXXww.exe
python3 scripts/gen_config.py --emit SREP_Config.cfg
```

Exit code 0 means all three form sets were found and are patchable. Exit code
1 means the firmware is unsupported (a target form set is missing from the
IFR, or its GUID is absent from `H2OFormBrowserDxe`). Exit code 2 means a
tool/environment error (missing `7z`/`uefiextract`, download failure).

Downloads and extraction are cached in `binaryblobs/` (gitignored), so
repeated runs and maintenance of new BIOS versions reuse the same files.

## Documentation

`documentation/loq_83sc.json` lists every setting in the Advanced and
Power/Thermal menus: the form-set tree (titles, submenus, setting prompts)
parsed from the SECN26WW `SetupUtility` IFR, no varstore offsets. Regenerate
it for any BIOS with:

```
python3 scripts/gen_config.py --doc documentation/loq_83sc.json
```

The underlying parser is `scripts/ifr.py`; `python3 scripts/ifr.py <dump_root>`
prints the form-set GUID → title table and `--json OUT` dumps a settings tree.

## Requirements

- USB stick, 1 GB or larger, FAT32.
- Linux with root/sudo, or Windows with administrator rights, for the scripts.
- `scripts/gen_config.py` additionally needs `7z` and `uefiextract` on PATH.

## Quick start (one-shot unlock)

1. Build the bootable USB:
   - Linux: `sudo scripts/make_usb.sh /dev/sdX`
   - Windows (admin): `.\scripts\make_usb.ps1 -Drive E:`

   The stick ends up with `EFI\Boot\BOOTX64.efi` (SREP), `EFI\Boot\BOOTX64_SHELL.efi`
   (UEFI Shell), `startup.nsh`, and `SREP_Config.cfg` at the root.
2. Plug the stick in, power on, spam F12 and select the USB drive. SREP runs,
   applies the patch, and returns to the boot menu. Boot Windows.
3. Reboot and spam F2 during POST. The Advanced and Power/Thermal tabs are
   visible.

This is not persistent: reboot without the USB and the tabs are gone.

## Persistent install

1. Copy SREP into the internal ESP:
   - Linux: `sudo scripts/install_esp.sh /boot/efi`
   - Windows (admin): `.\scripts\install_esp.ps1`

   This places `\EFI\SREP\BOOTX64.efi`, `\EFI\SREP\SREP_Config.cfg` and
   `\SREP_Config.cfg` on the ESP.
2. Boot the USB stick once into the UEFI Shell (F12, select USB).
   `startup.nsh` auto-runs and registers SREP as a driver.
3. If automatic registration did not run, do it manually in the UEFI Shell:

   ```
   map -r
   ```

   Find the `fsX:` that maps to the internal ESP (the one containing
   `\EFI\SREP\`), then:

   ```
   bcfg driver add 0 fsX:\EFI\SREP\BOOTX64.efi "SREP-Patch"
   bcfg driver dump
   ```

   `bcfg driver dump` must list `SREP-Patch`. Then `exit`, remove the USB and
   reboot. SREP now runs from the internal ESP on every boot.

## Recovery / undo

- One-shot: remove the USB. A reboot without it leaves the patch unapplied.
- Persistent: boot the USB UEFI Shell and run `bcfg driver rm 0`, or delete
  `\EFI\SREP\` (and `\SREP_Config.cfg`) from the ESP.
- F2 → Load Setup Defaults does not remove the driver entry; use `bcfg`.
- Because the patch is memory-only, removing the USB/driver and rebooting
  restores the stock setup.

## Unsupported firmware / troubleshooting

- If `gen_config.py` reports missing patterns, the firmware does not match this
  configuration. This includes the cause of issue #1: the same model name with
  a different firmware build produced 0 matches. Open an issue and attach the
  full `gen_config.py` output.
- No Advanced tab after the USB boot: confirm the USB actually booted as a UEFI
  device and that `SREP_Config.cfg` sits at the USB root.
- After persistent install: boot the UEFI Shell and check `bcfg driver dump`
  for the `SREP-Patch` entry.

## Credits

- SREP (SmokelessRuntimeEFIPatcher) by James (SmokelessCPU) — original repository
  unmaintained; mirror: https://github.com/hboyd2003/SmokelessRuntimeEFIPatcher
- UEFI Shell from TianoCore / EDK2.
- Original `loq-bios-unlock` repository history, from which this v2 was minimized.
- Diagnostic case study for a mismatched firmware build:
  https://github.com/Punch-Pain/loq-bios-unlock/issues/1

See `THIRD_PARTY_NOTICES.md` for third-party attribution and licensing.

---

Verified on LOQ 15IRX11 83SC · SECN22WW / SECN26WW · SREP 0.1.4c
