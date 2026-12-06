@echo off
rem Run 3: the integrated #200 build (1e6cd61, Packaging run 47671489356) in the same disposable guest.
mkdir C:\OEM\rerun 2>nul
xcopy /E /I /Y \\host.lan\Data\art-integrated C:\OEM\art-integrated >nul
set PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe
"%PS%" -NoProfile -ExecutionPolicy Bypass -File C:\OEM\rerun\windows_stock_guest.ps1 -Artifacts C:\OEM\art-integrated -Out C:\OEM\results-run3 -WorkName "Dagda Stock Guest run3 integrated" > C:\OEM\rerun\run3.log 2>&1
echo %ERRORLEVEL% > C:\OEM\results-run3\exitcode.txt
copy /Y C:\OEM\rerun\run3.log C:\OEM\results-run3\ >nul
xcopy /E /I /Y C:\OEM\results-run3 \\host.lan\Data\results-run3 >nul
echo done > \\host.lan\Data\DONE-run3
rem Run 4: merged-main build (6cc41cc, Packaging run 47663872102) again, after the association-check fix.
set PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe
"%PS%" -NoProfile -ExecutionPolicy Bypass -File C:\OEM\rerun\windows_stock_guest.ps1 -Artifacts C:\OEM\art -Out C:\OEM\results-run4 -WorkName "Dagda Stock Guest run4" -SkipDummyComparison > C:\OEM\rerun\run4.log 2>&1
echo %ERRORLEVEL% > C:\OEM\results-run4\exitcode.txt
copy /Y C:\OEM\rerun\run4.log C:\OEM\results-run4\ >nul
xcopy /E /I /Y C:\OEM\results-run4 \\host.lan\Data\results-run4 >nul
echo done > \\host.lan\Data\DONE-run4
