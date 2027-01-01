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
by firmware, not SKU. Other models: see **Not supported yet?** under your OS.

## Linux

Requires: USB stick (1 GB+), `python3`, root.

### Setup

1. Plug in a USB stick — everything on it will be erased.
2. Run the installer:

   ```bash
   sudo scripts/install.sh
   ```

   It detects your machine, picks the matching config, stages SREP on the
   internal EFI partition, then formats the stick as the setup stick
   (it warns you first and asks for `yes`).
3. Reboot, press **F12**, select the USB. The setup runs itself: it
   registers the SREP driver, shows SUCCESS, counts down and exits.
4. Remove the stick. Press **F2** during startup — the Advanced tab is
   there on every boot.

### Not supported yet?

If no config exists for your machine, the installer tells you and exits.
To add support:

1. Download your model's BIOS update from Lenovo support.
2. Generate a config from it (needs `p7zip` and `uefitool` installed):

   ```bash
   python3 scripts/gen_config.py --bios <downloaded.exe> --device "Friendly Name"
   ```

3. Re-run the installer — your new config is picked up automatically:

   ```bash
   sudo scripts/install.sh
   ```

Boot the stick and check F2; if it works, open a PR with the new config
file and a row in the table above.

### Remove

1. Re-run the installer and choose **remove** at the prompt:

   ```bash
   sudo scripts/install.sh
   ```

2. Boot the setup stick, hold **ESC** at the "skip startup.nsh" prompt, then:

   ```
   bcfg driver rm 0
   bcfg driver dump
   ```

3. Reboot — stock setup restored.

### Diagnostics

`SREP.log` (patch results) and `SREP_setup.log` (setup result) are written
to the EFI partition or the stick. Collect them as plain UTF-8 text:

```bash
sudo scripts/collect_logs.sh --esp          # from the EFI partition
sudo scripts/collect_logs.sh /dev/sdX1      # from the stick
```

Attach them when you open an issue.

## Windows

Requires: USB stick formatted FAT32, administrator.

### Setup

1. Format the stick as FAT32 (Disk Management, or `format E: /FS:FAT32`).
2. Run the installer as admin:

   ```powershell
   .\scripts\install.ps1
   ```

   It detects your machine, picks the matching config, stages SREP on the
   internal EFI partition, then writes the two setup files onto the stick
   (it warns you first and asks for `yes`).
3. Reboot, press **F12**, select the USB. The setup runs itself: it
   registers the SREP driver, shows SUCCESS, counts down and exits.
4. Remove the stick. Press **F2** during startup — the Advanced tab is
   there on every boot.

### Not supported yet?

If no config exists for your machine, the installer tells you and exits.
To add support:

1. Download your model's BIOS update from Lenovo support.
2. Generate a config from it (needs 7-Zip and UEFIExtract on PATH):

   ```powershell
   python scripts/gen_config.py --bios <downloaded.exe> --device "Friendly Name"
   ```

3. Re-run the installer — your new config is picked up automatically:

   ```powershell
   .\scripts\install.ps1
   ```

Boot the stick and check F2; if it works, open a PR with the new config
file and a row in the table above.

### Remove

1. Re-run the installer and choose **remove** at the prompt.
2. Boot the setup stick, hold **ESC** at the "skip startup.nsh" prompt, then:

   ```
   bcfg driver rm 0
   bcfg driver dump
   ```

3. Reboot — stock setup restored.

### Diagnostics

`SREP.log` (patch results) and `SREP_setup.log` (setup result) are written
to the EFI partition or the stick. Collect them as plain UTF-8 text:

```powershell
.\scripts\collect_logs.ps1 -Esp             # from the EFI partition
.\scripts\collect_logs.ps1 -UsbDrive E      # from the stick
```

Attach them when you open an issue.

## How it works

- SREP 0.1.4c is registered once as a DXE driver on the EFI partition
  (the setup stick's `startup.nsh` runs `bcfg driver add` for you).
- Every boot it flips the `isShown` flag of three form sets in
  `H2OFormBrowserDxe`'s in-memory visibility table: Advanced,
  Power/Thermal, Main.
- Why not a one-shot USB boot? This firmware's F12 menu lists only
  devices — no setup entry — so a session patch can never be verified
  before it dies with the reboot. The persistent driver is the only
  working flow (this also explains the second symptom in issue #1).

## Development

- `sudo scripts/install.sh --check` (Linux) / `.\scripts\install.ps1 -Check`
  (Windows) — prints the detected machine and the config it matches,
  writes nothing.
- `sudo scripts/test_nsh.sh` — boots `payload/startup.nsh` under
  QEMU + OVMF and asserts both branches (needs `qemu-system-x86_64`,
  `edk2-ovmf`).
- CI: lint on every push; the QEMU harness only when `startup.nsh`, the
  Shell binary or the harness itself change.
- `documentation/loq_83sc.json` lists every setting in the Advanced and
  Power menus (regenerate: `python3 scripts/gen_config.py --doc <file>`).

## Credits

- SREP (SmokelessRuntimeEFIPatcher) by James (SmokelessCPU) — mirror:
  https://github.com/hboyd2003/SmokelessRuntimeEFIPatcher
- UEFI Shell — TianoCore / EDK2
- Firmware-mismatch case study: https://github.com/Punch-Pain/loq-bios-unlock/issues/1

See `THIRD_PARTY_NOTICES.md` for attribution and licensing.

---

Verified on LOQ 15IRX11 83SC · SECN22WW / SECN26WW · SREP 0.1.4c
