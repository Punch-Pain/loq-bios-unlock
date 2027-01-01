<img width="1280" height="640" alt="Group" src="https://github.com/user-attachments/assets/b3bdb94c-0744-4ba9-a533-f388b426d356" />

<div align=center>

![GitHub last commit](https://img.shields.io/github/last-commit/Punch-Pain/loq-bios-unlock?style=for-the-badge&labelColor=d3d3d3&color=5e0000)
![GitHub Repo stars](https://img.shields.io/github/stars/Punch-Pain/loq-bios-unlock?style=for-the-badge&labelColor=d3d3d3&color=5e0000)
![GitHub repo size](https://img.shields.io/github/repo-size/Punch-Pain/loq-bios-unlock?style=for-the-badge&labelColor=d3d3d3&color=5e0000)

</div>

# Lenovo BIOS Unlock 

Shows the hidden **Advanced** and **Power/Thermal** tabs in the F2 BIOS setup.

## Supported devices

| Device | BIOS | Config |
|---|---|---|
| Lenovo LOQ Essential 15IRX11 (type 83SC) | SECN22WW, SECN26WW | `configs/lenovo_loq_15irx11_83sc.cfg` |

One BIOS image covers every 83SC SKU (i5 or i7, any GPU); support is keyed
by firmware, not by SKU. Other models: see **Add support for another model**.

> [!CAUTION]
> This modifies what runs at every boot. A config that does not match your
> firmware can leave the machine unbootable, with no guaranteed recovery.
> Check your model and BIOS version against the table above before
> running anything. RUN AT YOUR OWN RISK!

Nothing is flashed — the patch is a UEFI driver you can remove again (see How to Remove).

**If something goes wrong:** boot the setup stick, hold `ESC` at the `skip startup.nsh` prompt, and run `bcfg driver rm 0` until `bcfg driver dump` is clean. Or re-run the installer and choose remove. Both paths are under [How to Remove](#how-to-remove).

## How to Install

The installer detects the machine, stages SREP on the EFI partition, and prepares the USB stick. The rest happens during boot.

### Linux

Needs root, `python3`, and a USB stick of 64 MiB or more (1 GB is fine).
Secure Boot must be disabled in the BIOS — the patcher is an unsigned driver
and will not load otherwise.

> [!WARNING]
> `install.sh` **formats the USB stick** as the setup stick, after a warning and a `yes` answer. Copy anything you want to keep off the stick first.

1. Insert the USB stick, and unmount or eject its partitions first; a mounted stick is refused.
2. Run `sudo scripts/install.sh`. If the EFI partition is not auto-detected, pass it: `--esp /dev/nvme0n1p1`.
3. Check that the device, model and size shown in the warning match your stick, then type `yes`.
4. Reboot and press `F12`; select the USB stick.
5. The setup runs itself: the driver is registered, `SUCCESS` appears, a countdown ends, and the setup exits.
6. Remove the stick, boot normally, press `F2`: **Advanced** is shown on every boot.

### Windows

Needs an administrator PowerShell and a USB stick already formatted FAT32.
Secure Boot must be disabled in the BIOS — the patcher is an unsigned driver
and will not load otherwise.

> [!NOTE]
> `install.ps1` copies the two setup files to the stick. It leaves the FAT32 formatting alone, but `EFI\Boot\BOOTX64.efi` and `startup.nsh` already on the stick are overwritten.

1. Format the stick as FAT32. In File Explorer: right-click the stick, Format, FAT32 — for sticks up to 32 GB. Larger sticks are refused by Windows; use Rufus, or `diskpart` with `format fs=fat32 quick`.
2. Run `powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1`; the default execution policy blocks the script. If the EFI partition is not auto-detected, add `-EspDrive T` with a free drive letter.
3. Answer the warning. The installer stages the driver on the EFI partition and copies the setup files to the stick.
4. Reboot and press `F12`; select the USB stick.
5. Wait for `SUCCESS` and the countdown, then remove the stick.
6. Press `F2` at startup: **Advanced** is shown on every boot.

> [!NOTE]
> The `F12` selection is one-time: leaving the stick inserted does not boot it again on the next restart. Remove the stick when `SUCCESS` appears. Booting the setup stick a second time just registers the driver again, giving a duplicate entry; that is harmless, and removal removes the entries one at a time.

If SREP is already staged on the EFI partition, both installers offer keep, reinstall or remove instead of overwriting it.

<details>
<summary>How the patch works</summary>

SREP 0.1.4c is registered once as a DXE driver on the EFI partition. On every boot it patches `H2OFormBrowserDxe` in memory, flipping the hidden flags of the Advanced, Power/Thermal and Main form sets. Nothing is flashed and the patch itself writes no NVRAM, but registering the driver adds a UEFI driver entry — which is why removal needs `bcfg driver rm`.
</details>

## How to Remove

Removing the driver brings the stock setup back.

### Linux

1. Run `sudo scripts/install.sh` again and choose **remove**. The SREP files are deleted from the EFI partition.
2. Boot the setup stick and hold `ESC` at the `skip startup.nsh` prompt.
3. Repeat `bcfg driver rm 0` until `bcfg driver dump` no longer lists `SREP-Patch`; duplicates are removed one at a time.
4. Reboot: stock setup restored.

### Windows

1. Run `powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1` again and choose **remove**.
2. Boot the setup stick and hold `ESC` at the `skip startup.nsh` prompt.
3. Repeat `bcfg driver rm 0` until `bcfg driver dump` no longer lists `SREP-Patch`; duplicates are removed one at a time.
4. Reboot: stock setup restored.

## Diagnostics

Two UTF-16 logs are written to the EFI partition or the stick: `SREP.log` (patch results) and `SREP_setup.log` (setup result). Collect readable UTF-8 copies to attach to an issue. On Windows, `-Esp` needs an administrator PowerShell.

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

1. Download that model's BIOS update from https://pcsupport.lenovo.com — the
   version matching the firmware actually installed on the machine.
2. Generate the config:

   ```sh
   python3 scripts/gen_config.py --bios <downloaded.exe> --device "Friendly Name"
   ```

   On Windows: `py -3 scripts\gen_config.py --bios <downloaded.exe> --device "Friendly Name"`.

   It extracts the firmware, identifies the BIOS, and derives the patch patterns
   automatically. It writes a new config in `configs/` plus a `configs/catalog.json`
   entry, and prints a clear `RESULT:` line saying whether the firmware is
   supported.
3. Re-run the installer.

If it works, open a pull request with the config file, the `configs/catalog.json` entry and a table row.

### Linux

The generator needs `p7zip` and `uefitool` — if either is missing, it says exactly how to install it.

### Windows

The generator needs 7-Zip and `UEFIExtract` on `PATH`.

## Development

- `scripts/install.sh --check` (Linux) / `.\scripts\install.ps1 -Check`
  (Windows) — prints the detected machine and matched config, writes nothing.
- `sudo scripts/test_nsh.sh` — boots the autorun under QEMU and OVMF and
  checks both outcomes; needs `qemu-system-x86_64` and `edk2-ovmf`. On
  non-Arch distros pass `--ovmf-code /path/to/OVMF_CODE_4M.fd` — OVMF
  lives elsewhere there.
- Every Advanced and Power setting is listed in `documentation/loq_83sc.json`.

## Credits

SREP (SmokelessRuntimeEFIPatcher) by James (SmokelessCPU), mirror: https://github.com/hboyd2003/SmokelessRuntimeEFIPatcher. UEFI Shell from TianoCore/EDK2. Full attribution in `THIRD_PARTY_NOTICES.md`.

GPL-3.0, no warranty. The third-party payload is not covered.
