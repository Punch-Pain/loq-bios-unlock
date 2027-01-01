# Lenovo LOQ BIOS unlock

Shows the hidden **Advanced** and **Power/Thermal** tabs in the F2 BIOS setup.

## Supported devices

| Device | BIOS | Config |
|---|---|---|
| Lenovo LOQ Essential 15IRX11 (type 83SC) | SECN22WW, SECN26WW | `configs/lenovo_loq_15irx11_83sc.cfg` |

One BIOS image covers every 83SC SKU (i5 or i7, any GPU); support is keyed
by firmware, not by SKU. Other models: see **Add support for another model**.

> [!WARNING]
> This changes what runs at every boot. It is verified only on the machine
> and BIOS versions listed above; running it on other firmware has no
> guaranteed recovery. GPL-3.0, no warranty — and the third-party payload
> is not covered by that license (`THIRD_PARTY_NOTICES.md`).

## Setup

The installer detects the machine, stages SREP on the EFI partition, and prepares the USB stick. The rest happens during boot.

### Linux

Needs root, `python3`, and a USB stick of 1 GB or more.

> [!WARNING]
> `install.sh` **formats the USB stick** as the setup stick, after a warning and a `yes` answer. Copy anything you want to keep off the stick first.

1. Insert the USB stick.
2. Run `sudo scripts/install.sh`.
3. Read the detected machine and matched config, then answer `yes` when asked about formatting.
4. Reboot and press `F12`; select the USB stick.
5. The setup runs itself: the driver is registered, `SUCCESS` appears, a countdown ends, and the setup exits.
6. Remove the stick, boot normally, press `F2`: **Advanced** is shown on every boot.

### Windows

Needs an administrator PowerShell and a USB stick already formatted FAT32.

> [!NOTE]
> `install.ps1` copies the two setup files to the stick. It leaves the FAT32 formatting alone; nothing is erased.

1. Insert the FAT32 stick.
2. Run `.\scripts\install.ps1`.
3. Answer the warning. The installer stages the driver on the EFI partition and copies the setup files to the stick.
4. Reboot and press `F12`; select the USB stick.
5. Wait for `SUCCESS` and the countdown, then remove the stick.
6. Press `F2` at startup: **Advanced** is shown on every boot.

<details>
<summary>How the patch works</summary>

SREP 0.1.4c is registered once as a DXE driver on the EFI partition. On every boot it patches `H2OFormBrowserDxe` in memory, flipping the hidden flags of the Advanced, Power/Thermal and Main form sets. Nothing is flashed and no NVRAM is written; deleting the driver restores the stock setup.
</details>

## Remove

Removing the driver brings the stock setup back.

### Linux

1. Run `sudo scripts/install.sh` again and choose **remove**. The SREP files are deleted from the EFI partition.
2. Boot the setup stick and hold `ESC` at the `skip startup.nsh` prompt.
3. Run `bcfg driver rm 0`, then `bcfg driver dump`. `SREP-Patch` must no longer be listed.
4. Reboot: stock setup restored.

### Windows

1. Run `.\scripts\install.ps1` again and choose **remove**.
2. Boot the setup stick and hold `ESC` at the `skip startup.nsh` prompt.
3. Run `bcfg driver rm 0`, then `bcfg driver dump`; `SREP-Patch` must be gone.
4. Reboot: stock setup restored.

## Diagnostics

Two UTF-16 logs are written to the EFI partition or the stick: `SREP.log` (patch results) and `SREP_setup.log` (setup result). Collect readable UTF-8 copies to attach to an issue.

### Linux

```sh
sudo scripts/collect_logs.sh --esp
sudo scripts/collect_logs.sh /dev/sdX1   # the USB stick
```

### Windows

```powershell
.\scripts\collect_logs.ps1 -Esp
.\scripts\collect_logs.ps1 -UsbDrive E
```

## Add support for another model

No config yet? The installer prints the machine's details and exits.

1. Download that model's BIOS update from Lenovo support.
2. Generate the config:

   ```sh
   python3 scripts/gen_config.py --bios <downloaded.exe> --device "Friendly Name"
   ```

   It extracts the firmware, identifies the BIOS, and derives the patch patterns automatically.
3. Re-run the installer.

If it works, open a pull request with the new config and a table row.

### Linux

The generator needs `p7zip` and `uefitool`.

### Windows

The generator needs 7-Zip and `UEFIExtract` on `PATH`.

## Development

- `sudo scripts/install.sh --check` (Linux) / `.\scripts\install.ps1 -Check`
  (Windows) — prints the detected machine and matched config, writes nothing.
- `sudo scripts/test_nsh.sh` — boots the autorun under QEMU and OVMF and
  checks both outcomes; needs `qemu-system-x86_64` and `edk2-ovmf`.
- Every Advanced and Power setting is listed in `documentation/loq_83sc.json`.

## Credits

SREP (SmokelessRuntimeEFIPatcher) by James (SmokelessCPU), mirror: https://github.com/hboyd2003/SmokelessRuntimeEFIPatcher. UEFI Shell from TianoCore/EDK2. Full attribution in `THIRD_PARTY_NOTICES.md`.

GPL-3.0, no warranty. The third-party payload is not covered.

---

Verified on LOQ 15IRX11 83SC · SECN22WW / SECN26WW · SREP 0.1.4c
