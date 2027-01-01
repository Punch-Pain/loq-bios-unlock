# Security

This tool stages an unsigned third-party UEFI driver (SREP) and registers it
as a DXE driver on the EFI partition. Anything that changes that trust model
is in scope: unexpected binaries, modified payloads, the installers touching
anything outside the EFI partition and the USB stick, or the autorun doing
more than `bcfg driver add`.

## Reporting

Open a private security advisory: Security tab, "Report a vulnerability".
If you cannot, open an issue titled `security: <what>`. Do not attach BIOS
dumps or anything you would not post publicly.

## Stance

No binaries are shipped beyond the two payload files:

- `payload/EFI/Boot/BOOTX64.efi` — SHA-256 `53375d86baaab12e4d472f89e848d9958a2492b66019158e878392fe42f7dcd6`
- `payload/EFI/Boot/BOOTX64_SHELL.efi` — SHA-256 `4ea080ddd576117cd04f5c02d16712ea5d9249c0752214d8e4055e460d7b11e0`

Their origin and licence are in `THIRD_PARTY_NOTICES.md`.
