# Lenovo LOQ — Advanced BIOS Unlock

Unlocks the hidden **Advanced** and **Power/Thermal** tabs in the F2 BIOS
setup. SREP patches `H2OFormBrowserDxe` in memory on every boot — nothing
is flashed, no NVRAM is written.

> [!WARNING]
> Verified only on the devices listed below. GPL-3.0, no warranty; the
> third-party payload is not covered by that license (`THIRD_PARTY_NOTICES.md`).
> You are responsible for what you run.

## Supported devices

| Device | BIOS | Config |
|---|---|---|
| LOQ Essential 15IRX11 (machine type 83SC) | SECN22WW / SECN26WW | `configs/lenovo_loq_15irx11_83sc.cfg` |

One BIOS image ships for all 83SC SKUs (i5/i7, any GPU) — the config is keyed
by firmware, not SKU. Other models: see **Not supported yet?**

## Setup

Requires: USB stick (1 GB+), `python3`, root (Linux) / admin (Windows).

```bash
sudo scripts/install.sh
```
```powershell
.\scripts\install.ps1
```

The installer detects your machine, picks the matching config from
`configs/catalog.json`, stages SREP on the internal ESP, then builds the
setup stick — warning first that the stick will be **completely formatted**
(`yes`/`y` to proceed; the Windows script instead replaces the files on a
stick you've pre-formatted FAT32).

Then:

1. Reboot → **F12** → select the USB. The setup runs itself: registers the
   SREP driver, shows SUCCESS, counts down, exits.
2. Remove the stick. **F2** during startup — Advanced is there on every boot.

`--check` / `-Check` prints what would be detected and matched, writing nothing.

## Not supported yet?

The installer exits with your machine's details and these steps:

```bash
# 1. download your model's BIOS update from Lenovo support, then:
python3 scripts/gen_config.py --bios <downloaded.exe> --device "Friendly Name"
sudo scripts/install.sh        # 2. re-run — your new config is used automatically
```

`gen_config.py` extracts the firmware, identifies the BIOS version, and
derives the patch patterns from the IFR form-set titles (Advanced / Power /
Main) — no manual pattern hunting; works for any Insyde H2O BIOS. New configs
land in `configs/` with a catalog entry — PR them together with a row in the
table above. Downloads and extraction are cached in gitignored `binaryblobs/`.
(`gen_config.py` needs `7z` and `uefiextract` on PATH.)

## Remove

1. Re-run the installer → choose **remove** at the prompt
   (deletes `EFI\SREP\` and `SREP_Config.cfg` from the ESP).
2. Boot the setup stick, hold **ESC** at the "skip startup.nsh" prompt, then:

   ```
   bcfg driver rm 0
   bcfg driver dump
   ```

Reboot — stock setup restored (the patch is memory-only).

## How it works

- SREP 0.1.4c is registered once as a DXE driver on the ESP (the setup
  stick's `startup.nsh` runs `bcfg driver add` for you).
- Every boot it flips the `isShown` flag of three form sets in
  `H2OFormBrowserDxe`'s in-memory visibility table: Advanced, Power/Thermal, Main.
- Why not a one-shot USB boot? This firmware's F12 menu lists only devices —
  no setup entry — so a session patch can never be verified before it dies
  with the reboot. The persistent driver is the only working flow (this also
  explains the second symptom in issue #1).

## Diagnostics

`SREP.log` (patch results) and `SREP_setup.log` (setup result) land on the ESP
or stick root as UTF-16; collect them as UTF-8 into gitignored `logs/`:

```bash
sudo scripts/collect_logs.sh --esp          # or /dev/sdX1
```
```powershell
.\scripts\collect_logs.ps1 -Esp             # or -UsbDrive E
```

Attach them to issues. `documentation/loq_83sc.json` lists every setting in
the Advanced and Power menus (regenerate: `gen_config.py --doc`).

## Development

- `sudo scripts/install.sh --check` — zero-write machine/config diagnostic.
- `sudo scripts/test_nsh.sh` — boots `payload/startup.nsh` under QEMU + OVMF
  and asserts both branches (needs `qemu-system-x86_64`, `edk2-ovmf`).
- CI: lint on every push; the QEMU harness only when `startup.nsh`, the
  Shell binary or the harness itself change.

## Credits

- SREP (SmokelessRuntimeEFIPatcher) by James (SmokelessCPU) — mirror:
  https://github.com/hboyd2003/SmokelessRuntimeEFIPatcher
- UEFI Shell — TianoCore / EDK2
- Firmware-mismatch case study: https://github.com/Punch-Pain/loq-bios-unlock/issues/1

See `THIRD_PARTY_NOTICES.md` for attribution and licensing.

---

Verified on LOQ 15IRX11 83SC · SECN22WW / SECN26WW · SREP 0.1.4c
