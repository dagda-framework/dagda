# Stock Windows guest runs for #174

Verification only; not part of routine CI.

- Guest: Windows 11 Pro 10.0.26200, installed unattended by dockur/windows
  (QEMU/KVM) into a disposable container. No developer tools are installed.
- `install.bat` goes in the container's `/oem` folder. It runs once at first
  logon, then runs `windows_stock_guest.ps1` against `C:\OEM\art`, the unpacked
  `counter-windows` artifact. This was run 1.
- `rerun.bat` runs later passes (runs 3 and 4) in the same guest. It is copied
  from the `\\host.lan\Data` share and started from a console in the guest.
  Each run uses new folder names, so earlier results are kept.
- `windows_stock_guest.ps1 -Artifacts <unpacked counter-windows> -Out <dir>
  [-WorkName <name with a space>]` writes `summary.json`, `inventory.json`,
  `transcript.txt`, screenshots and module lists to `<dir>`. It exits 0 only
  if every check passed.
