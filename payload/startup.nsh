@echo -off
cls
echo ============================================================
echo   SREP BIOS Unlock, one time setup
echo ============================================================
echo  This registers the SREP driver on this computer's EFI
echo  partition so the hidden Advanced BIOS tab shows on
echo  every boot. It runs automatically, do not type anything.
echo  Scanning for the SREP installation...
set -v ADDED FALSE
if exist fs0:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs0, registering the driver...
  bcfg driver add 0 fs0:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs0:\SREP_setup.log
  bcfg driver dump >> fs0:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs1:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs1, registering the driver...
  bcfg driver add 0 fs1:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs1:\SREP_setup.log
  bcfg driver dump >> fs1:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs2:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs2, registering the driver...
  bcfg driver add 0 fs2:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs2:\SREP_setup.log
  bcfg driver dump >> fs2:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs3:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs3, registering the driver...
  bcfg driver add 0 fs3:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs3:\SREP_setup.log
  bcfg driver dump >> fs3:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs4:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs4, registering the driver...
  bcfg driver add 0 fs4:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs4:\SREP_setup.log
  bcfg driver dump >> fs4:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs5:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs5, registering the driver...
  bcfg driver add 0 fs5:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs5:\SREP_setup.log
  bcfg driver dump >> fs5:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs6:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs6, registering the driver...
  bcfg driver add 0 fs6:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs6:\SREP_setup.log
  bcfg driver dump >> fs6:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs7:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs7, registering the driver...
  bcfg driver add 0 fs7:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs7:\SREP_setup.log
  bcfg driver dump >> fs7:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs8:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs8, registering the driver...
  bcfg driver add 0 fs8:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs8:\SREP_setup.log
  bcfg driver dump >> fs8:\SREP_setup.log
  set -v ADDED TRUE
endif
if exist fs9:\EFI\SREP\BOOTX64.efi then
  echo  Found SREP on fs9, registering the driver...
  bcfg driver add 0 fs9:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  date > fs9:\SREP_setup.log
  bcfg driver dump >> fs9:\SREP_setup.log
  set -v ADDED TRUE
endif
if %ADDED% == TRUE then
  echo  SUCCESS, the SREP driver is registered.
  echo  A log was saved on this computer: SREP_setup.log
  echo  The patch takes effect on the next boot. If the Advanced tab
  echo  does not appear after that reboot, run the collect_logs script
  echo  and open an issue.
  echo  Next steps:
  echo    1. Remove this USB stick now.
  echo    2. The computer restarts normally when this screen closes.
  echo    3. Press F2 during startup, the Advanced tab should
  echo       now be visible on every boot.
else
  echo  FAILED, SREP is not installed on this computer's EFI
  echo  partition yet. Run the install script from Linux or
  echo  Windows first, then boot this stick again.
  if exist fs0:\startup.nsh then
    date > fs0:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs0:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs1:\startup.nsh then
    date > fs1:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs1:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs2:\startup.nsh then
    date > fs2:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs2:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs3:\startup.nsh then
    date > fs3:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs3:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs4:\startup.nsh then
    date > fs4:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs4:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs5:\startup.nsh then
    date > fs5:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs5:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs6:\startup.nsh then
    date > fs6:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs6:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs7:\startup.nsh then
    date > fs7:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs7:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs8:\startup.nsh then
    date > fs8:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs8:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
  if exist fs9:\startup.nsh then
    date > fs9:\SREP_setup.log
    echo  FAILED, SREP was not found on any EFI partition. Run the install script first. >> fs9:\SREP_setup.log
    echo  Details were saved on this USB stick: SREP_setup.log
  endif
endif
echo  Exiting in 60 seconds...
stall 30000000
echo  ... 30 seconds
stall 20000000
echo  ... 10 seconds
stall 10000000
exit
