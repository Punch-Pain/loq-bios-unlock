@echo -off
cls
echo ============================================================
echo   SREP BIOS Unlock - one-time setup
echo ============================================================
echo.
echo  This registers the SREP driver on this computer's EFI
echo  partition so the hidden Advanced BIOS tab shows on
echo  every boot. It runs automatically - do not type anything.
echo.
echo  Scanning for the SREP installation...
map -r
set -v ADDED FALSE
for %a in (fs0: fs1: fs2: fs3: fs4: fs5: fs6: fs7: fs8: fs9:)
  if exist %a:\EFI\SREP\BOOTX64.efi then
    echo  Found SREP on %a - registering the driver...
    bcfg driver add 0 %a:\EFI\SREP\BOOTX64.efi "SREP-Patch"
    set -v ADDED TRUE
  endif
endfor
if %ADDED% == TRUE then
  date > SREP_setup.log
  bcfg driver dump >> SREP_setup.log
  echo.
  echo  SUCCESS - the SREP driver is registered.
  echo  A log was saved on this USB stick: SREP_setup.log
  echo.
  echo  Next steps:
  echo    1. Remove this USB stick now.
  echo    2. The computer restarts normally when this screen closes.
  echo    3. Press F2 during startup - the Advanced tab should
  echo       now be visible on every boot.
else
  date > SREP_setup.log
  echo  FAILED - SREP was not found on any EFI partition. Run the install_esp script first. >> SREP_setup.log
  echo.
  echo  FAILED - SREP is not installed on this computer's EFI
  echo  partition yet. Run the install_esp script from Linux or
  echo  Windows first, then boot this stick again.
  echo.
  echo  Details were saved on this USB stick: SREP_setup.log
  echo  Attach that file if you open a GitHub issue.
endif
echo.
echo  Exiting in 60 seconds...
stall 30000000
echo  ... 30 seconds
stall 20000000
echo  ... 10 seconds
stall 10000000
exit
