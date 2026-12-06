@echo off
rem FirstLogon hook of a disposable stock Windows guest: run the Dagda stock-guest
rem test as the logged-on user, then copy results to the host share.
set PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe
"%PS%" -NoProfile -ExecutionPolicy Bypass -File C:\OEM\windows_stock_guest.ps1 -Artifacts C:\OEM\art -Out C:\OEM\results
echo %ERRORLEVEL% > C:\OEM\results\exitcode.txt
for /L %%i in (1,1,60) do (
  if exist \\host.lan\Data\ goto copy
  timeout /t 10 /nobreak > nul
)
:copy
xcopy /E /I /Y C:\OEM\results \\host.lan\Data\results
xcopy /Y C:\OEM\install.log \\host.lan\Data\ 2>nul
echo done > \\host.lan\Data\DONE
