# Lenovo LOQ Essential 15IRX11 — Advanced BIOS Unlock

Unlocks the hidden Advanced and Power/Thermal form sets in the stock F2 BIOS
setup by patching `H2OFormBrowserDxe` in memory with SREP. Nothing is flashed.

> [!WARNING]
> Patching firmware-related code carries risk. This is verified only on the
> Lenovo LOQ Essential 15IRX11 (machine type 83SC) with BIOS SECN22WW or
> SECN26WW. It is not tested on any other model or firmware build. This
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

## Supported firmware

| BIOS | Status | Notes |
|---|---|---|
| SECN22WW | Verified | |
| SECN26WW | Verified | `H2OFormBrowserDxe` is byte-identical to SECN22WW, so one `SREP_Config.cfg` covers both |
| anything else | Not verified | run `scripts/gen_config.py` |

`scripts/gen_config.py` downloads a BIOS (default: pinned SECN26WW from
`https://download.lenovo.com/consumer/mobiles/secn26ww.exe`, SHA-256
`7d0991746cb4f9a51c4f5035c754c1404f397a916fdffce381393cd81924e3ef`), extracts
`H2OFormBrowserDxe`, and checks the three patterns:

```
python3 scripts/gen_config.py              # downloads the pinned SECN26WW
python3 scripts/gen_config.py --bios /path/to/secnXXww.exe
```

Exit code 0 means all three patterns match and are patchable. Exit code 1
means the firmware is unsupported. Exit code 2 means a tool/environment
error (missing `7z`/`uefiextract`, download failure).

## Requirements

- Lenovo LOQ Essential 15IRX11, machine type 83SC.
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
