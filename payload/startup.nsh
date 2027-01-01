@echo -off
map -r
for %a in (fs0: fs1: fs2: fs3: fs4: fs5: fs6: fs7: fs8: fs9:)
  if exist %a:\EFI\SREP\BOOTX64.efi then
    echo Found SREP on %a
    bcfg driver add 0 %a:\EFI\SREP\BOOTX64.efi "SREP-Patch"
  endif
endfor
bcfg driver dump
echo Done. Remove USB and reboot; check F2 for the Advanced tab.
