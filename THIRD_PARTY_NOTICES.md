# Third-Party Notices

This repository contains, in addition to original content (documentation,
scripts and the config in `configs/`), two third-party EFI binaries in `payload/`.

The GPL-3.0 `LICENSE` applies only to the original content of this project. It
does not re-license, and does not take precedence over, the licenses of the
third-party components below. Each component remains under its own terms.

---

## Software shipped in v2

### SmokelessRuntimeEFIPatcher (SREP)

- **Path:** `payload/EFI/Boot/BOOTX64.efi`
- **Source:** SmokelessRuntimeEFIPatcher by James (SmokelessCPU); the original
  repository is no longer maintained. Community mirrors exist, e.g.
  https://github.com/hboyd2003/SmokelessRuntimeEFIPatcher and
  https://github.com/barlowhaydnb/SmokelessRuntimeEFIPatcher
- **Version:** 0.1.4c
- **License:** none provided by the author. The project is distributed as
  freeware through its official threads and mirrors; no license text ships with
  the binary or its sources in any known mirror. It is redistributed here as
  received, solely so the unlock procedure stays reproducible. If you are the
  author and want it removed, open an issue and it will be removed promptly.

`configs/lenovo_loq_15irx11_83sc.cfg` (shipped as `SREP_Config.cfg` on the
USB/ESP) is an original configuration file written for this project, not part
of upstream SREP.

### UEFI Shell

- **Path:** `payload/EFI/Boot/BOOTX64_SHELL.efi`
- **Source:** TianoCore / edk2 UEFI Shell distribution (Shell v2.x binaries)
- **Copyright:** Intel Corporation and TianoCore contributors
- **License:** BSD 2-Clause Patent (the edk2 "BSD+Patent" license) —
  https://spdx.org/licenses/BSD-2-Clause-Patent.html

*Note:* the binary was obtained as part of a pre-built tool package rather than
directly from an edk2 release, so its exact upstream build is presumed rather
than documented. The edk2 license permits redistribution with attribution.

---

## Removed in v2

The following were present in the previous version of this repository and are
no longer shipped. They were dropped for copyright/size reasons and are now
fetched on demand by the scripts instead:

| Removed | Reason |
|---|---|
| Lenovo BIOS packages and extracted firmware (`*.exe`, `*.ROM`, extracted modules) | vendor firmware, not redistributable; `scripts/gen_config.py` downloads and extracts on demand |
| CHIPSEC | third-party bulk; not needed by any shipped script |
| UEFITool NE, UEFIExtract NE, IFRExtractor RS, Universal IFR Extractor, 7za binaries | third-party binaries; `gen_config.py` expects `7z` and `uefiextract` installed locally |
| UMAF (Smokeless UMAF) | not required for this unlock; third-party redistribution without a license |
| Prebuilt USB image / extra EFI payloads | replaced by `scripts/install.sh` / `install.ps1` (USB step) |

---


## Acknowledgements

Thanks to the authors and maintainers of SmokelessRuntimeEFIPatcher, the
edk2/UEFI Shell project, and the tools this project previously bundled. This
project builds on their work.
